/// Pure-Dart ZIP writer.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../_internal.dart';
import 'layout.dart';
import 'model.dart';

const _maxStandardZipEntries = 0xfffe; // 65,534 (< 0xffff ZIP64 sentinel)
const _maxStandardZipUint32 = 0xfffffffe; // < 0xffffffff ZIP64 sentinel
const int _streamChunkBytes = 64 * 1024;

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
      final (dosTime, dosDate) = encodeDosDateTime(entry.lastModified);

      // Local File Header (30 bytes + filename + compressed payload)
      _writeU32Le(out, sigLocalFileHeader);
      _writeU16Le(out, 20); // version needed to extract: 2.0
      _writeU16Le(out, flagUtf8); // UTF-8 filename flag (bit 11)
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

      _writeU32Le(out, sigCentralDirHeader);
      _writeU16Le(out, 0x0314); // version made by: Unix (3), spec 2.0 (20)
      _writeU16Le(out, 20); // version needed to extract: 2.0
      _writeU16Le(out, flagUtf8);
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
    _writeU32Le(out, sigEocd);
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
        final (dosTime, dosDate) = encodeDosDateTime(
          (entry.lastModified ?? stat.modified).toUtc(),
        );

        final lfhPlaceholder = BytesBuilder(copy: false);
        _writeU32Le(lfhPlaceholder, sigLocalFileHeader);
        _writeU16Le(lfhPlaceholder, 20);
        _writeU16Le(lfhPlaceholder, flagUtf8);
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
            crcAccum = crc32Update(crcAccum, chunk, read);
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
        _writeU32Le(cdAndEocd, sigCentralDirHeader);
        _writeU16Le(cdAndEocd, 0x0314);
        _writeU16Le(cdAndEocd, 20);
        _writeU16Le(cdAndEocd, flagUtf8);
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
      _writeU32Le(cdAndEocd, sigEocd);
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
    final (dosTime, dosDate) = encodeDosDateTime(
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
        crcAccum = crc32Update(crcAccum, chunk, read);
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
    _writeU32Le(lfh, sigLocalFileHeader);
    _writeU16Le(lfh, 20);
    _writeU16Le(lfh, flagUtf8);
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
    _writeU32Le(cdAndEocd, sigCentralDirHeader);
    _writeU16Le(cdAndEocd, 0x0314);
    _writeU16Le(cdAndEocd, 20);
    _writeU16Le(cdAndEocd, flagUtf8);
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
    _writeU32Le(cdAndEocd, sigEocd);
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
        verifyCrc = crc32Update(verifyCrc, chunk, read);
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
