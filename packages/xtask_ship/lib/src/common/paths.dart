/// Names and paths that configuration and stores give, checked before use.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../platform.dart';
import 'errors.dart';

final _safeResourceIdPattern = RegExp(r'^[A-Za-z0-9._-]+$');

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

/// A file a verb reads that may be anywhere when named absolutely, as a build
/// artifact of another job is; a relative one stays inside the repository.
String resolveExistingFile(
  VerbContext context,
  String rawPath, {
  required String label,
}) {
  final resolved = resolveAgainstRoot(context, rawPath, label: '$label path');
  if (!File(resolved).existsSync() || !FileSystemEntity.isFileSync(resolved)) {
    throw ShipException(
      '$label `$rawPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return resolved;
}

/// Whether [candidate] is [base] or under it once links are resolved.
bool isSameOrWithin(String base, String candidate) {
  final realBase = resolveRealWithAncestors(base);
  final resolvedCandidate = resolveRealWithAncestors(candidate);
  return p.equals(realBase, resolvedCandidate) ||
      p.isWithin(realBase, resolvedCandidate);
}

/// A file a verb only reads, inside the repository or the system temporary
/// directory. A symbolic link is followed while it stays inside them.
File resolveRootOrTempFile(
  VerbContext context,
  String rawPath, {
  required String label,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw ShipException(
      '$label path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  final rootNorm = p.normalize(p.absolute(context.root));
  final tempNorm = p.normalize(p.absolute(Directory.systemTemp.path));
  final resolved = p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(rootNorm, trimmed));
  if (!isSameOrWithin(rootNorm, resolved) &&
      !isSameOrWithin(tempNorm, resolved)) {
    throw ShipException(
      'refusing $label `$rawPath` outside repository root and temp '
      'directory',
      exitCode: ExitCode.invalidFile,
    );
  }
  return File(resolved);
}

/// The directory secrets are exported to: inside the repository, the system
/// temporary directory or `RUNNER_TEMP`, outside `.git`, and reached without a
/// symbolic link below that base, since what is written there would follow it.
Directory resolveExportDirectory(
  VerbContext context,
  String rawPath, {
  required ShipHost host,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw const ShipException(
      'exportDirectory must be a non-empty valid path',
      exitCode: ExitCode.invalidFile,
    );
  }
  final rootNorm = p.normalize(p.absolute(context.root));
  final tempNorm = p.normalize(p.absolute(Directory.systemTemp.path));
  final rawRunnerTemp = host.envValue('RUNNER_TEMP', env: context.env)?.trim();
  String? runnerTempNorm;
  if (rawRunnerTemp != null &&
      rawRunnerTemp.isNotEmpty &&
      !rawRunnerTemp.contains('\x00') &&
      !rawRunnerTemp.contains('\r') &&
      !rawRunnerTemp.contains('\n') &&
      p.isAbsolute(rawRunnerTemp)) {
    final normalized = p.normalize(rawRunnerTemp);
    if (p.dirname(normalized) != normalized) {
      runnerTempNorm = normalized;
    }
  }
  final resolved = p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(rootNorm, trimmed));

  final inRoot = isSameOrWithin(rootNorm, resolved);
  final inTemp = isSameOrWithin(tempNorm, resolved);
  final inRunnerTemp =
      runnerTempNorm != null && isSameOrWithin(runnerTempNorm, resolved);
  if (!inRoot && !inTemp && !inRunnerTemp) {
    throw ShipException(
      'refusing exportDirectory `$rawPath` outside repository root, system '
      'scratch directory, and RUNNER_TEMP',
      exitCode: ExitCode.invalidFile,
    );
  }
  final realResolved = resolveRealWithAncestors(resolved);
  for (final path in [resolved, realResolved]) {
    if (p.split(path).any((s) => s.toLowerCase() == '.git')) {
      throw ShipException(
        'refusing exportDirectory `$rawPath` inside `.git`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  final matchingBase = [
    if (inRoot) rootNorm,
    if (inTemp) tempNorm,
    if (runnerTempNorm != null && inRunnerTemp) runnerTempNorm,
  ].first;
  // The walk ends at the first ancestor that is the base on disk, however it is
  // spelled: links that lead to the base are the machine's, not the export's.
  final realBase = resolveRealWithAncestors(matchingBase);
  var cursor = resolved;
  while (!p.equals(resolveRealWithAncestors(cursor), realBase)) {
    if (FileSystemEntity.isLinkSync(cursor)) {
      throw ShipException(
        'refusing exportDirectory `$rawPath` pointing to a symbolic link',
        exitCode: ExitCode.invalidFile,
      );
    }
    final parent = p.dirname(cursor);
    if (parent == cursor) {
      break;
    }
    cursor = parent;
  }
  return Directory(resolved);
}
