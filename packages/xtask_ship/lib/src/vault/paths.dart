/// What a vault-relative path may be.
library;

import 'package:xtask/xtask.dart';

import '../common/errors.dart';

final _windowsDrivePrefix = RegExp('^[A-Za-z]:');

final gitShortNameSegment = RegExp(r'^\.?git~\d+$');

/// Validates and normalizes a POSIX vault-relative file path.
///
/// Rejects empty paths, leading/trailing `/`, Windows separators (`\`) or drive
/// prefixes, NUL or newline characters, empty segments (`//`), `.` or `..`,
/// segments ending with `.` or space (Windows NTFS canonicalization bypasses
/// such as `.git.` / `.git `), and any `.git` or Windows 8.3 `git~1` alias
/// segment (case-insensitively).
String validateVaultRelativePath(String relativePath) {
  if (relativePath.isEmpty || relativePath.trim().isEmpty) {
    throw const ShipException(
      'vault relative path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (relativePath.contains('\x00') ||
      relativePath.contains('\r') ||
      relativePath.contains('\n')) {
    throw const ShipException(
      'vault relative path contains control characters',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (relativePath.contains(r'\')) {
    throw ShipException(
      'vault relative path `$relativePath` must use `/` separators',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (relativePath.startsWith('/') || relativePath.endsWith('/')) {
    throw ShipException(
      'vault relative path `$relativePath` must not start or end with `/`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (_windowsDrivePrefix.hasMatch(relativePath)) {
    throw ShipException(
      'vault relative path `$relativePath` must not contain a drive prefix',
      exitCode: ExitCode.invalidFile,
    );
  }

  final segments = relativePath.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ShipException(
        'vault relative path `$relativePath` contains disallowed segment '
        '`$segment`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (segment.endsWith('.') || segment.endsWith(' ')) {
      throw ShipException(
        'vault relative path `$relativePath` contains disallowed trailing `.` '
        'or space in segment `$segment`',
        exitCode: ExitCode.invalidFile,
      );
    }
    final lower = segment.toLowerCase();
    if (lower == '.git' || gitShortNameSegment.hasMatch(lower)) {
      throw ShipException(
        'vault relative path `$relativePath` must not access `.git`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  return relativePath;
}

String? validateVaultPrefix(String? prefix) {
  if (prefix == null || prefix.isEmpty) {
    return null;
  }
  final normalized = prefix.endsWith('/')
      ? prefix.substring(0, prefix.length - 1)
      : prefix;
  if (normalized.isEmpty) {
    throw ShipException(
      'vault path prefix `$prefix` must not start with `/`',
      exitCode: ExitCode.invalidFile,
    );
  }
  validateVaultRelativePath(normalized);
  return prefix;
}

bool matchesPrefix(String path, String prefix) {
  if (prefix.endsWith('/')) {
    return path.startsWith(prefix);
  }
  return path == prefix || path.startsWith('$prefix/');
}
