/// What the Apple builds, notarization and verification share.
library;

import 'dart:io';

import 'package:xtask/xtask.dart';

import '../apple_config.dart';
import '../common/errors.dart';
import '../common/paths.dart';
import '../common/process.dart';
import '../platform.dart';
import 'signing_session.dart';

/// Runs [body] inside the signing session of [app], or without one when the
/// app has no `signing`.
Future<T> withSigningIfConfigured<T>(
  VerbContext context,
  AppleApp app,
  Future<T> Function(AppleSigningSession? session) body, {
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

/// Runs [argv], one step of a build.
///
/// Throws a [ShipException] naming [description] when the program cannot be
/// found ([ExitCode.missingTool]), and when it fails or Ctrl-C arrives before
/// or during it ([ExitCode.taskFailed]).
Future<void> runStep(
  VerbContext context,
  List<String> argv, {
  required String workingDirectory,
  required String description,
}) async {
  if (context.isInterrupted) {
    throw ShipException('interrupted before $description');
  }
  ensureToolAvailable(
    context,
    argv.first,
    workingDirectory: workingDirectory,
  );
  final code = await context.run(argv, workingDirectory: workingDirectory);
  if (context.isInterrupted) {
    throw ShipException('interrupted during $description');
  }
  if (code == ExitCode.missingTool) {
    throw ShipException(
      '`${argv.first}` not found on PATH while running $description',
      exitCode: ExitCode.missingTool,
    );
  }
  if (code != ExitCode.success) {
    throw ShipException('$description failed (exit $code)');
  }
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
