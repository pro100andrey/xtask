/// Notarization, stapling and Gatekeeper assessment.
library;

import 'dart:convert';
import 'dart:io';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/platform.dart';
import '../common/polling.dart';
import '../common/process.dart';
import '../common/redaction.dart';
import '../common/secret.dart';
import '../common/ship_verb.dart';
import 'asc_auth.dart';
import 'common.dart';
import 'config.dart';

const _notaryCaptureTimeoutBuffer = Duration(minutes: 5);

const _staplerTicketNotFoundExitCode = 65;

const _defaultStaplerRetryWaits = <Duration>[
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 20),
];

final _safeNotarySubmissionId = RegExp(r'^[A-Za-z0-9-]+$');

/// Submits a macOS artifact (`.dmg`, `.pkg`, or `.zip`) to Apple's Notary
/// service via `xcrun notarytool submit --wait --output-format json`, fetches
/// diagnostic logs on `Invalid` status, staples and validates via
/// `xcrun stapler` when [NotarizationOptions.staple] is `true`, and optionally
/// runs `spctl --assess` when [NotarizationOptions.assess] is `true`.
///
/// Returns the id of the submission, null when `notarytool` did not print one.
/// Throws a [ShipException] otherwise.
///
/// Refuses pre-flight with [ExitCode.invalidFile] if
/// [NotarizationOptions.staple] or [NotarizationOptions.assess] is enabled and
/// the resolved staple target ends with `.zip` (pass [stapleTargetPath]
/// pointing to the `.app` bundle or disable both).
///
/// If notarization succeeds (`Accepted`) and a subsequent staple, validate, or
/// Gatekeeper assessment step fails (or throws), the exit code is
/// [ExitCode.continuationFailed] (`4`) so callers know the artifact was
/// notarized on Apple's servers.
Future<String?> notarizeMacos(
  VerbContext context,
  String artifactPath,
  NotarizationOptions options, {
  String? stapleTargetPath,
  Future<void> Function(Duration delay)? sleep,
  ShipHost? host,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isMacOS) {
    throw ShipException(
      'macOS notarization requires macOS '
      '(current host: ${effectiveHost.operatingSystem})',
      exitCode: ExitCode.invalidFile,
    );
  }

  final resolvedArtifact = resolveExistingArtifactPath(
    context,
    artifactPath,
  );
  final resolvedStapleTarget = stapleTargetPath == null
      ? resolvedArtifact
      : resolveExistingArtifactPath(context, stapleTargetPath);

  if (FileSystemEntity.isDirectorySync(resolvedArtifact)) {
    throw ShipException(
      '`notarytool` cannot submit a directory (`$resolvedArtifact`); '
      'pass a `.zip`, `.dmg` or `.pkg` and use `stapleTargetPath` for the '
      '`.app` to staple',
      exitCode: ExitCode.invalidFile,
    );
  }

  if ((options.staple || options.assess) &&
      resolvedStapleTarget.toLowerCase().endsWith('.zip')) {
    throw ShipException(
      'cannot staple or assess a `.zip` archive (`$resolvedStapleTarget`); '
      'pass `stapleTargetPath` pointing to the `.app` bundle or set '
      '`staple: false, assess: false`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final trimmedProfile = nonEmptyOrNull(options.keychainProfile);
  if (options.ascApiKey == null && trimmedProfile == null) {
    throw const ShipException(
      'notarization requires either NotarizationOptions.ascApiKey or '
      'NotarizationOptions.keychainProfile',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (trimmedProfile != null && trimmedProfile.startsWith('-')) {
    throw ShipException(
      'invalid notarytool keychain profile `$trimmedProfile`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (options.timeout != null && options.timeout! <= Duration.zero) {
    throw const ShipException(
      'notarization timeout must be positive',
      exitCode: ExitCode.invalidFile,
    );
  }

  ensureToolAvailable(
    context,
    'xcrun',
    installHint: 'requires Xcode Command Line Tools',
  );

  final submitted = await context.withScratchDir((scratch) async {
    final secretsToRedact = <String>[];
    final List<String> authArgs;
    if (options.ascApiKey case final apiKey?) {
      final resolvedKey = await resolveAscApiKey(
        context,
        apiKey,
        host: effectiveHost,
      );
      emitCiMask(context, resolvedKey.privateKeyPem, host: effectiveHost);
      secretsToRedact.add(resolvedKey.privateKeyPem);
      final p8File = await resolvedKey.materializeP8(
        context,
        scratch,
        host: effectiveHost,
      );
      authArgs = <String>[
        '--key',
        p8File.path,
        '--key-id',
        resolvedKey.keyId,
        '--issuer',
        resolvedKey.issuerId,
      ];
    } else {
      authArgs = <String>['--keychain-profile', trimmedProfile!];
    }

    final submitArgv = <String>[
      'xcrun',
      'notarytool',
      'submit',
      resolvedArtifact,
      ...authArgs,
      '--wait',
      if (options.timeout case final timeout?) ...[
        '--timeout',
        '${_formatNotaryTimeoutSeconds(timeout)}s',
      ],
      '--output-format',
      'json',
    ];

    final captureTimeout = options.timeout == null
        ? null
        : options.timeout! + _notaryCaptureTimeoutBuffer;
    final submitResult = await context.capture(
      submitArgv,
      timeout: captureTimeout,
    );
    if (submitResult.exitCode == ExitCode.missingTool) {
      throw const ShipException(
        'macOS `xcrun` CLI not found on PATH',
        exitCode: ExitCode.missingTool,
      );
    }

    final parsed = _tryDecodeJsonMap(submitResult.stdout);
    final submissionId = nonEmptyOrNull(
      parsed?['id'] is String ? parsed!['id']! as String : null,
    );
    final status = nonEmptyOrNull(
      parsed?['status'] is String ? parsed!['status']! as String : null,
    );
    final summary =
        nonEmptyOrNull(
          parsed?['statusSummary'] is String
              ? parsed!['statusSummary']! as String
              : null,
        ) ??
        nonEmptyOrNull(
          parsed?['message'] is String ? parsed!['message']! as String : null,
        );
    if (context.isInterrupted) {
      if (submitResult.exitCode == ExitCode.success &&
          status?.toLowerCase() == 'accepted') {
        throw ShipException(
          'interrupted right after macOS notarization was Accepted'
          '${submissionId == null ? '' : ' (id: $submissionId)'}; '
          'stapling/assessment did not run',
          exitCode: ExitCode.continuationFailed,
        );
      }
      throw const ShipException('interrupted during macOS notarization');
    }

    if (status != null && status.toLowerCase() != 'accepted') {
      if (submissionId != null &&
          _safeNotarySubmissionId.hasMatch(submissionId)) {
        await _logNotaryDiagnostics(
          context,
          submissionId: submissionId,
          authArgs: authArgs,
          secretsToRedact: secretsToRedact,
        );
      }
      throw ShipException(
        'notarization failed with status `$status`'
        '${submissionId == null ? '' : ' (id: $submissionId)'}'
        '${summary == null ? '' : ': $summary'}',
      );
    }

    if (submitResult.exitCode != ExitCode.success || status == null) {
      final stderrText = redactSecrets(
        submitResult.stderr.trim(),
        secretsToRedact,
      );
      throw ShipException(
        '`xcrun notarytool submit` failed (exit ${submitResult.exitCode})'
        '${stderrText.isEmpty ? '' : ': $stderrText'}',
      );
    }

    // Notarization is Accepted on Apple's servers; any subsequent failure or
    // thrown exception MUST end in ExitCode.continuationFailed (4).
    context.log(
      'notarization Accepted'
      '${submissionId == null ? '' : ' (id: $submissionId)'}',
    );

    try {
      if (options.staple) {
        await _stapleWithExit65Retries(
          context,
          targetPath: resolvedStapleTarget,
          submissionId: submissionId,
          sleep: sleep,
        );

        await _runContinuationStep(
          context,
          ['xcrun', 'stapler', 'validate', resolvedStapleTarget],
          description: 'xcrun stapler validate',
          submissionId: submissionId,
        );
      }

      if (options.assess) {
        final assessArgv = _spctlAssessArgv(resolvedStapleTarget);
        final assessResult = await context.capture(assessArgv);
        if (context.isInterrupted ||
            assessResult.exitCode != ExitCode.success) {
          final detail = redactSecrets(
            assessResult.stderr.trim(),
            secretsToRedact,
          );
          throw ShipException(
            'notarization Accepted'
            '${submissionId == null ? '' : ' (id: $submissionId)'}, '
            'but `spctl --assess` failed (exit ${assessResult.exitCode})'
            '${detail.isEmpty ? '' : ': $detail'}',
            exitCode: ExitCode.continuationFailed,
          );
        }
      }

      return submissionId;
    } on Object catch (error) {
      // A step above has already said which of them failed.
      if (error is ShipException &&
          error.exitCode == ExitCode.continuationFailed) {
        rethrow;
      }
      final sanitized = redactSecrets('$error', secretsToRedact);
      throw ShipException(
        'notarization Accepted'
        '${submissionId == null ? '' : ' (id: $submissionId)'}, '
        'but post-notarization step failed: $sanitized',
        exitCode: ExitCode.continuationFailed,
      );
    }
  }, prefix: 'xtask_notarize_');
  return submitted;
}

/// `do:` verb wrapping [notarizeMacos].
Verb appleNotarize(
  String artifactPath,
  NotarizationOptions options, {
  String? stapleTargetPath,
  Future<void> Function(Duration delay)? sleep,
  ShipHost? host,
}) => shipVerb(
  'appleNotarize',
  (context) => notarizeMacos(
    context,
    artifactPath,
    options,
    stapleTargetPath: stapleTargetPath,
    sleep: sleep,
    host: host,
  ),
);

Future<void> _stapleWithExit65Retries(
  VerbContext context, {
  required String targetPath,
  required String? submissionId,
  required Future<void> Function(Duration delay)? sleep,
}) async {
  final argv = <String>['xcrun', 'stapler', 'staple', targetPath];
  final accepted =
      'notarization Accepted'
      '${submissionId == null ? '' : ' (id: $submissionId)'}';
  ShipException failed(String what) => ShipException(
    '$accepted, $what',
    exitCode: ExitCode.continuationFailed,
  );
  for (var attempt = 0; ; attempt++) {
    if (context.isInterrupted) {
      throw failed('interrupted before xcrun stapler staple');
    }
    final code = await context.run(argv);
    if (context.isInterrupted) {
      throw failed('interrupted during xcrun stapler staple');
    }
    if (code == ExitCode.success) {
      return;
    }
    if (code != _staplerTicketNotFoundExitCode ||
        attempt >= _defaultStaplerRetryWaits.length) {
      throw failed('but `xcrun stapler staple` failed (exit $code)');
    }
    final delay = _defaultStaplerRetryWaits[attempt];
    context.log(
      '$accepted, '
      '`xcrun stapler staple` returned exit 65 (ticket propagating); '
      'retrying (${attempt + 1}/${_defaultStaplerRetryWaits.length})...',
    );
    await cancellableDelay(context, delay, sleep: sleep);
  }
}

Future<void> _runContinuationStep(
  VerbContext context,
  List<String> argv, {
  required String description,
  required String? submissionId,
}) async {
  final accepted =
      'notarization Accepted'
      '${submissionId == null ? '' : ' (id: $submissionId)'}';
  if (context.isInterrupted) {
    throw ShipException(
      '$accepted, interrupted before $description',
      exitCode: ExitCode.continuationFailed,
    );
  }
  final code = await context.run(argv);
  if (context.isInterrupted || code != ExitCode.success) {
    throw ShipException(
      '$accepted, but `$description` failed (exit $code)',
      exitCode: ExitCode.continuationFailed,
    );
  }
}

Future<void> _logNotaryDiagnostics(
  VerbContext context, {
  required String submissionId,
  required List<String> authArgs,
  required List<String> secretsToRedact,
}) async {
  final logResult = await context.capture([
    'xcrun',
    'notarytool',
    'log',
    submissionId,
    ...authArgs,
  ]);
  if (logResult.exitCode != ExitCode.success) {
    final detail = redactSecrets(logResult.stderr.trim(), secretsToRedact);
    context.log(
      'could not fetch notarytool log for `$submissionId` '
      '(exit ${logResult.exitCode})${detail.isEmpty ? '' : ': $detail'}',
    );
    return;
  }
  final decoded = _tryDecodeJsonMap(logResult.stdout);
  // `statusSummary` is a field of the notary log, not of the `submit` output
  // (Apple "Customizing the notarization workflow").
  if (decoded?['statusSummary'] case final String summary
      when summary.trim().isNotEmpty) {
    final text = redactSecrets(summary.trim(), secretsToRedact);
    context.log('notarytool log for `$submissionId`: $text');
  }
  final issues = decoded?['issues'];
  if (issues is List<Object?> && issues.isNotEmpty) {
    context.log('notarytool issues for `$submissionId`:');
    for (final issue in issues) {
      if (issue is! Map<String, Object?>) {
        continue;
      }
      final severity = issue['severity'] ?? 'error';
      final path = issue['path'] ?? '';
      final msg = issue['message'] ?? '';
      context.log(
        redactSecrets(
          '  [$severity] $path: $msg'.trimRight(),
          secretsToRedact,
        ),
      );
    }
    return;
  }
  final raw = redactSecrets(logResult.stdout.trim(), secretsToRedact);
  if (raw.isNotEmpty) {
    context.log('notarytool log ($submissionId): $raw');
  }
}

List<String> _spctlAssessArgv(String targetPath) {
  final lower = targetPath.toLowerCase();
  if (lower.endsWith('.pkg')) {
    return ['spctl', '--assess', '-vvv', '--type', 'install', targetPath];
  }
  if (lower.endsWith('.dmg')) {
    return [
      'spctl',
      '--assess',
      '-vvv',
      '--type',
      'open',
      '--context',
      'context:primary-signature',
      targetPath,
    ];
  }
  return ['spctl', '--assess', '-vvv', '--type', 'execute', targetPath];
}

int _formatNotaryTimeoutSeconds(Duration timeout) =>
    timeout.inMilliseconds <= 0 ? 1 : (timeout.inMilliseconds + 999) ~/ 1000;

Map<String, Object?>? _tryDecodeJsonMap(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  try {
    final decoded = jsonDecode(trimmed);
    return decoded is Map<String, Object?> ? decoded : null;
  } on FormatException {
    return null;
  }
}
