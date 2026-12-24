/// Strict pure-Dart ZIP reader.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'layout.dart';
import 'model.dart';

/// Default per-entry uncompressed size cap enforced by [ZipReader] (256 MiB).
const int defaultMaxEntryUncompressedBytes = 256 * 1024 * 1024;

/// Default cumulative uncompressed size cap enforced by [ZipReader] (1 GiB).
const int defaultMaxTotalUncompressedBytes = 1024 * 1024 * 1024;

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

const _sigZip64Eocd = 0x06064b50;
const _sigZip64Locator = 0x07064b50;
const _flagEncrypted = 0x0001;
const _flagDataDescriptor = 0x0008;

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

String _decodeEntryName(Uint8List rawBytes, int flags) {
  if ((flags & flagUtf8) != 0) {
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
        if (_readU32Le(cdBuffer, pos) != sigCentralDirHeader) {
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
              lastModified: decodeDosDateTime(dosTime, dosDate),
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
      if (_readU32Le(bytes, offset) == sigEocd) {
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
    if (_readU32Le(lfhBytes, 0) != sigLocalFileHeader) {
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
