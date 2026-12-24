/// Names and paths that configuration and stores give, checked before use.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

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
