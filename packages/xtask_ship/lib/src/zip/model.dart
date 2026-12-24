/// What a ZIP archive holds: entries, their names and the errors over them.
library;

import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';

/// Exception thrown when a ZIP archive is malformed, unsafe, or unsupported.
final class ZipException extends ShipException {
  /// Creates a [ZipException] with a descriptive [message].
  ///
  /// Its exit code is [ExitCode.invalidFile]: an archive that cannot be read
  /// or written comes from what the configuration names.
  const ZipException(super.message) : super(exitCode: ExitCode.invalidFile);
}

/// Supported ZIP compression methods.
enum ZipCompressionMethod {
  /// Uncompressed storage (method 0).
  store(0),

  /// Raw RFC 1951 Deflate compression (method 8).
  deflate(8);

  const ZipCompressionMethod(this.code);

  /// Raw 16-bit ZIP compression method identifier.
  final int code;

  /// Resolves a raw ZIP compression [code], throwing [ZipException] if unknown.
  static ZipCompressionMethod fromCode(int code) => switch (code) {
    0 => ZipCompressionMethod.store,
    8 => ZipCompressionMethod.deflate,
    _ => throw ZipException('Unsupported ZIP compression method: $code'),
  };
}

// ---------------------------------------------------------------------------
// Path Safety & DOS Timestamps
// ---------------------------------------------------------------------------

final _windowsDrivePrefix = RegExp('^[A-Za-z]:');

/// Validates that [name] is a safe relative POSIX ZIP entry path.
///
/// Rejects empty names, NUL bytes, backslashes, POSIX/Windows absolute paths,
/// Windows drive prefixes, `.` or `..` segments, and interior empty segments
/// (`//`).
void validateZipEntryName(String name) {
  if (name.isEmpty) {
    throw const ZipException('ZIP entry name must not be empty');
  }
  if (name.contains('\x00')) {
    throw const ZipException('ZIP entry name must not contain NUL bytes');
  }
  if (name.contains(r'\')) {
    throw ZipException('ZIP entry name must use POSIX "/" separators: "$name"');
  }
  if (name.startsWith('/') || _windowsDrivePrefix.hasMatch(name)) {
    throw ZipException('ZIP entry name must be relative: "$name"');
  }
  final body = name.endsWith('/') ? name.substring(0, name.length - 1) : name;
  if (body.isEmpty) {
    throw ZipException('ZIP entry name must not be empty: "$name"');
  }
  for (final segment in body.split('/')) {
    if (segment.isEmpty) {
      throw ZipException(
        'ZIP entry name must not contain empty path segments ("//"): "$name"',
      );
    }
    if (segment == '.') {
      throw ZipException(
        'ZIP entry name must not contain "." segments: "$name"',
      );
    }
    if (segment == '..') {
      throw ZipException(
        'ZIP entry name escapes archive root via "..": "$name"',
      );
    }
  }
}

final _dosEpochUtc = DateTime.utc(1980);

// ---------------------------------------------------------------------------
// Entry Models
// ---------------------------------------------------------------------------

/// A ZIP archive entry with its decoded payload bytes.
final class ZipEntry {
  /// Creates a [ZipEntry] after validating [name].
  ZipEntry({
    required this.name,
    required Uint8List bytes,
    this.compressionMethod = ZipCompressionMethod.deflate,
    DateTime? lastModified,
  }) : bytes = Uint8List.fromList(bytes),
       lastModified = (lastModified ?? _dosEpochUtc).toUtc() {
    validateZipEntryName(name);
  }

  /// Relative POSIX entry path inside the archive (directories end with `/`).
  final String name;

  /// Uncompressed payload bytes.
  final Uint8List bytes;

  /// Compression method used for storing or reading this entry.
  final ZipCompressionMethod compressionMethod;

  /// Entry modification timestamp in UTC (DOS 2-second precision).
  final DateTime lastModified;

  /// Whether this entry represents a directory.
  bool get isDirectory => name.endsWith('/');
}

/// Central Directory metadata for an entry in a ZIP archive.
final class ZipEntryHeader {
  /// Creates a [ZipEntryHeader].
  const ZipEntryHeader({
    required this.name,
    required this.compressionMethod,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.crc32,
    required this.lastModified,
    this.isSymlink = false,
  });

  /// Relative POSIX entry path inside the archive.
  final String name;

  /// Compression method recorded in the Central Directory.
  final ZipCompressionMethod compressionMethod;

  /// Compressed payload size in bytes.
  final int compressedSize;

  /// Uncompressed payload size in bytes.
  final int uncompressedSize;

  /// Expected IEEE 802.3 CRC-32 checksum of the uncompressed payload.
  final int crc32;

  /// Entry modification timestamp in UTC.
  final DateTime lastModified;

  /// Whether POSIX `externalFileAttributes` marks this entry as a symlink.
  final bool isSymlink;

  /// Whether this entry represents a directory.
  bool get isDirectory => name.endsWith('/');
}
