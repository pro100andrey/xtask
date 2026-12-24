/// Internal shared helpers for `xtask_ship`.
///
/// Most symbols here are private to `package:xtask_ship`; only
/// [InterruptTeardownRunner] is re-exported from `lib/xtask_ship.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'secret.dart';

final _safeResourceIdPattern = RegExp(r'^[A-Za-z0-9._-]+$');
final _lineBreakPattern = RegExp(r'\r?\n');
final _whitespaceRunPattern = RegExp(r'\s+');

/// Runs a cleanup command after the verb was interrupted, in place of starting
/// the real process.
///
/// `withAppleSigning` and `withWindowsSigning` take one so a test can record
/// the keychain or certificate-store cleanup of an interrupted run instead of
/// executing it on the machine running the test. Without one, the cleanup
/// command is started for real, which is what a release needs.
typedef InterruptTeardownRunner =
    Future<void> Function(
      List<String> argv, {
      Map<String, String>? env,
      String? workingDirectory,
    });

/// Detachable cancellation callback holder used to attach listeners to
/// long-lived futures (such as [VerbContext.interrupted]) without retaining
/// outer closure frames after an operation completes.
final class CancelSlot {
  /// Creates a [CancelSlot] wrapping the given cancellation callback.
  CancelSlot(this._callback);

  void Function()? _callback;

  /// Invokes and clears the registered callback, if still active.
  void trigger() {
    final callback = _callback;
    _callback = null;
    callback?.call();
  }

  /// Detaches the registered callback so referenced objects can be collected.
  void clear() {
    _callback = null;
  }
}

/// Attaches [slot] to [cancelFuture] from a top-level scope so the closure
/// registered on [cancelFuture] captures only [slot] and never retains caller
/// locals once [CancelSlot.clear] runs.
///
/// Errors completing [cancelFuture] are absorbed and treated as cancellation so
/// an errored cancel future never leaks as an unhandled zone error.
void attachCancelListener(Future<void> cancelFuture, CancelSlot slot) {
  unawaited(
    cancelFuture.then<void>(
      (_) => slot.trigger(),
      onError: (Object _, StackTrace _) => slot.trigger(),
    ),
  );
}

/// Redacts all [secrets] of length `>= ciMaskMinimumLength` (longest first)
/// from [text], including each non-trivial line (`>= ciMaskMinimumLength`) of
/// multi-line secrets such as PEM private keys.
String redactSecrets(String text, Iterable<String> secrets) {
  if (text.isEmpty) {
    return text;
  }
  final candidates = <String>{};
  for (final raw in secrets) {
    if (raw.length >= ciMaskMinimumLength && raw != '<redacted>') {
      candidates.add(raw);
    }
    final trimmed = raw.trim();
    if (trimmed.length >= ciMaskMinimumLength && trimmed != '<redacted>') {
      candidates.add(trimmed);
    }
    if (raw.contains('\n') || raw.contains('\r')) {
      for (final line in raw.split(_lineBreakPattern)) {
        if (line.length >= ciMaskMinimumLength && line != '<redacted>') {
          candidates.add(line);
        }
        final trimmedLine = line.trim();
        if (trimmedLine.length >= ciMaskMinimumLength &&
            trimmedLine != '<redacted>') {
          candidates.add(trimmedLine);
        }
      }
    }
  }
  if (candidates.isEmpty) {
    return text;
  }
  final ordered = candidates.toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  var sanitized = text;
  for (final secret in ordered) {
    if (sanitized.contains(secret)) {
      sanitized = sanitized.replaceAll(secret, '<redacted>');
    }
  }
  return sanitized;
}

/// Validates that [input] contains only legal XML 1.0 characters and escapes
/// `&`, `<`, `>`, `"`, and `'`.
///
/// Rejects illegal XML 1.0 control characters (`< 0x20` other than `\t`, `\n`,
/// `\r`), lone UTF-16 surrogates, and non-characters `U+FFFE`/`U+FFFF` with a
/// [ShipException] carrying [ExitCode.invalidFile].
String escapeXmlStrict(String input, {required String fieldName}) {
  final out = StringBuffer();
  for (final rune in input.runes) {
    final valid =
        rune == 0x09 ||
        rune == 0x0A ||
        rune == 0x0D ||
        (rune >= 0x20 && rune <= 0xD7FF) ||
        (rune >= 0xE000 && rune <= 0xFFFD) ||
        (rune >= 0x10000 && rune <= 0x10FFFF);
    if (!valid) {
      final code = rune.toRadixString(16).toUpperCase().padLeft(4, '0');
      throw ShipException(
        'invalid XML 1.0 character U+$code in `$fieldName`',
        exitCode: ExitCode.invalidFile,
      );
    }
    switch (rune) {
      case 0x26: // &
        out.write('&amp;');
      case 0x3C: // <
        out.write('&lt;');
      case 0x3E: // >
        out.write('&gt;');
      case 0x22: // "
        out.write('&quot;');
      case 0x27: // '
        out.write('&apos;');
      default:
        out.writeCharCode(rune);
    }
  }
  return out.toString();
}

/// Validates and trims a store/API resource identifier [raw] (matching
/// `^[A-Za-z0-9._-]+$` and rejecting `.` and `..` to prevent URL path
/// traversal).
String validateResourceId(String raw, String fieldName) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed == '.' ||
      trimmed == '..' ||
      !_safeResourceIdPattern.hasMatch(trimmed)) {
    throw ShipException(
      'invalid $fieldName `$raw`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed;
}

/// Validates that [name] is a flat single-segment file name free of path
/// separators, `..`, `:`, NUL bytes, line breaks, and surrounding whitespace.
///
/// When [rejectLeadingDash] is `true`, names starting with `-` are also
/// rejected to guard against CLI option injection.
void validateFlatFileName(
  String name,
  String fieldName, {
  bool rejectLeadingDash = false,
}) {
  if (name.isEmpty ||
      name.trim() != name ||
      name == '.' ||
      name == '..' ||
      name.contains('/') ||
      name.contains(r'\') ||
      name.contains(':') ||
      name.contains('..') ||
      name.contains('\x00') ||
      name.contains('\r') ||
      name.contains('\n') ||
      (rejectLeadingDash && name.startsWith('-'))) {
    throw ArgumentError.value(
      name,
      fieldName,
      'must be a flat file name without path separators, control characters, '
      'or `..`',
    );
  }
}

/// Resolves [path] to a canonical path by resolving symbolic links on [path] or
/// its nearest existing ancestor (including following dangling symlinks).
String resolveRealWithAncestors(String path) {
  var current = p.normalize(p.absolute(path));
  var hops = 0;
  final tail = <String>[];
  while (true) {
    try {
      final resolved = FileSystemEntity.isDirectorySync(current)
          ? Directory(current).resolveSymbolicLinksSync()
          : File(current).resolveSymbolicLinksSync();
      return tail.isEmpty
          ? resolved
          : p.normalize(p.joinAll([resolved, ...tail.reversed]));
    } on FileSystemException {
      if (FileSystemEntity.isLinkSync(current) && hops < 40) {
        hops++;
        try {
          final target = Link(current).targetSync();
          current = p.isAbsolute(target)
              ? p.normalize(target)
              : p.normalize(p.join(p.dirname(current), target));
          continue;
        } on FileSystemException {
          // Fall through to ancestor walk if the link target cannot be read.
        }
      }
      final parent = p.dirname(current);
      if (parent == current) {
        return tail.isEmpty
            ? current
            : p.normalize(p.joinAll([current, ...tail.reversed]));
      }
      tail.add(p.basename(current));
      current = parent;
    }
  }
}

/// Resolves [rawPath] against [VerbContext.root].
///
/// Relative paths (and all paths when [allowAbsolute] is `false`) are validated
/// through [VerbContext.file] so `..` escapes and symlinks leaving
/// [VerbContext.root] are refused with [ExitCode.invalidFile].
String resolveAgainstRoot(
  VerbContext context,
  String rawPath, {
  required String label,
  bool allowAbsolute = true,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw ShipException(
      '$label must be a non-empty valid path',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (allowAbsolute && p.isAbsolute(trimmed)) {
    return p.normalize(trimmed);
  }
  try {
    return p.normalize(context.file(trimmed).path);
  } on Object catch (error) {
    throw ShipException(
      'invalid $label `$rawPath`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
}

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

/// Checks that [executable] is available via [VerbContext.which] when lookup is
/// wired on [context], returning the resolved path or throwing a
/// [ShipException] with [ExitCode.missingTool].
///
/// When neither [VerbContext.locate] nor [VerbContext.locateWith] is wired (for
/// example in minimal unit test contexts), returns [executable] directly so
/// callers remain compatible with hand-built test contexts.
String ensureToolAvailable(
  VerbContext context,
  String executable, {
  String? workingDirectory,
  Map<String, String>? env,
  String? installHint,
}) {
  if (context.locate == null && context.locateWith == null) {
    return executable;
  }
  final resolved = context.locateWith != null
      ? context.which(executable, workingDirectory: workingDirectory, env: env)
      : context.which(executable, workingDirectory: workingDirectory);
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

/// Runs a teardown command (such as deleting a temporary macOS keychain or
/// removing an imported Windows certificate) even when [context] has already
/// been interrupted.
///
/// When [VerbContext.isInterrupted] is `false`, delegates to
/// [VerbContext.capture] (respecting `collectWith` vs `collect`). When
/// [VerbContext.isInterrupted] is `true` — where `xtask` short-circuits
/// `context.capture` to a no-op — invokes [interruptTeardown] if provided, and
/// otherwise starts the command itself, bounded by [timeout] (default 5
/// seconds), so `Ctrl-C` never leaks machine-global state such as the user's
/// keychain search list.
///
/// Tests that interrupt a verb pass [interruptTeardown]; nothing else decides
/// whether the real command runs.
Future<Captured?> runTeardownCommand(
  VerbContext context,
  List<String> argv, {
  Map<String, String>? env,
  String? workingDirectory,
  InterruptTeardownRunner? interruptTeardown,
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (argv.isEmpty) {
    throw ArgumentError.value(argv, 'argv', 'must not be empty');
  }
  if (timeout <= Duration.zero) {
    throw ArgumentError.value(timeout, 'timeout', 'must be positive');
  }

  if (!context.isInterrupted) {
    if (context.collectWith != null) {
      return context.capture(
        argv,
        workingDirectory: workingDirectory,
        env: env,
        timeout: timeout,
      );
    }
    if (context.collect != null) {
      return context.capture(
        argv,
        workingDirectory: workingDirectory,
        timeout: timeout,
      );
    }
    final exitCode = await context.run(
      argv,
      workingDirectory: workingDirectory,
    );
    return (exitCode: exitCode, stdout: '', stderr: '');
  }

  if (interruptTeardown != null) {
    await interruptTeardown(
      argv,
      env: env,
      workingDirectory: workingDirectory,
    );
    return null;
  }

  final mergedEnv = <String, String>{...context.env, ...?env};
  try {
    final process = await Process.start(
      argv.first,
      argv.sublist(1),
      workingDirectory: workingDirectory ?? context.workingDirectory,
      environment: mergedEnv,
    );
    final stdoutFuture = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final stderrFuture = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    var timedOut = false;
    final exitCode = await process.exitCode.timeout(
      timeout,
      onTimeout: () {
        timedOut = true;
        process.kill();
        return 124;
      },
    );
    if (timedOut) {
      unawaited(stdoutFuture.catchError((Object _) => ''));
      unawaited(stderrFuture.catchError((Object _) => ''));
      return (exitCode: 124, stdout: '', stderr: 'teardown command timed out');
    }
    return (
      exitCode: exitCode,
      stdout: await stdoutFuture,
      stderr: await stderrFuture,
    );
  } on ProcessException {
    return null;
  }
}
