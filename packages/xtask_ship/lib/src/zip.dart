/// Pure-Dart ZIP archive reader and writer with IEEE 802.3 CRC-32 validation.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '_internal.dart';

/// Default per-entry uncompressed size cap enforced by [ZipReader] (256 MiB).
const int defaultMaxEntryUncompressedBytes = 256 * 1024 * 1024;

/// Default cumulative uncompressed size cap enforced by [ZipReader] (1 GiB).
const int defaultMaxTotalUncompressedBytes = 1024 * 1024 * 1024;

const _maxStandardZipEntries = 0xfffe; // 65,534 (< 0xffff ZIP64 sentinel)
const _maxStandardZipUint32 = 0xfffffffe; // < 0xffffffff ZIP64 sentinel
const int _streamChunkBytes = 64 * 1024;

/// Exception thrown when a ZIP archive is malformed, unsafe, or unsupported.
final class ZipException implements Exception {
  /// Creates a [ZipException] with a descriptive [message].
  const ZipException(this.message);

  /// Human-readable description of the ZIP error.
  final String message;

  @override
  String toString() => 'ZipException: $message';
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
// IEEE 802.3 CRC-32
// ---------------------------------------------------------------------------

final Uint32List _crc32Table = _buildCrc32Table();

Uint32List _buildCrc32Table() {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      if ((c & 1) != 0) {
        c = 0xedb88320 ^ (c >>> 1);
      } else {
        c = c >>> 1;
      }
    }
    table[n] = c & 0xffffffff;
  }
  return table;
}

int _crc32Update(int crc, List<int> bytes, [int? length]) {
  final end = length ?? bytes.length;
  var c = crc;
  for (var i = 0; i < end; i++) {
    c = _crc32Table[(c ^ (bytes[i] & 0xff)) & 0xff] ^ (c >>> 8);
  }
  return c;
}

/// Computes the unsigned 32-bit IEEE 802.3 CRC-32 checksum of [bytes].
int crc32(List<int> bytes) =>
    (_crc32Update(0xffffffff, bytes) ^ 0xffffffff) & 0xffffffff;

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

(int, int) _encodeDosDateTime(DateTime dateTime) {
  final utc = dateTime.toUtc();
  final clampedYear = utc.year < 1980
      ? 1980
      : (utc.year > 2107 ? 2107 : utc.year);
  final dosTime =
      ((utc.hour & 0x1f) << 11) |
      ((utc.minute & 0x3f) << 5) |
      ((utc.second ~/ 2) & 0x1f);
  final dosDate =
      (((clampedYear - 1980) & 0x7f) << 9) |
      ((utc.month & 0x0f) << 5) |
      (utc.day & 0x1f);
  return (dosTime, dosDate);
}

DateTime _decodeDosDateTime(int dosTime, int dosDate) {
  final year = ((dosDate >>> 9) & 0x7f) + 1980;
  final month = ((dosDate >>> 5) & 0x0f).clamp(1, 12);
  final day = (dosDate & 0x1f).clamp(1, 31);
  final hour = ((dosTime >>> 11) & 0x1f).clamp(0, 23);
  final minute = ((dosTime >>> 5) & 0x3f).clamp(0, 59);
  final second = ((dosTime & 0x1f) * 2).clamp(0, 58);
  return DateTime.utc(year, month, day, hour, minute, second);
}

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

final class _IndexedEntry {
  const _IndexedEntry({
    required this.header,
    required this.localHeaderOffset,
    required this.rawNameBytes,
  });

  final ZipEntryHeader header;
  final int localHeaderOffset;
  final Uint8List rawNameBytes;
}

// ---------------------------------------------------------------------------
// Binary Helpers (Little-Endian)
// ---------------------------------------------------------------------------

const _sigLocalFileHeader = 0x04034b50;
const _sigCentralDirHeader = 0x02014b50;
const _sigEocd = 0x06054b50;
const _sigZip64Eocd = 0x06064b50;
const _sigZip64Locator = 0x07064b50;
const _flagEncrypted = 0x0001;
const _flagDataDescriptor = 0x0008;
const _flagUtf8 = 0x0800;

int _readU16Le(Uint8List b, int o) => b[o] | (b[o + 1] << 8);

int _readU32Le(Uint8List b, int o) =>
    (b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)) & 0xffffffff;

int _readU64LeChecked(Uint8List b, int o) {
  final low = _readU32Le(b, o);
  final high = _readU32Le(b, o + 4);
  if (high > 0x001fffff) {
    throw const ZipException(
      'ZIP64 64-bit size/offset exceeds supported range',
    );
  }
  return high * 0x100000000 + low;
}

void _writeU16Le(BytesBuilder out, int v) {
  out.add(<int>[v & 0xff, (v >>> 8) & 0xff]);
}

void _writeU32Le(BytesBuilder out, int v) {
  out.add(<int>[
    v & 0xff,
    (v >>> 8) & 0xff,
    (v >>> 16) & 0xff,
    (v >>> 24) & 0xff,
  ]);
}

String _decodeEntryName(Uint8List rawBytes, int flags) {
  if ((flags & _flagUtf8) != 0) {
    try {
      return utf8.decode(rawBytes);
    } on FormatException {
      throw const ZipException('Invalid UTF-8 ZIP entry filename');
    }
  }
  try {
    return utf8.decode(rawBytes);
  } on FormatException {
    return latin1.decode(rawBytes);
  }
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

final class _BoundedBytesSink implements Sink<List<int>> {
  _BoundedBytesSink(this.maxBytes, this.entryName);

  final int maxBytes;
  final String entryName;
  final _builder = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (_builder.length + data.length > maxBytes) {
      throw ZipException(
        'Inflated ZIP entry "$entryName" exceeds declared size '
        '($maxBytes bytes)',
      );
    }
    _builder.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _builder.takeBytes();
}

Uint8List _inflateBounded(
  Uint8List compressed,
  int maxBytes,
  String entryName,
) {
  final outSink = _BoundedBytesSink(maxBytes, entryName);
  final inSink = ZLibDecoder(raw: true).startChunkedConversion(outSink);
  var closed = false;
  try {
    const chunkSize = 4096;
    if (compressed.isEmpty) {
      inSink.add(const <int>[]);
    } else {
      for (var offset = 0; offset < compressed.length; offset += chunkSize) {
        final end = min(offset + chunkSize, compressed.length);
        inSink.add(Uint8List.sublistView(compressed, offset, end));
      }
    }
    closed = true;
    inSink.close();
  } on ZipException {
    if (!closed) {
      try {
        inSink.close();
      } on FormatException {
        // Ignore truncated-stream cleanup errors after early size-limit abort.
      } on IOException {
        // Ignore native cleanup errors after early size-limit abort.
      } on ZipException {
        // Ignore secondary size overflow triggered while flushing on abort.
      }
    }
    rethrow;
  } on FormatException catch (error) {
    throw ZipException(
      'Failed to inflate ZIP entry "$entryName": ${error.message}',
    );
  } on IOException catch (error) {
    throw ZipException('Failed to inflate ZIP entry "$entryName": $error');
  } finally {
    if (!closed) {
      try {
        inSink.close();
      } on FormatException {
        // Ignore cleanup errors after early abort or invalid stream.
      } on IOException {
        // Ignore cleanup errors after early abort or invalid stream.
      } on ZipException {
        // Ignore secondary size overflow while flushing on abort.
      }
    }
  }
  return outSink.takeBytes();
}

// ---------------------------------------------------------------------------
// Random-Access ZIP Source Abstraction
// ---------------------------------------------------------------------------

abstract interface class _ZipReadHandle {
  int get length;

  Uint8List readRange(int offset, int count);
}

abstract interface class _ZipSource {
  T withSession<T>(T Function(_ZipReadHandle handle) action);
}

final class _BytesReadHandle implements _ZipReadHandle {
  const _BytesReadHandle(this._bytes);

  final Uint8List _bytes;

  @override
  int get length => _bytes.length;

  @override
  Uint8List readRange(int offset, int count) {
    if (offset < 0 ||
        count < 0 ||
        offset > _bytes.length ||
        count > _bytes.length - offset) {
      throw const ZipException('ZIP read out of bounds');
    }
    return Uint8List.sublistView(_bytes, offset, offset + count);
  }
}

final class _BytesZipSource implements _ZipSource {
  const _BytesZipSource(this._bytes);

  final Uint8List _bytes;

  @override
  T withSession<T>(T Function(_ZipReadHandle handle) action) =>
      action(_BytesReadHandle(_bytes));
}

final class _RafReadHandle implements _ZipReadHandle {
  const _RafReadHandle(this._raf, this.length);

  final RandomAccessFile _raf;

  @override
  final int length;

  @override
  Uint8List readRange(int offset, int count) {
    if (offset < 0 || count < 0 || offset > length || count > length - offset) {
      throw const ZipException('ZIP read out of bounds');
    }
    if (count == 0) {
      return Uint8List(0);
    }
    _raf.setPositionSync(offset);
    final out = Uint8List(count);
    var filled = 0;
    while (filled < count) {
      final read = _raf.readIntoSync(out, filled, count);
      if (read == 0) {
        throw const ZipException('Unexpected EOF while reading ZIP archive');
      }
      filled += read;
    }
    return out;
  }
}

final class _FileZipSource implements _ZipSource {
  const _FileZipSource(this._file);

  final File _file;

  @override
  T withSession<T>(T Function(_ZipReadHandle handle) action) {
    final raf = _file.openSync();
    try {
      return action(_RafReadHandle(raf, raf.lengthSync()));
    } finally {
      raf.closeSync();
    }
  }
}

// ---------------------------------------------------------------------------
// ZipReader
// ---------------------------------------------------------------------------

/// Strict, bounds-checked pure-Dart ZIP reader.
///
/// Validates End of Central Directory, Central Directory headers, Local File
/// Headers, entry path safety (rejecting zip-slip traversal), non-overlapping
/// entry spans, zip-bomb uncompressed size caps, and CRC-32.
///
/// [ZipReader.fromFile] reads only the EOCD, Central Directory, and the
/// requested entry ranges on demand via [RandomAccessFile] (closing the file
/// handle after each operation), keeping memory usage proportional to the
/// Central Directory rather than the entire archive.
final class ZipReader {
  ZipReader._(
    this._source,
    this._cdOffset,
    List<_IndexedEntry> entries, {
    required this.maxEntryUncompressedBytes,
    required this.maxTotalUncompressedBytes,
  }) : _entries = List.unmodifiable(entries),
       _byName = Map.unmodifiable(<String, _IndexedEntry>{
         for (final entry in entries) entry.header.name: entry,
       });

  /// Parses a ZIP archive from raw [bytes].
  factory ZipReader.fromBytes(
    Uint8List bytes, {
    int maxEntryUncompressedBytes = defaultMaxEntryUncompressedBytes,
    int maxTotalUncompressedBytes = defaultMaxTotalUncompressedBytes,
    int maxCentralDirectoryBytes = 64 * 1024 * 1024,
  }) => ZipReader._fromSource(
    _BytesZipSource(Uint8List.fromList(bytes)),
    maxEntryUncompressedBytes: maxEntryUncompressedBytes,
    maxTotalUncompressedBytes: maxTotalUncompressedBytes,
    maxCentralDirectoryBytes: maxCentralDirectoryBytes,
  );

  /// Indexes a ZIP archive from [file] without loading the entire file into
  /// memory.
  ///
  /// Opens and closes [file] per indexing or read call so no file descriptor is
  /// held open between operations.
  ///
  /// Entry names are case-sensitive, so only an exact repeat is a duplicate.
  /// Set [refuseCaseCollisions] for an archive that gets extracted by name:
  /// on a case-insensitive disk `a` and `A` are one file, and the later entry
  /// silently replaces the one that was inspected.
  factory ZipReader.fromFile(
    File file, {
    int maxEntryUncompressedBytes = defaultMaxEntryUncompressedBytes,
    int maxTotalUncompressedBytes = defaultMaxTotalUncompressedBytes,
    int maxCentralDirectoryBytes = 64 * 1024 * 1024,
    bool refuseCaseCollisions = false,
  }) => ZipReader._fromSource(
    _FileZipSource(file),
    refuseCaseCollisions: refuseCaseCollisions,
    maxEntryUncompressedBytes: maxEntryUncompressedBytes,
    maxTotalUncompressedBytes: maxTotalUncompressedBytes,
    maxCentralDirectoryBytes: maxCentralDirectoryBytes,
  );

  factory ZipReader._fromSource(
    _ZipSource source, {
    required int maxEntryUncompressedBytes,
    required int maxTotalUncompressedBytes,
    required int maxCentralDirectoryBytes,
    bool refuseCaseCollisions = false,
  }) {
    if (maxEntryUncompressedBytes < 0) {
      throw ArgumentError.value(
        maxEntryUncompressedBytes,
        'maxEntryUncompressedBytes',
        'must be non-negative',
      );
    }
    if (maxTotalUncompressedBytes < 0) {
      throw ArgumentError.value(
        maxTotalUncompressedBytes,
        'maxTotalUncompressedBytes',
        'must be non-negative',
      );
    }
    if (maxCentralDirectoryBytes < 0) {
      throw ArgumentError.value(
        maxCentralDirectoryBytes,
        'maxCentralDirectoryBytes',
        'must be non-negative',
      );
    }

    return source.withSession((handle) {
      final archiveLength = handle.length;
      if (archiveLength < 22) {
        throw const ZipException('ZIP archive is too small to contain EOCD');
      }

      final tailStart = max(0, archiveLength - 22 - 0xffff);
      final tail = handle.readRange(tailStart, archiveLength - tailStart);
      final eocdRel = _findEocdOffset(tail);
      final eocdOffset = tailStart + eocdRel;

      var diskNumber = _readU16Le(tail, eocdRel + 4);
      var cdDisk = _readU16Le(tail, eocdRel + 6);
      var entriesOnDisk = _readU16Le(tail, eocdRel + 8);
      var totalEntries = _readU16Le(tail, eocdRel + 10);
      var cdSize = _readU32Le(tail, eocdRel + 12);
      var cdOffset = _readU32Le(tail, eocdRel + 16);

      if ((diskNumber != 0 && diskNumber != 0xffff) ||
          (cdDisk != 0 && cdDisk != 0xffff)) {
        throw const ZipException('Multi-disk ZIP archives are not supported');
      }

      final needsZip64 =
          diskNumber == 0xffff ||
          cdDisk == 0xffff ||
          entriesOnDisk == 0xffff ||
          totalEntries == 0xffff ||
          cdSize == 0xffffffff ||
          cdOffset == 0xffffffff;

      var cdLimit = eocdOffset;
      if (needsZip64) {
        if (eocdOffset < 20) {
          throw const ZipException(
            'Missing ZIP64 End of Central Directory locator',
          );
        }
        final locatorOffset = eocdOffset - 20;
        final locator = handle.readRange(locatorOffset, 20);
        if (_readU32Le(locator, 0) != _sigZip64Locator) {
          throw const ZipException(
            'Missing ZIP64 End of Central Directory locator',
          );
        }
        final zip64Disk = _readU32Le(locator, 4);
        final zip64EocdOffset = _readU64LeChecked(locator, 8);
        final totalDisks = _readU32Le(locator, 16);
        if (zip64Disk != 0 || totalDisks > 1) {
          throw const ZipException(
            'Multi-disk ZIP64 archives are not supported',
          );
        }
        if (zip64EocdOffset < 0 ||
            locatorOffset < 56 ||
            zip64EocdOffset > locatorOffset - 56) {
          throw const ZipException('ZIP64 EOCD offset out of bounds');
        }
        final zip64Eocd = handle.readRange(zip64EocdOffset, 56);
        if (_readU32Le(zip64Eocd, 0) != _sigZip64Eocd) {
          throw const ZipException('Invalid ZIP64 EOCD signature');
        }
        final zip64RecordSize = _readU64LeChecked(zip64Eocd, 4);
        if (zip64RecordSize < 44 ||
            zip64RecordSize > locatorOffset - zip64EocdOffset - 12) {
          throw const ZipException('ZIP64 EOCD record size out of bounds');
        }
        diskNumber = _readU32Le(zip64Eocd, 16);
        cdDisk = _readU32Le(zip64Eocd, 20);
        entriesOnDisk = _readU64LeChecked(zip64Eocd, 24);
        totalEntries = _readU64LeChecked(zip64Eocd, 32);
        cdSize = _readU64LeChecked(zip64Eocd, 40);
        cdOffset = _readU64LeChecked(zip64Eocd, 48);
        cdLimit = zip64EocdOffset;
      }

      if (diskNumber != 0 || cdDisk != 0) {
        throw const ZipException('Multi-disk ZIP archives are not supported');
      }
      if (entriesOnDisk != totalEntries) {
        throw const ZipException('Multi-disk or inconsistent ZIP entry count');
      }
      if (cdOffset < 0 ||
          cdSize < 0 ||
          cdOffset > cdLimit ||
          cdSize > cdLimit - cdOffset) {
        throw const ZipException(
          'Central Directory bounds exceed archive size',
        );
      }

      if (cdSize > maxCentralDirectoryBytes) {
        throw ZipException(
          'Central Directory size ($cdSize bytes) exceeds maximum allowed '
          '($maxCentralDirectoryBytes bytes)',
        );
      }

      final cdBuffer = handle.readRange(cdOffset, cdSize);
      final indexed = <_IndexedEntry>[];
      final seenNames = <String>{};
      final seenFolded = <String, String>{};
      var pos = 0;

      for (var i = 0; i < totalEntries; i++) {
        if (pos + 46 > cdSize) {
          throw const ZipException('Truncated Central Directory entry header');
        }
        if (_readU32Le(cdBuffer, pos) != _sigCentralDirHeader) {
          throw const ZipException('Invalid Central Directory entry signature');
        }
        final versionMadeBy = _readU16Le(cdBuffer, pos + 4);
        final flags = _readU16Le(cdBuffer, pos + 8);
        if ((flags & _flagEncrypted) != 0) {
          throw const ZipException('Encrypted ZIP entries are not supported');
        }
        final methodCode = _readU16Le(cdBuffer, pos + 10);
        final method = ZipCompressionMethod.fromCode(methodCode);
        final dosTime = _readU16Le(cdBuffer, pos + 12);
        final dosDate = _readU16Le(cdBuffer, pos + 14);
        final expectedCrc = _readU32Le(cdBuffer, pos + 16);
        var compressedSize = _readU32Le(cdBuffer, pos + 20);
        var uncompressedSize = _readU32Le(cdBuffer, pos + 24);
        final nameLen = _readU16Le(cdBuffer, pos + 28);
        final extraLen = _readU16Le(cdBuffer, pos + 30);
        final commentLen = _readU16Le(cdBuffer, pos + 32);
        var entryDisk = _readU16Le(cdBuffer, pos + 34);
        final externalAttrs = _readU32Le(cdBuffer, pos + 38);
        var localHeaderOffset = _readU32Le(cdBuffer, pos + 42);
        final isSymlink =
            (versionMadeBy >> 8) == 3 &&
            ((externalAttrs >>> 16) & 0xf000) == 0xa000;

        if (entryDisk != 0 && entryDisk != 0xffff) {
          throw const ZipException('Multi-disk ZIP entries are not supported');
        }

        final nextPos = pos + 46 + nameLen + extraLen + commentLen;
        if (nextPos > cdSize) {
          throw const ZipException(
            'Central Directory variable fields exceed directory bounds',
          );
        }

        final rawNameBytes = Uint8List.sublistView(
          cdBuffer,
          pos + 46,
          pos + 46 + nameLen,
        );
        final name = _decodeEntryName(rawNameBytes, flags);
        validateZipEntryName(name);
        if (!seenNames.add(name)) {
          throw ZipException('Duplicate ZIP entry name: "$name"');
        }
        if (refuseCaseCollisions) {
          final other = seenFolded[name.toLowerCase()];
          if (other != null) {
            throw ZipException(
              'entry names "$other" and "$name" differ only in letter case '
              'and would overwrite each other on a case-insensitive disk; '
              'rename one of them and rebuild',
            );
          }
          seenFolded[name.toLowerCase()] = name;
        }

        if (compressedSize == 0xffffffff ||
            uncompressedSize == 0xffffffff ||
            localHeaderOffset == 0xffffffff ||
            entryDisk == 0xffff) {
          final extraStart = pos + 46 + nameLen;
          final extraEnd = extraStart + extraLen;
          final zip64 = _parseZip64Extra(
            cdBuffer,
            extraStart,
            extraEnd,
            needUncompressed: uncompressedSize == 0xffffffff,
            needCompressed: compressedSize == 0xffffffff,
            needOffset: localHeaderOffset == 0xffffffff,
            needDisk: entryDisk == 0xffff,
          );
          if (zip64.$1 != null) {
            uncompressedSize = zip64.$1!;
          }
          if (zip64.$2 != null) {
            compressedSize = zip64.$2!;
          }
          if (zip64.$3 != null) {
            localHeaderOffset = zip64.$3!;
          }
          if (zip64.$4 != null) {
            entryDisk = zip64.$4!;
          }
        }

        if (entryDisk != 0) {
          throw const ZipException('Multi-disk ZIP entries are not supported');
        }
        if (localHeaderOffset < 0 ||
            cdOffset < 30 ||
            localHeaderOffset > cdOffset - 30) {
          throw ZipException(
            'Local File Header offset out of bounds for "$name"',
          );
        }
        if (compressedSize < 0 || uncompressedSize < 0) {
          throw ZipException('Negative ZIP entry size for "$name"');
        }

        indexed.add(
          _IndexedEntry(
            header: ZipEntryHeader(
              name: name,
              compressionMethod: method,
              compressedSize: compressedSize,
              uncompressedSize: uncompressedSize,
              crc32: expectedCrc,
              lastModified: _decodeDosDateTime(dosTime, dosDate),
              isSymlink: isSymlink,
            ),
            localHeaderOffset: localHeaderOffset,
            rawNameBytes: Uint8List.fromList(rawNameBytes),
          ),
        );
        pos = nextPos;
      }

      if (pos != cdSize) {
        throw const ZipException(
          'Trailing bytes inside Central Directory after declared entries',
        );
      }

      // Reject overlapping local entry spans upfront (defeats overlapping-span
      // zip bombs in O(N log N) without decompressing any entry). Uses
      // subtraction checks so huge ZIP64 sizes can never wrap 64-bit ints.
      if (indexed.length > 1) {
        final byOffset = List<_IndexedEntry>.of(indexed)
          ..sort((a, b) => a.localHeaderOffset.compareTo(b.localHeaderOffset));
        for (var i = 0; i < byOffset.length - 1; i++) {
          final prev = byOffset[i];
          final next = byOffset[i + 1];
          final gap = next.localHeaderOffset - prev.localHeaderOffset;
          final minFixed = 30 + prev.rawNameBytes.length;
          if (gap < minFixed || prev.header.compressedSize > gap - minFixed) {
            throw ZipException(
              'Overlapping ZIP entry spans detected between '
              '"${prev.header.name}" and "${next.header.name}"',
            );
          }
        }
      }

      return ZipReader._(
        source,
        cdOffset,
        indexed,
        maxEntryUncompressedBytes: maxEntryUncompressedBytes,
        maxTotalUncompressedBytes: maxTotalUncompressedBytes,
      );
    });
  }

  final _ZipSource _source;
  final int _cdOffset;
  final List<_IndexedEntry> _entries;
  final Map<String, _IndexedEntry> _byName;

  /// Maximum uncompressed byte size allowed for any single entry.
  final int maxEntryUncompressedBytes;

  /// Maximum cumulative uncompressed byte size allowed across decoded entries.
  final int maxTotalUncompressedBytes;

  var _totalUncompressedRead = 0;

  static int _findEocdOffset(Uint8List bytes) {
    final minOffset = max(0, bytes.length - 22 - 0xffff);
    for (var offset = bytes.length - 22; offset >= minOffset; offset--) {
      if (_readU32Le(bytes, offset) == _sigEocd) {
        final commentLen = _readU16Le(bytes, offset + 20);
        if (offset + 22 + commentLen == bytes.length) {
          return offset;
        }
      }
    }
    throw const ZipException('End of Central Directory record not found');
  }

  static (int?, int?, int?, int?) _parseZip64Extra(
    Uint8List buffer,
    int start,
    int end, {
    required bool needUncompressed,
    required bool needCompressed,
    required bool needOffset,
    required bool needDisk,
  }) {
    var pos = start;
    while (pos + 4 <= end) {
      final headerId = _readU16Le(buffer, pos);
      final dataSize = _readU16Le(buffer, pos + 2);
      pos += 4;
      if (pos + dataSize > end) {
        throw const ZipException('Truncated ZIP extra field');
      }
      if (headerId == 0x0001) {
        var fieldPos = pos;
        final fieldEnd = pos + dataSize;
        int? uncompressed;
        int? compressed;
        int? offset;
        int? disk;
        if (needUncompressed) {
          if (fieldPos + 8 > fieldEnd) {
            throw const ZipException('Truncated ZIP64 uncompressed size');
          }
          uncompressed = _readU64LeChecked(buffer, fieldPos);
          fieldPos += 8;
        }
        if (needCompressed) {
          if (fieldPos + 8 > fieldEnd) {
            throw const ZipException('Truncated ZIP64 compressed size');
          }
          compressed = _readU64LeChecked(buffer, fieldPos);
          fieldPos += 8;
        }
        if (needOffset) {
          if (fieldPos + 8 > fieldEnd) {
            throw const ZipException('Truncated ZIP64 local header offset');
          }
          offset = _readU64LeChecked(buffer, fieldPos);
          fieldPos += 8;
        }
        if (needDisk) {
          if (fieldPos + 4 > fieldEnd) {
            throw const ZipException('Truncated ZIP64 disk start number');
          }
          disk = _readU32Le(buffer, fieldPos);
          fieldPos += 4;
        }
        return (uncompressed, compressed, offset, disk);
      }
      pos += dataSize;
    }
    throw const ZipException('Missing ZIP64 extended information extra field');
  }

  /// Returns Central Directory metadata for all entries in archive order.
  List<ZipEntryHeader> listEntries() =>
      List.unmodifiable(<ZipEntryHeader>[for (final e in _entries) e.header]);

  /// Whether an entry named [name] exists in this archive.
  bool containsEntry(String name) => _byName.containsKey(name);

  /// Reads, decompresses, and CRC-32-verifies the entry named [name].
  ///
  /// Returns `null` if no entry with [name] exists.
  ZipEntry? readEntry(String name) {
    final indexed = _byName[name];
    if (indexed == null) {
      return null;
    }
    return _source.withSession(
      (handle) => _decodeEntryWithHandle(handle, indexed).entry,
    );
  }

  /// Reads and verifies all entries whose names match [predicate].
  List<ZipEntry> findEntries(bool Function(String name) predicate) {
    final matched = <_IndexedEntry>[
      for (final entry in _entries)
        if (predicate(entry.header.name)) entry,
    ];
    if (matched.isEmpty) {
      return const <ZipEntry>[];
    }
    return _source.withSession((handle) {
      final results = <ZipEntry>[];
      for (final entry in matched) {
        results.add(_decodeEntryWithHandle(handle, entry).entry);
      }
      return results;
    });
  }

  /// Reads and verifies every entry in the archive in archive order, enforcing
  /// [maxEntryUncompressedBytes], [maxTotalUncompressedBytes], and exact
  /// non-overlapping local spans.
  List<ZipEntry> readAllEntries() {
    if (_entries.isEmpty) {
      return const <ZipEntry>[];
    }
    var declaredTotal = 0;
    for (final entry in _entries) {
      final size = entry.header.uncompressedSize;
      if (size > maxEntryUncompressedBytes) {
        throw ZipException(
          'ZIP entry "${entry.header.name}" uncompressed size ($size bytes) '
          'exceeds limit ($maxEntryUncompressedBytes bytes)',
        );
      }
      if (size > maxTotalUncompressedBytes - declaredTotal) {
        throw ZipException(
          'Total ZIP uncompressed size exceeds limit '
          '($maxTotalUncompressedBytes bytes)',
        );
      }
      declaredTotal += size;
    }

    return _source.withSession((handle) {
      final results = <ZipEntry>[];
      final spans = <(int start, int end, String name)>[];
      for (final entry in _entries) {
        final decoded = _decodeEntryWithHandle(handle, entry);
        spans.add((
          entry.localHeaderOffset,
          decoded.dataEnd,
          entry.header.name,
        ));
        results.add(decoded.entry);
      }
      if (spans.length > 1) {
        spans.sort((a, b) => a.$1.compareTo(b.$1));
        for (var i = 0; i < spans.length - 1; i++) {
          if (spans[i + 1].$1 < spans[i].$2) {
            throw ZipException(
              'Overlapping ZIP entry spans detected between '
              '"${spans[i].$3}" and "${spans[i + 1].$3}"',
            );
          }
        }
      }
      return results;
    });
  }

  ({ZipEntry entry, int dataEnd}) _decodeEntryWithHandle(
    _ZipReadHandle handle,
    _IndexedEntry indexed,
  ) {
    final h = indexed.header;
    if (h.uncompressedSize > maxEntryUncompressedBytes) {
      throw ZipException(
        'ZIP entry "${h.name}" uncompressed size (${h.uncompressedSize} '
        'bytes) exceeds limit ($maxEntryUncompressedBytes bytes)',
      );
    }
    if (h.uncompressedSize >
        maxTotalUncompressedBytes - _totalUncompressedRead) {
      throw ZipException(
        'Cumulative uncompressed ZIP size exceeds limit '
        '($maxTotalUncompressedBytes bytes) while reading "${h.name}"',
      );
    }

    final lfh = indexed.localHeaderOffset;
    if (lfh < 0 || _cdOffset < 30 || lfh > _cdOffset - 30) {
      throw ZipException('Local File Header out of bounds for "${h.name}"');
    }
    final lfhBytes = handle.readRange(lfh, 30);
    if (_readU32Le(lfhBytes, 0) != _sigLocalFileHeader) {
      throw ZipException('Invalid Local File Header signature for "${h.name}"');
    }
    final localFlags = _readU16Le(lfhBytes, 6);
    if ((localFlags & _flagEncrypted) != 0) {
      throw ZipException('Encrypted ZIP entry not supported: "${h.name}"');
    }
    final localMethodCode = _readU16Le(lfhBytes, 8);
    if (localMethodCode != h.compressionMethod.code) {
      throw ZipException(
        'Local/Central compression method mismatch for "${h.name}"',
      );
    }
    final localCrc = _readU32Le(lfhBytes, 14);
    final localCompressed = _readU32Le(lfhBytes, 18);
    final localUncompressed = _readU32Le(lfhBytes, 22);
    final localNameLen = _readU16Le(lfhBytes, 26);
    final localExtraLen = _readU16Le(lfhBytes, 28);

    final nameStart = lfh + 30;
    if (localNameLen + localExtraLen > _cdOffset - nameStart) {
      throw ZipException(
        'Local File Header variable fields overlap Central Directory for '
        '"${h.name}"',
      );
    }
    final dataStart = nameStart + localNameLen + localExtraLen;
    final localNameBytes = handle.readRange(nameStart, localNameLen);
    if (!_bytesEqual(localNameBytes, indexed.rawNameBytes)) {
      throw ZipException(
        'Local/Central filename mismatch for "${h.name}"',
      );
    }

    if ((localFlags & _flagDataDescriptor) == 0) {
      if (localCrc != h.crc32) {
        throw ZipException('Local/Central CRC-32 mismatch for "${h.name}"');
      }
      if (localCompressed != 0xffffffff &&
          localCompressed != h.compressedSize) {
        throw ZipException(
          'Local/Central compressed size mismatch for "${h.name}"',
        );
      }
      if (localUncompressed != 0xffffffff &&
          localUncompressed != h.uncompressedSize) {
        throw ZipException(
          'Local/Central uncompressed size mismatch for "${h.name}"',
        );
      }
    }

    if (h.compressedSize < 0 || h.compressedSize > _cdOffset - dataStart) {
      throw ZipException(
        'Compressed entry data overlaps Central Directory for "${h.name}"',
      );
    }
    final dataEnd = dataStart + h.compressedSize;
    if (h.compressionMethod == ZipCompressionMethod.store &&
        h.compressedSize != h.uncompressedSize) {
      throw ZipException('Stored ZIP entry size mismatch for "${h.name}"');
    }
    final compressed = handle.readRange(dataStart, h.compressedSize);

    final effectiveMax = min(h.uncompressedSize, maxEntryUncompressedBytes);
    Uint8List uncompressed;
    switch (h.compressionMethod) {
      case ZipCompressionMethod.store:
        uncompressed = Uint8List.fromList(compressed);
      case ZipCompressionMethod.deflate:
        uncompressed = _inflateBounded(compressed, effectiveMax, h.name);
    }

    if (uncompressed.length != h.uncompressedSize) {
      throw ZipException(
        'Uncompressed size mismatch for "${h.name}": expected '
        '${h.uncompressedSize}, got ${uncompressed.length}',
      );
    }

    final actualCrc = crc32(uncompressed);
    if (actualCrc != h.crc32) {
      throw ZipException(
        'CRC-32 mismatch for "${h.name}": expected '
        '0x${h.crc32.toRadixString(16).padLeft(8, '0')}, got '
        '0x${actualCrc.toRadixString(16).padLeft(8, '0')}',
      );
    }

    _totalUncompressedRead += uncompressed.length;

    return (
      entry: ZipEntry(
        name: h.name,
        bytes: uncompressed,
        compressionMethod: h.compressionMethod,
        lastModified: h.lastModified,
      ),
      dataEnd: dataEnd,
    );
  }
}

/// Parses a ZIP archive from raw [bytes].
ZipReader readZipBytes(
  Uint8List bytes, {
  int maxEntryUncompressedBytes = defaultMaxEntryUncompressedBytes,
  int maxTotalUncompressedBytes = defaultMaxTotalUncompressedBytes,
}) => ZipReader.fromBytes(
  bytes,
  maxEntryUncompressedBytes: maxEntryUncompressedBytes,
  maxTotalUncompressedBytes: maxTotalUncompressedBytes,
);

/// Indexes a ZIP archive from [file] using bounded random-access reads.
ZipReader readZipFile(
  File file, {
  int maxEntryUncompressedBytes = defaultMaxEntryUncompressedBytes,
  int maxTotalUncompressedBytes = defaultMaxTotalUncompressedBytes,
}) => ZipReader.fromFile(
  file,
  maxEntryUncompressedBytes: maxEntryUncompressedBytes,
  maxTotalUncompressedBytes: maxTotalUncompressedBytes,
);

// ---------------------------------------------------------------------------
// ZipWriter
// ---------------------------------------------------------------------------

final class _WrittenEntryRecord {
  const _WrittenEntryRecord({
    required this.nameBytes,
    required this.methodCode,
    required this.dosTime,
    required this.dosDate,
    required this.crc32,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
    required this.isDirectory,
  });

  final Uint8List nameBytes;
  final int methodCode;
  final int dosTime;
  final int dosDate;
  final int crc32;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;
  final bool isDirectory;
}

final class _CountingFileSink implements Sink<List<int>> {
  _CountingFileSink(this._raf, this._onBytes);

  final RandomAccessFile _raf;
  final void Function(int count) _onBytes;

  @override
  void add(List<int> data) {
    if (data.isEmpty) {
      return;
    }
    _raf.writeFromSync(data);
    _onBytes(data.length);
  }

  @override
  void close() {}
}

/// Pure-Dart standard ZIP writer (Store and raw Deflate, UTF-8 names, CRC-32).
final class ZipWriter {
  const ZipWriter._();

  /// Encodes [entries] into a standard ZIP archive byte buffer.
  static Uint8List writeBytes(Iterable<ZipEntry> entries) {
    final entryList = entries.toList();
    if (entryList.length > _maxStandardZipEntries) {
      throw const ZipException(
        'Standard ZIP supports at most $_maxStandardZipEntries entries '
        'without ZIP64',
      );
    }

    final out = BytesBuilder(copy: false);
    final records = <_WrittenEntryRecord>[];
    final seenNames = <String>{};
    final deflateCodec = ZLibCodec(raw: true);

    for (final entry in entryList) {
      validateZipEntryName(entry.name);
      if (!seenNames.add(entry.name.toLowerCase())) {
        throw ZipException('Duplicate ZIP entry name: "${entry.name}"');
      }
      final nameBytes = Uint8List.fromList(utf8.encode(entry.name));
      if (nameBytes.length > 0xffff) {
        throw ZipException(
          'ZIP entry name exceeds 65535 bytes: "${entry.name}"',
        );
      }

      final payload = entry.isDirectory ? Uint8List(0) : entry.bytes;
      final method = entry.isDirectory
          ? ZipCompressionMethod.store
          : entry.compressionMethod;
      final compressed = switch (method) {
        ZipCompressionMethod.store => payload,
        ZipCompressionMethod.deflate => Uint8List.fromList(
          deflateCodec.encode(payload),
        ),
      };

      if (payload.length > _maxStandardZipUint32 ||
          compressed.length > _maxStandardZipUint32) {
        throw ZipException(
          'ZIP entry exceeds non-ZIP64 32-bit size limit: "${entry.name}"',
        );
      }

      final localOffset = out.length;
      if (localOffset > _maxStandardZipUint32) {
        throw const ZipException(
          'ZIP archive exceeds non-ZIP64 32-bit offset limit',
        );
      }

      final checksum = crc32(payload);
      final (dosTime, dosDate) = _encodeDosDateTime(entry.lastModified);

      // Local File Header (30 bytes + filename + compressed payload)
      _writeU32Le(out, _sigLocalFileHeader);
      _writeU16Le(out, 20); // version needed to extract: 2.0
      _writeU16Le(out, _flagUtf8); // UTF-8 filename flag (bit 11)
      _writeU16Le(out, method.code);
      _writeU16Le(out, dosTime);
      _writeU16Le(out, dosDate);
      _writeU32Le(out, checksum);
      _writeU32Le(out, compressed.length);
      _writeU32Le(out, payload.length);
      _writeU16Le(out, nameBytes.length);
      _writeU16Le(out, 0); // extra field length
      out
        ..add(nameBytes)
        ..add(compressed);

      records.add(
        _WrittenEntryRecord(
          nameBytes: nameBytes,
          methodCode: method.code,
          dosTime: dosTime,
          dosDate: dosDate,
          crc32: checksum,
          compressedSize: compressed.length,
          uncompressedSize: payload.length,
          localHeaderOffset: localOffset,
          isDirectory: entry.isDirectory,
        ),
      );
    }

    final cdOffset = out.length;
    if (cdOffset > _maxStandardZipUint32) {
      throw const ZipException(
        'ZIP Central Directory offset exceeds non-ZIP64 32-bit limit',
      );
    }

    for (final rec in records) {
      // External attributes: Unix permissions (high 16) + DOS attr (low 16).
      final externalAttrs = rec.isDirectory
          ? (0x41ed << 16) |
                0x10 // drwxr-xr-x + DOS directory
          : (0x81a4 << 16); // -rw-r--r--

      _writeU32Le(out, _sigCentralDirHeader);
      _writeU16Le(out, 0x0314); // version made by: Unix (3), spec 2.0 (20)
      _writeU16Le(out, 20); // version needed to extract: 2.0
      _writeU16Le(out, _flagUtf8);
      _writeU16Le(out, rec.methodCode);
      _writeU16Le(out, rec.dosTime);
      _writeU16Le(out, rec.dosDate);
      _writeU32Le(out, rec.crc32);
      _writeU32Le(out, rec.compressedSize);
      _writeU32Le(out, rec.uncompressedSize);
      _writeU16Le(out, rec.nameBytes.length);
      _writeU16Le(out, 0); // extra length
      _writeU16Le(out, 0); // comment length
      _writeU16Le(out, 0); // disk number start
      _writeU16Le(out, 0); // internal attributes
      _writeU32Le(out, externalAttrs);
      _writeU32Le(out, rec.localHeaderOffset);
      out.add(rec.nameBytes);
    }

    final cdSize = out.length - cdOffset;
    if (cdSize > _maxStandardZipUint32) {
      throw const ZipException(
        'ZIP Central Directory exceeds non-ZIP64 32-bit limit',
      );
    }

    // End of Central Directory Record (22 bytes)
    _writeU32Le(out, _sigEocd);
    _writeU16Le(out, 0); // disk number
    _writeU16Le(out, 0); // CD start disk
    _writeU16Le(out, records.length);
    _writeU16Le(out, records.length);
    _writeU32Le(out, cdSize);
    _writeU32Le(out, cdOffset);
    _writeU16Le(out, 0); // comment length

    return out.takeBytes();
  }

  /// Writes [entries] as a ZIP archive to [file].
  static void writeFile(File file, Iterable<ZipEntry> entries) {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw ZipException(
        'Output ZIP path must not be a symbolic link: "${file.path}"',
      );
    }
    final bytes = writeBytes(entries);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes, flush: true);
  }

  /// Streams multiple files into a deflated standard ZIP archive [outFile] in
  /// constant chunked memory without buffering whole files in RAM.
  static void writeStreamedFiles(
    File outFile,
    Iterable<({String name, File file, DateTime? lastModified})> entries,
  ) {
    final entryList = entries.toList();
    if (entryList.length > _maxStandardZipEntries) {
      throw const ZipException(
        'Standard ZIP supports at most $_maxStandardZipEntries entries '
        'without ZIP64',
      );
    }
    if (FileSystemEntity.typeSync(outFile.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw ZipException(
        'Output ZIP path must not be a symbolic link: "${outFile.path}"',
      );
    }
    final canonicalOut = resolveRealWithAncestors(outFile.path);
    final seenNames = <String>{};
    for (final entry in entryList) {
      validateZipEntryName(entry.name);
      if (entry.name.endsWith('/')) {
        throw ZipException(
          'Streamed file entry name must not be a directory: "${entry.name}"',
        );
      }
      if (!seenNames.add(entry.name.toLowerCase())) {
        throw ZipException('Duplicate ZIP entry name: "${entry.name}"');
      }
      if (FileSystemEntity.typeSync(entry.file.path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw ZipException(
          'Refusing symbolic link "${entry.file.path}" when writing ZIP',
        );
      }
      if (p.equals(resolveRealWithAncestors(entry.file.path), canonicalOut)) {
        throw ZipException(
          'Output ZIP file must not overwrite source file: "${outFile.path}"',
        );
      }
    }

    outFile.parent.createSync(recursive: true);
    RandomAccessFile? outRaf;
    var succeeded = false;
    try {
      outRaf = outFile.openSync(mode: FileMode.write);
      final records = <_WrittenEntryRecord>[];
      final chunk = Uint8List(_streamChunkBytes);
      var offset = 0;

      for (final entry in entryList) {
        final nameBytes = Uint8List.fromList(utf8.encode(entry.name));
        if (nameBytes.length > 0xffff) {
          throw ZipException(
            'ZIP entry name exceeds 65535 bytes: "${entry.name}"',
          );
        }
        if (offset > _maxStandardZipUint32) {
          throw const ZipException(
            'ZIP Local File Header offset exceeds non-ZIP64 32-bit limit',
          );
        }
        final localOffset = offset;
        final stat = entry.file.statSync();
        final (dosTime, dosDate) = _encodeDosDateTime(
          (entry.lastModified ?? stat.modified).toUtc(),
        );

        final lfhPlaceholder = BytesBuilder(copy: false);
        _writeU32Le(lfhPlaceholder, _sigLocalFileHeader);
        _writeU16Le(lfhPlaceholder, 20);
        _writeU16Le(lfhPlaceholder, _flagUtf8);
        _writeU16Le(lfhPlaceholder, ZipCompressionMethod.deflate.code);
        _writeU16Le(lfhPlaceholder, dosTime);
        _writeU16Le(lfhPlaceholder, dosDate);
        _writeU32Le(lfhPlaceholder, 0);
        _writeU32Le(lfhPlaceholder, 0);
        _writeU32Le(lfhPlaceholder, 0);
        _writeU16Le(lfhPlaceholder, nameBytes.length);
        _writeU16Le(lfhPlaceholder, 0);
        lfhPlaceholder.add(nameBytes);
        final headerBytes = lfhPlaceholder.takeBytes();
        outRaf.writeFromSync(headerBytes);
        offset += headerBytes.length;

        var crcAccum = 0xffffffff;
        var uncompressedSize = 0;
        var compressedSize = 0;
        final outSink = _CountingFileSink(outRaf, (n) => compressedSize += n);
        final inSink = ZLibEncoder(raw: true).startChunkedConversion(outSink);
        final inRaf = entry.file.openSync();
        try {
          while (true) {
            final read = inRaf.readIntoSync(chunk);
            if (read == 0) {
              break;
            }
            crcAccum = _crc32Update(crcAccum, chunk, read);
            uncompressedSize += read;
            if (uncompressedSize > _maxStandardZipUint32) {
              throw ZipException(
                'ZIP entry "${entry.name}" exceeds non-ZIP64 32-bit limit',
              );
            }
            inSink.add(Uint8List.sublistView(chunk, 0, read));
          }
          inSink.close();
        } finally {
          inRaf.closeSync();
        }
        if (compressedSize > _maxStandardZipUint32) {
          throw ZipException(
            'Compressed ZIP entry "${entry.name}" exceeds non-ZIP64 32-bit '
            'limit',
          );
        }
        final checksum = (crcAccum ^ 0xffffffff) & 0xffffffff;
        final patch = BytesBuilder(copy: false);
        _writeU32Le(patch, checksum);
        _writeU32Le(patch, compressedSize);
        _writeU32Le(patch, uncompressedSize);
        outRaf
          ..setPositionSync(localOffset + 14)
          ..writeFromSync(patch.takeBytes());
        offset += compressedSize;
        outRaf.setPositionSync(offset);

        records.add(
          _WrittenEntryRecord(
            nameBytes: nameBytes,
            methodCode: ZipCompressionMethod.deflate.code,
            dosTime: dosTime,
            dosDate: dosDate,
            crc32: checksum,
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            localHeaderOffset: localOffset,
            isDirectory: false,
          ),
        );
      }

      final cdOffset = offset;
      if (cdOffset > _maxStandardZipUint32) {
        throw const ZipException(
          'ZIP Central Directory offset exceeds non-ZIP64 32-bit limit',
        );
      }
      final cdAndEocd = BytesBuilder(copy: false);
      for (final rec in records) {
        _writeU32Le(cdAndEocd, _sigCentralDirHeader);
        _writeU16Le(cdAndEocd, 0x0314);
        _writeU16Le(cdAndEocd, 20);
        _writeU16Le(cdAndEocd, _flagUtf8);
        _writeU16Le(cdAndEocd, rec.methodCode);
        _writeU16Le(cdAndEocd, rec.dosTime);
        _writeU16Le(cdAndEocd, rec.dosDate);
        _writeU32Le(cdAndEocd, rec.crc32);
        _writeU32Le(cdAndEocd, rec.compressedSize);
        _writeU32Le(cdAndEocd, rec.uncompressedSize);
        _writeU16Le(cdAndEocd, rec.nameBytes.length);
        _writeU16Le(cdAndEocd, 0);
        _writeU16Le(cdAndEocd, 0);
        _writeU16Le(cdAndEocd, 0);
        _writeU16Le(cdAndEocd, 0);
        _writeU32Le(cdAndEocd, 0x81a4 << 16);
        _writeU32Le(cdAndEocd, rec.localHeaderOffset);
        cdAndEocd.add(rec.nameBytes);
      }
      final cdSize = cdAndEocd.length;
      if (cdSize > _maxStandardZipUint32) {
        throw const ZipException(
          'ZIP Central Directory exceeds non-ZIP64 32-bit limit',
        );
      }
      _writeU32Le(cdAndEocd, _sigEocd);
      _writeU16Le(cdAndEocd, 0);
      _writeU16Le(cdAndEocd, 0);
      _writeU16Le(cdAndEocd, records.length);
      _writeU16Le(cdAndEocd, records.length);
      _writeU32Le(cdAndEocd, cdSize);
      _writeU32Le(cdAndEocd, cdOffset);
      _writeU16Le(cdAndEocd, 0);
      outRaf
        ..writeFromSync(cdAndEocd.takeBytes())
        ..flushSync();
      succeeded = true;
    } finally {
      outRaf?.closeSync();
      if (!succeeded && outRaf != null) {
        try {
          if (outFile.existsSync()) {
            outFile.deleteSync();
          }
        } on FileSystemException {
          // Best-effort cleanup of incomplete ZIP output.
        }
      }
    }
  }

  /// Streams a single uncompressed (Stored) entry from [sourceFile] as
  /// [entryName] into [outFile] using constant chunked memory (no full-file
  /// buffering in RAM).
  ///
  /// Intended for wrapping large binary packages (such as `.msix` inside
  /// `.msixupload`) without duplicating multi-hundred-megabyte files in memory.
  static void writeSingleStoredFile(
    File sourceFile,
    String entryName,
    File outFile, {
    DateTime? lastModified,
  }) {
    validateZipEntryName(entryName);
    if (entryName.endsWith('/')) {
      throw ZipException(
        'Stored file entry name must not be a directory: "$entryName"',
      );
    }
    if (!sourceFile.existsSync() ||
        !FileSystemEntity.isFileSync(sourceFile.path)) {
      throw ZipException('Source file does not exist: "${sourceFile.path}"');
    }
    if (FileSystemEntity.typeSync(outFile.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw ZipException(
        'Output ZIP path must not be a symbolic link: "${outFile.path}"',
      );
    }
    final canonicalSource = resolveRealWithAncestors(sourceFile.path);
    final canonicalOut = resolveRealWithAncestors(outFile.path);
    if (p.equals(canonicalSource, canonicalOut)) {
      throw ZipException(
        'Output ZIP file must not overwrite source file: "${outFile.path}"',
      );
    }

    final nameBytes = Uint8List.fromList(utf8.encode(entryName));
    if (nameBytes.length > 0xffff) {
      throw ZipException('ZIP entry name exceeds 65535 bytes: "$entryName"');
    }

    final stat = sourceFile.statSync();
    final (dosTime, dosDate) = _encodeDosDateTime(
      (lastModified ?? stat.modified).toUtc(),
    );

    // Pass 1: compute CRC-32 and exact byte size in 64 KiB chunks.
    var crcAccum = 0xffffffff;
    var totalBytes = 0;
    final chunk = Uint8List(_streamChunkBytes);
    final inRaf1 = sourceFile.openSync();
    try {
      while (true) {
        final read = inRaf1.readIntoSync(chunk);
        if (read == 0) {
          break;
        }
        crcAccum = _crc32Update(crcAccum, chunk, read);
        totalBytes += read;
        if (totalBytes > _maxStandardZipUint32 ||
            30 + nameBytes.length + totalBytes > _maxStandardZipUint32) {
          throw ZipException(
            'Source file exceeds non-ZIP64 32-bit ZIP limit: '
            '"${sourceFile.path}"',
          );
        }
      }
    } finally {
      inRaf1.closeSync();
    }
    final checksum = (crcAccum ^ 0xffffffff) & 0xffffffff;

    // Pass 2: stream Local File Header, payload bytes, CD header, and EOCD.
    outFile.parent.createSync(recursive: true);
    final lfh = BytesBuilder(copy: false);
    _writeU32Le(lfh, _sigLocalFileHeader);
    _writeU16Le(lfh, 20);
    _writeU16Le(lfh, _flagUtf8);
    _writeU16Le(lfh, ZipCompressionMethod.store.code);
    _writeU16Le(lfh, dosTime);
    _writeU16Le(lfh, dosDate);
    _writeU32Le(lfh, checksum);
    _writeU32Le(lfh, totalBytes);
    _writeU32Le(lfh, totalBytes);
    _writeU16Le(lfh, nameBytes.length);
    _writeU16Le(lfh, 0);
    lfh.add(nameBytes);

    final cdOffset = lfh.length + totalBytes;
    final cdAndEocd = BytesBuilder(copy: false);
    const externalAttrs = 0x81a4 << 16; // -rw-r--r--
    _writeU32Le(cdAndEocd, _sigCentralDirHeader);
    _writeU16Le(cdAndEocd, 0x0314);
    _writeU16Le(cdAndEocd, 20);
    _writeU16Le(cdAndEocd, _flagUtf8);
    _writeU16Le(cdAndEocd, ZipCompressionMethod.store.code);
    _writeU16Le(cdAndEocd, dosTime);
    _writeU16Le(cdAndEocd, dosDate);
    _writeU32Le(cdAndEocd, checksum);
    _writeU32Le(cdAndEocd, totalBytes);
    _writeU32Le(cdAndEocd, totalBytes);
    _writeU16Le(cdAndEocd, nameBytes.length);
    _writeU16Le(cdAndEocd, 0);
    _writeU16Le(cdAndEocd, 0);
    _writeU16Le(cdAndEocd, 0);
    _writeU16Le(cdAndEocd, 0);
    _writeU32Le(cdAndEocd, externalAttrs);
    _writeU32Le(cdAndEocd, 0); // localHeaderOffset
    cdAndEocd.add(nameBytes);

    final cdSize = cdAndEocd.length;
    _writeU32Le(cdAndEocd, _sigEocd);
    _writeU16Le(cdAndEocd, 0);
    _writeU16Le(cdAndEocd, 0);
    _writeU16Le(cdAndEocd, 1);
    _writeU16Le(cdAndEocd, 1);
    _writeU32Le(cdAndEocd, cdSize);
    _writeU32Le(cdAndEocd, cdOffset);
    _writeU16Le(cdAndEocd, 0);

    final inRaf2 = sourceFile.openSync();
    RandomAccessFile? outRaf;
    var succeeded = false;
    try {
      outRaf = outFile.openSync(mode: FileMode.write)
        ..writeFromSync(lfh.takeBytes());
      var verifyCrc = 0xffffffff;
      var writtenBytes = 0;
      while (true) {
        final read = inRaf2.readIntoSync(chunk);
        if (read == 0) {
          break;
        }
        verifyCrc = _crc32Update(verifyCrc, chunk, read);
        writtenBytes += read;
        outRaf.writeFromSync(chunk, 0, read);
      }
      final finalCrc = (verifyCrc ^ 0xffffffff) & 0xffffffff;
      if (writtenBytes != totalBytes || finalCrc != checksum) {
        throw ZipException(
          'Source file "${sourceFile.path}" changed while streaming into ZIP',
        );
      }
      outRaf
        ..writeFromSync(cdAndEocd.takeBytes())
        ..flushSync();
      succeeded = true;
    } finally {
      inRaf2.closeSync();
      outRaf?.closeSync();
      if (!succeeded && outRaf != null) {
        try {
          if (outFile.existsSync()) {
            outFile.deleteSync();
          }
        } on FileSystemException {
          // Best-effort cleanup of incomplete ZIP output.
        }
      }
    }
  }

  /// Recursively archives [dir] into [outFile] with POSIX relative paths.
  ///
  /// Refuses symbolic links and refuses writing [outFile] inside [dir].
  static void zipDirectory(
    Directory dir,
    File outFile, {
    ZipCompressionMethod compressionMethod = ZipCompressionMethod.deflate,
    bool includeEmptyDirectories = true,
  }) {
    if (!dir.existsSync()) {
      throw ZipException('Source directory does not exist: "${dir.path}"');
    }
    if (FileSystemEntity.typeSync(outFile.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw ZipException(
        'Output ZIP path must not be a symbolic link: "${outFile.path}"',
      );
    }
    final canonicalRoot = dir.resolveSymbolicLinksSync();
    final canonicalOut = resolveRealWithAncestors(outFile.path);
    if (p.equals(canonicalOut, canonicalRoot) ||
        p.isWithin(canonicalRoot, canonicalOut)) {
      throw ZipException(
        'Output ZIP file must not be located inside source directory: '
        '"${outFile.path}"',
      );
    }

    final entries = <ZipEntry>[];

    void walk(Directory current, String posixPrefix) {
      final children = current.listSync(followLinks: false)
        ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
      if (children.isEmpty &&
          includeEmptyDirectories &&
          posixPrefix.isNotEmpty) {
        final stat = current.statSync();
        entries.add(
          ZipEntry(
            name: '$posixPrefix/',
            bytes: Uint8List(0),
            compressionMethod: ZipCompressionMethod.store,
            lastModified: stat.modified.toUtc(),
          ),
        );
        return;
      }
      for (final child in children) {
        final type = FileSystemEntity.typeSync(child.path, followLinks: false);
        if (type == FileSystemEntityType.link) {
          throw ZipException(
            'Symbolic links are not permitted when zipping: "${child.path}"',
          );
        }
        final base = p.basename(child.path);
        final rel = posixPrefix.isEmpty ? base : '$posixPrefix/$base';
        if (type == FileSystemEntityType.file) {
          final file = File(child.path);
          final stat = file.statSync();
          entries.add(
            ZipEntry(
              name: rel,
              bytes: file.readAsBytesSync(),
              compressionMethod: compressionMethod,
              lastModified: stat.modified.toUtc(),
            ),
          );
        } else if (type == FileSystemEntityType.directory) {
          walk(Directory(child.path), rel);
        }
      }
    }

    walk(Directory(canonicalRoot), '');
    writeFile(outFile, entries);
  }
}

/// Encodes [entries] into a standard ZIP archive byte buffer.
Uint8List writeZipBytes(Iterable<ZipEntry> entries) =>
    ZipWriter.writeBytes(entries);

/// Writes [entries] as a ZIP archive to [file].
void writeZipFile(File file, Iterable<ZipEntry> entries) =>
    ZipWriter.writeFile(file, entries);

/// Recursively archives [dir] into [outFile] with POSIX relative paths.
void zipDirectory(
  Directory dir,
  File outFile, {
  ZipCompressionMethod compressionMethod = ZipCompressionMethod.deflate,
  bool includeEmptyDirectories = true,
}) => ZipWriter.zipDirectory(
  dir,
  outFile,
  compressionMethod: compressionMethod,
  includeEmptyDirectories: includeEmptyDirectories,
);
