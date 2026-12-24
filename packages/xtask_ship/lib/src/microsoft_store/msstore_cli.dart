/// Publishing through the `msstore` command line tool.
library;

import 'dart:io';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/paths.dart';
import '../common/process.dart';
import '../common/ship_verb.dart';

final _controlOrWhitespace = RegExp(r'[\s\x00-\x1F\x7F]');

/// Publishes a Win32 installer (`.exe`/`.msi`), `.msix`/`.msixupload` package,
/// project directory, HTTPS download URL, or flight via the official Microsoft
/// Store Developer CLI (`msstore publish`).
///
/// The package file, project directory, or HTTPS URL is passed as the
/// positional `pathOrUrl` argument; `-i/--inputDirectory` takes a directory
/// and is not used.
///
/// Throws a [ShipException] with [ExitCode.missingTool] (`3`) if `msstore` is
/// not on `PATH`, [ExitCode.invalidFile] (`2`) for invalid arguments or a
/// missing [inputPath], [ExitCode.taskFailed] (`1`) on any non-zero `msstore`
/// exit status or Ctrl-C, and [ExitCode.continuationFailed] (`4`) when a
/// publish that commits is interrupted, since it may have committed.
Future<void> uploadWithMsstoreCli(
  VerbContext context, {
  required String inputPath,
  String? appId,
  String? flightId,
  int? packageRolloutPercentage,
  bool noCommit = false,
  List<String> extraArgs = const <String>[],
}) async {
  final trimmedInput = inputPath.trim();
  if (trimmedInput.isEmpty ||
      trimmedInput.startsWith('-') ||
      trimmedInput.contains('\x00') ||
      trimmedInput.contains('\r') ||
      trimmedInput.contains('\n')) {
    throw ShipException(
      'invalid msstore inputPath `$inputPath`: must be a non-empty path or '
      'HTTPS URL not starting with `-`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final parsedUri = Uri.tryParse(trimmedInput);
  final hasHttpScheme =
      parsedUri != null &&
      (parsedUri.scheme == 'http' || parsedUri.scheme == 'https');
  final isHttpsUrl =
      parsedUri != null &&
      parsedUri.scheme == 'https' &&
      parsedUri.host.isNotEmpty &&
      !_controlOrWhitespace.hasMatch(trimmedInput);

  final List<String> inputArgs;
  if (isHttpsUrl) {
    inputArgs = <String>[trimmedInput];
  } else if (hasHttpScheme) {
    throw ShipException(
      'invalid msstore inputPath `$inputPath`: remote URLs must use https://',
      exitCode: ExitCode.invalidFile,
    );
  } else {
    final resolvedInput = resolveAgainstRoot(
      context,
      trimmedInput,
      label: 'msstore inputPath',
    );
    final isFile = FileSystemEntity.isFileSync(resolvedInput);
    final isDir = Directory(resolvedInput).existsSync();
    if (!isFile && !isDir) {
      throw ShipException(
        'msstore publish input does not exist: `$inputPath`',
        exitCode: ExitCode.invalidFile,
      );
    }
    // `-i` is the directory holding the package, never the package: the
    // CLI takes the package (or project) as the positional `pathOrUrl` and
    // derives the directory from it.
    inputArgs = <String>[resolvedInput];
  }

  if (appId != null) {
    final trimmed = appId.trim();
    if (trimmed.isEmpty || trimmed.startsWith('-')) {
      throw ShipException(
        'invalid Microsoft Store appId `$appId`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  if (flightId != null) {
    final trimmed = flightId.trim();
    if (trimmed.isEmpty || trimmed.startsWith('-')) {
      throw ShipException(
        'invalid Microsoft Store flightId `$flightId`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  if (packageRolloutPercentage != null &&
      (packageRolloutPercentage < 1 || packageRolloutPercentage > 100)) {
    throw ShipException(
      'invalid packageRolloutPercentage `$packageRolloutPercentage`: '
      'must be an integer between 1 and 100',
      exitCode: ExitCode.invalidFile,
    );
  }

  final msstorePath = ensureToolAvailable(
    context,
    'msstore',
    workingDirectory: context.root,
    installHint:
        'install Microsoft Store Developer CLI (https://aka.ms/msstore-cli)',
  );

  final argv = <String>[
    msstorePath,
    'publish',
    ...inputArgs,
    if (appId case final id?) ...['-id', id.trim()],
    if (flightId case final fid?) ...['-f', fid.trim()],
    if (packageRolloutPercentage case final pct?) ...['-prp', '$pct'],
    if (noCommit) '--noCommit',
    ...extraArgs,
  ];

  if (context.isInterrupted) {
    throw const ShipException('interrupted before `msstore publish`');
  }
  final code = await context.run(argv, workingDirectory: context.root);
  if (context.isInterrupted) {
    // `msstore publish` commits unless told not to, and nothing tells how far
    // it got.
    if (code == ExitCode.missingTool ||
        argv.contains('--noCommit') ||
        argv.contains('-nc')) {
      throw const ShipException('interrupted during `msstore publish`');
    }
    throw const ShipException(
      'interrupted during `msstore publish`; the submission may have been '
      'committed, check Partner Center before re-running',
      exitCode: ExitCode.continuationFailed,
    );
  }
  if (code != ExitCode.success) {
    throw ShipException('`msstore publish` failed (exit $code)');
  }
}

/// Returns an `xtask` [Verb] wrapping [uploadWithMsstoreCli].
Verb microsoftStoreCliUpload({
  required String inputPath,
  String? appId,
  String? flightId,
  int? packageRolloutPercentage,
  bool noCommit = false,
  List<String> extraArgs = const <String>[],
}) => shipVerb(
  'microsoftStoreCliUpload',
  (context) => uploadWithMsstoreCli(
    context,
    inputPath: inputPath,
    appId: appId,
    flightId: flightId,
    packageRolloutPercentage: packageRolloutPercentage,
    noCommit: noCommit,
    extraArgs: extraArgs,
  ),
);
