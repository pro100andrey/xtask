/// Pure-Dart ZIP archive reader and writer with IEEE 802.3 CRC-32 validation.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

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

/// Computes the unsigned 32-bit IEEE 802.3 CRC-32 checksum of [bytes].
int crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc = _crc32Table[(crc ^ (byte & 0xff)) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}

// ---------------------------------------------------------------------------
// Path Safety & DOS Timestamps
// ---------------------------------------------------------------------------

final _windowsDrivePrefix = RegExp('^[A-Za-z]:');

/// Validates that [name] is a safe relative POSIX ZIP entry path.
///
/// Rejects empty names, NUL bytes, backslashes, POSIX/Windows absolute paths,
/// Windows drive prefixes, and any `..` traversal segment.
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
  for (final segment in name.split('/')) {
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
  }
  return outSink.takeBytes();
}

String _canonicalOrNearestAncestor(String path) {
  var probe = p.normalize(path);
  final tail = <String>[];
  while (true) {
    try {
      final resolved = FileSystemEntity.isDirectorySync(probe)
          ? Directory(probe).resolveSymbolicLinksSync()
          : File(probe).resolveSymbolicLinksSync();
      return tail.isEmpty
          ? resolved
          : p.normalize(p.joinAll([resolved, ...tail.reversed]));
    } on FileSystemException {
      final parent = p.dirname(probe);
      if (parent == probe) {
        return p.canonicalize(path);
      }
      tail.add(p.basename(probe));
      probe = parent;
    }
  }
}

// ---------------------------------------------------------------------------
// ZipReader
// ---------------------------------------------------------------------------

/// Strict, bounds-checked pure-Dart ZIP reader.
///
/// Validates End of Central Directory, Central Directory headers, Local File
/// Headers, entry path safety (rejecting zip-slip traversal), and CRC-32.
final class ZipReader {
  ZipReader._(this._bytes, this._cdOffset, List<_IndexedEntry> entries)
    : _entries = List.unmodifiable(entries),
      _byName = Map.unmodifiable(<String, _IndexedEntry>{
        for (final entry in entries) entry.header.name: entry,
      });

  /// Parses a ZIP archive from raw [bytes].
  factory ZipReader.fromBytes(Uint8List bytes) {
    final buffer = Uint8List.fromList(bytes);
    if (buffer.length < 22) {
      throw const ZipException('ZIP archive is too small to contain EOCD');
    }

    final eocdOffset = _findEocdOffset(buffer);
    var diskNumber = _readU16Le(buffer, eocdOffset + 4);
    var cdDisk = _readU16Le(buffer, eocdOffset + 6);
    var entriesOnDisk = _readU16Le(buffer, eocdOffset + 8);
    var totalEntries = _readU16Le(buffer, eocdOffset + 10);
    var cdSize = _readU32Le(buffer, eocdOffset + 12);
    var cdOffset = _readU32Le(buffer, eocdOffset + 16);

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
      if (eocdOffset < 20 ||
          _readU32Le(buffer, eocdOffset - 20) != _sigZip64Locator) {
        throw const ZipException(
          'Missing ZIP64 End of Central Directory locator',
        );
      }
      final locatorOffset = eocdOffset - 20;
      final zip64Disk = _readU32Le(buffer, locatorOffset + 4);
      final zip64EocdOffset = _readU64LeChecked(buffer, locatorOffset + 8);
      final totalDisks = _readU32Le(buffer, locatorOffset + 16);
      if (zip64Disk != 0 || totalDisks > 1) {
        throw const ZipException('Multi-disk ZIP64 archives are not supported');
      }
      if (zip64EocdOffset < 0 || zip64EocdOffset + 56 > locatorOffset) {
        throw const ZipException('ZIP64 EOCD offset out of bounds');
      }
      if (_readU32Le(buffer, zip64EocdOffset) != _sigZip64Eocd) {
        throw const ZipException('Invalid ZIP64 EOCD signature');
      }
      final zip64RecordSize = _readU64LeChecked(buffer, zip64EocdOffset + 4);
      if (zip64RecordSize < 44 ||
          zip64EocdOffset + 12 + zip64RecordSize > locatorOffset) {
        throw const ZipException('ZIP64 EOCD record size out of bounds');
      }
      diskNumber = _readU32Le(buffer, zip64EocdOffset + 16);
      cdDisk = _readU32Le(buffer, zip64EocdOffset + 20);
      entriesOnDisk = _readU64LeChecked(buffer, zip64EocdOffset + 24);
      totalEntries = _readU64LeChecked(buffer, zip64EocdOffset + 32);
      cdSize = _readU64LeChecked(buffer, zip64EocdOffset + 40);
      cdOffset = _readU64LeChecked(buffer, zip64EocdOffset + 48);
      cdLimit = zip64EocdOffset;
    }

    if (diskNumber != 0 || cdDisk != 0) {
      throw const ZipException('Multi-disk ZIP archives are not supported');
    }

    if (entriesOnDisk != totalEntries) {
      throw const ZipException('Multi-disk or inconsistent ZIP entry count');
    }
    if (cdOffset < 0 || cdSize < 0 || cdOffset + cdSize > cdLimit) {
      throw const ZipException('Central Directory bounds exceed archive size');
    }

    final cdEnd = cdOffset + cdSize;
    final indexed = <_IndexedEntry>[];
    final seenNames = <String>{};
    var pos = cdOffset;

    for (var i = 0; i < totalEntries; i++) {
      if (pos + 46 > cdEnd) {
        throw const ZipException('Truncated Central Directory entry header');
      }
      if (_readU32Le(buffer, pos) != _sigCentralDirHeader) {
        throw const ZipException('Invalid Central Directory entry signature');
      }
      final flags = _readU16Le(buffer, pos + 8);
      if ((flags & _flagEncrypted) != 0) {
        throw const ZipException('Encrypted ZIP entries are not supported');
      }
      final methodCode = _readU16Le(buffer, pos + 10);
      final method = ZipCompressionMethod.fromCode(methodCode);
      final dosTime = _readU16Le(buffer, pos + 12);
      final dosDate = _readU16Le(buffer, pos + 14);
      final expectedCrc = _readU32Le(buffer, pos + 16);
      var compressedSize = _readU32Le(buffer, pos + 20);
      var uncompressedSize = _readU32Le(buffer, pos + 24);
      final nameLen = _readU16Le(buffer, pos + 28);
      final extraLen = _readU16Le(buffer, pos + 30);
      final commentLen = _readU16Le(buffer, pos + 32);
      var entryDisk = _readU16Le(buffer, pos + 34);
      var localHeaderOffset = _readU32Le(buffer, pos + 42);

      if (entryDisk != 0 && entryDisk != 0xffff) {
        throw const ZipException('Multi-disk ZIP entries are not supported');
      }

      final nextPos = pos + 46 + nameLen + extraLen + commentLen;
      if (nextPos > cdEnd) {
        throw const ZipException(
          'Central Directory variable fields exceed directory bounds',
        );
      }

      final rawNameBytes = Uint8List.sublistView(
        buffer,
        pos + 46,
        pos + 46 + nameLen,
      );
      final name = _decodeEntryName(rawNameBytes, flags);
      validateZipEntryName(name);
      if (!seenNames.add(name)) {
        throw ZipException('Duplicate ZIP entry name: "$name"');
      }

      if (compressedSize == 0xffffffff ||
          uncompressedSize == 0xffffffff ||
          localHeaderOffset == 0xffffffff ||
          entryDisk == 0xffff) {
        final extraStart = pos + 46 + nameLen;
        final extraEnd = extraStart + extraLen;
        final zip64 = _parseZip64Extra(
          buffer,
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

      if (localHeaderOffset < 0 || localHeaderOffset + 30 > cdOffset) {
        throw ZipException(
          'Local File Header offset out of bounds for "$name"',
        );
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
          ),
          localHeaderOffset: localHeaderOffset,
          rawNameBytes: Uint8List.fromList(rawNameBytes),
        ),
      );
      pos = nextPos;
    }

    if (pos != cdEnd) {
      throw const ZipException(
        'Trailing bytes inside Central Directory after declared entries',
      );
    }

    return ZipReader._(buffer, cdOffset, indexed);
  }

  /// Reads and indexes a ZIP archive from [file].
  factory ZipReader.fromFile(File file) =>
      ZipReader.fromBytes(file.readAsBytesSync());

  final Uint8List _bytes;
  final int _cdOffset;
  final List<_IndexedEntry> _entries;
  final Map<String, _IndexedEntry> _byName;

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
    return _decodeEntry(indexed);
  }

  /// Reads and verifies all entries whose names match [predicate].
  List<ZipEntry> findEntries(bool Function(String name) predicate) =>
      <ZipEntry>[
        for (final entry in _entries)
          if (predicate(entry.header.name)) _decodeEntry(entry),
      ];

  /// Reads and verifies every entry in the archive in archive order.
  List<ZipEntry> readAllEntries() => <ZipEntry>[
    for (final entry in _entries) _decodeEntry(entry),
  ];

  ZipEntry _decodeEntry(_IndexedEntry indexed) {
    final h = indexed.header;
    final lfh = indexed.localHeaderOffset;
    if (lfh < 0 || lfh + 30 > _cdOffset) {
      throw ZipException('Local File Header out of bounds for "${h.name}"');
    }
    if (_readU32Le(_bytes, lfh) != _sigLocalFileHeader) {
      throw ZipException('Invalid Local File Header signature for "${h.name}"');
    }
    final localFlags = _readU16Le(_bytes, lfh + 6);
    if ((localFlags & _flagEncrypted) != 0) {
      throw ZipException('Encrypted ZIP entry not supported: "${h.name}"');
    }
    final localMethodCode = _readU16Le(_bytes, lfh + 8);
    if (localMethodCode != h.compressionMethod.code) {
      throw ZipException(
        'Local/Central compression method mismatch for "${h.name}"',
      );
    }
    final localCrc = _readU32Le(_bytes, lfh + 14);
    final localCompressed = _readU32Le(_bytes, lfh + 18);
    final localUncompressed = _readU32Le(_bytes, lfh + 22);
    final localNameLen = _readU16Le(_bytes, lfh + 26);
    final localExtraLen = _readU16Le(_bytes, lfh + 28);

    final nameStart = lfh + 30;
    final dataStart = nameStart + localNameLen + localExtraLen;
    if (dataStart > _cdOffset) {
      throw ZipException(
        'Local File Header variable fields overlap Central Directory for '
        '"${h.name}"',
      );
    }
    final localNameBytes = Uint8List.sublistView(
      _bytes,
      nameStart,
      nameStart + localNameLen,
    );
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

    final dataEnd = dataStart + h.compressedSize;
    if (dataEnd > _cdOffset) {
      throw ZipException(
        'Compressed entry data overlaps Central Directory for "${h.name}"',
      );
    }
    final compressed = Uint8List.sublistView(_bytes, dataStart, dataEnd);

    Uint8List uncompressed;
    switch (h.compressionMethod) {
      case ZipCompressionMethod.store:
        if (h.compressedSize != h.uncompressedSize) {
          throw ZipException(
            'Stored ZIP entry size mismatch for "${h.name}"',
          );
        }
        uncompressed = Uint8List.fromList(compressed);
      case ZipCompressionMethod.deflate:
        uncompressed = _inflateBounded(compressed, h.uncompressedSize, h.name);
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

    return ZipEntry(
      name: h.name,
      bytes: uncompressed,
      compressionMethod: h.compressionMethod,
      lastModified: h.lastModified,
    );
  }
}

/// Parses a ZIP archive from raw [bytes].
ZipReader readZipBytes(Uint8List bytes) => ZipReader.fromBytes(bytes);

/// Parses a ZIP archive from [file].
ZipReader readZipFile(File file) => ZipReader.fromFile(file);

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

/// Pure-Dart standard ZIP writer (Store and raw Deflate, UTF-8 names, CRC-32).
final class ZipWriter {
  const ZipWriter._();

  /// Encodes [entries] into a standard ZIP archive byte buffer.
  static Uint8List writeBytes(Iterable<ZipEntry> entries) {
    final entryList = entries.toList();
    if (entryList.length > 0xffff) {
      throw const ZipException('Standard ZIP supports at most 65535 entries');
    }

    final out = BytesBuilder(copy: false);
    final records = <_WrittenEntryRecord>[];
    final seenNames = <String>{};
    final deflateCodec = ZLibCodec(raw: true);

    for (final entry in entryList) {
      validateZipEntryName(entry.name);
      if (!seenNames.add(entry.name)) {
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

      if (payload.length > 0xffffffff || compressed.length > 0xffffffff) {
        throw ZipException('ZIP entry exceeds 4 GiB limit: "${entry.name}"');
      }

      final localOffset = out.length;
      if (localOffset > 0xffffffff) {
        throw const ZipException('ZIP archive exceeds 4 GiB standard limit');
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
    if (cdOffset > 0xffffffff) {
      throw const ZipException('ZIP Central Directory offset exceeds 4 GiB');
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
    if (cdSize > 0xffffffff) {
      throw const ZipException('ZIP Central Directory exceeds 4 GiB');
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
    final bytes = writeBytes(entries);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes, flush: true);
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
    final canonicalOut = _canonicalOrNearestAncestor(outFile.path);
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
