/// Internal helpers: UTF-8 BOM, repository-relative POSIX paths, and a file
/// failure put into words.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

/// Strips a leading UTF-8 byte order mark from [text], if present.
String stripBom(String text) =>
    text.startsWith('\uFEFF') ? text.substring(1) : text;

/// Validates and normalizes [raw] as a relative POSIX path inside a root.
///
/// Rejects empty strings, backslashes, drive prefixes (`C:...`), POSIX/Windows
/// absolute paths, and any `..` segment **before** normalization so `lib/..`
/// does not collapse into `.`. Returns `null` if invalid or if [allowDot] is
/// false and the normalized path is `.`.
String? normalizeRelativePosixPath(String raw, {bool allowDot = true}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed.contains(r'\') ||
      p.isAbsolute(trimmed) ||
      p.windows.isAbsolute(trimmed) ||
      RegExp('^[A-Za-z]:').hasMatch(trimmed)) {
    return null;
  }
  final rawSegments = trimmed.split('/').where((segment) => segment.isNotEmpty);
  if (rawSegments.contains('..')) {
    return null;
  }
  final normalized = p.posix.normalize(trimmed);
  if (normalized == '..' ||
      normalized.startsWith('../') ||
      (!allowDot && normalized == '.')) {
    return null;
  }
  return normalized;
}

/// [error] as the first half of a sentence: what failed, and on which file.
String describeFailure(FileSystemException error) {
  final reason = error.osError?.message ?? error.message;
  return '${error.path ?? 'a file'}: $reason';
}

/// The packages a verb over several of them acts on: [packages] where the
/// project configured them, else those after `--`, else the member under
/// `each:`, else the task's directory.
List<String> targetPackages(VerbContext context, Iterable<String>? packages) {
  if (packages != null) {
    return packages.toList();
  }
  if (context.args.isNotEmpty) {
    return context.args;
  }
  if (context.member case final member?) {
    return [member];
  }
  final rel = p.relative(context.workingDirectory, from: context.root);
  if (rel.isEmpty || rel == '.') {
    return const ['.'];
  }
  return [p.posix.joinAll(p.split(rel))];
}
