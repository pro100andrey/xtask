/// What the Apple builds, notarization and verification share.
library;

import 'dart:io';

import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../apple_config.dart';
import '../platform.dart';
import '../secret.dart';
import 'signing_session.dart';

/// Runs [body] inside the signing session of [app], or without one when the
/// app has no `signing`.
Future<int> withSigningIfConfigured(
  VerbContext context,
  AppleApp app,
  Future<int> Function(AppleSigningSession? session) body, {
  required ShipHost? host,
  required Directory? homeDirectory,
  required DateTime Function()? now,
}) async => switch (app.signing) {
  null => await body(null),
  final signing => await withAppleSigning(
    context,
    signing,
    body,
    host: host,
    homeDirectory: homeDirectory,
    now: now,
  ),
};

Future<int> runStep(
  VerbContext context,
  List<String> argv, {
  required String workingDirectory,
  required String description,
}) async {
  if (context.isInterrupted) {
    context.log('interrupted before $description');
    return ExitCode.taskFailed;
  }
  ensureToolAvailable(
    context,
    argv.first,
    workingDirectory: workingDirectory,
  );
  final code = await context.run(argv, workingDirectory: workingDirectory);
  if (context.isInterrupted) {
    context.log('interrupted during $description');
    return ExitCode.taskFailed;
  }
  if (code == ExitCode.missingTool) {
    context.log('`${argv.first}` not found on PATH while running $description');
    return ExitCode.missingTool;
  }
  if (code != ExitCode.success) {
    context.log('$description failed (exit $code)');
    return ExitCode.taskFailed;
  }
  return ExitCode.success;
}

String resolveExistingFilePath(
  VerbContext context,
  String rawPath,
  String label,
) {
  final resolved = resolveAgainstRoot(context, rawPath, label: '$label path');
  if (!File(resolved).existsSync()) {
    throw ShipException(
      '$label file `$rawPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return resolved;
}

String resolveExistingArtifactPath(VerbContext context, String rawPath) {
  final resolved = resolveAgainstRoot(
    context,
    rawPath,
    label: 'artifact path',
  );
  final type = FileSystemEntity.typeSync(resolved);
  if (type == FileSystemEntityType.notFound) {
    throw ShipException(
      'artifact `$rawPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return resolved;
}

String? nonEmptyOrNull(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}
