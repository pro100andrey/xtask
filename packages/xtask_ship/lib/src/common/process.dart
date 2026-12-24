/// Running external tools and reading what they said.
library;

import 'dart:io';

import 'package:xtask/xtask.dart';

import 'errors.dart';
import 'redaction.dart';

final _whitespaceRunPattern = RegExp(r'\s+');

/// Runs `chmod <mode>` on [file] and returns its exit code.
///
/// No `--` follows the mode: the BSD `chmod` of macOS stops reading options at
/// its first operand, so it would take `--` for a file and exit non-zero. The
/// path is made absolute instead, which cannot be read as an option.
Future<int> setFileMode(VerbContext context, String mode, File file) =>
    context.run(['chmod', mode, file.absolute.path]);

/// Formats a concise single-line diagnostic summary from [result]'s `stderr`
/// (falling back to `stdout` when `stderr` is empty).
///
/// [secrets] are redacted from the output as the tool wrote it: collapsing the
/// whitespace rewrites a secret that holds any, and cutting at [maxLength] can
/// leave the start of one.
String summarizeProcessOutput(
  Captured result, {
  Iterable<String> secrets = const [],
  int maxLength = 400,
}) {
  final output = result.stderr.trim().isNotEmpty
      ? result.stderr
      : result.stdout;
  final raw = redactSecrets(output, secrets).trim();
  if (raw.isEmpty) {
    return '';
  }
  final collapsed = raw.replaceAll(_whitespaceRunPattern, ' ');
  if (maxLength > 3 && collapsed.length > maxLength) {
    return '${collapsed.substring(0, maxLength - 3)}...';
  }
  return collapsed;
}

/// Checks that [executable] is available via [VerbContext.which], returning the
/// resolved path or throwing a [ShipException] with [ExitCode.missingTool].
String ensureToolAvailable(
  VerbContext context,
  String executable, {
  String? workingDirectory,
  Map<String, String>? env,
  String? installHint,
}) {
  final resolved = context.which(
    executable,
    workingDirectory: workingDirectory,
    env: env,
  );
  if (resolved == null || resolved.isEmpty) {
    final hint = installHint == null || installHint.trim().isEmpty
        ? ''
        : ' — ${installHint.trim()}';
    throw ShipException(
      'required tool `$executable` not found on PATH$hint',
      exitCode: ExitCode.missingTool,
    );
  }
  return resolved;
}
