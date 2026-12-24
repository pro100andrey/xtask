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

// ---------------------------------------------------------------------------
// ZipWriter
// ---------------------------------------------------------------------------

/// The central directory of [records] and the record that closes the archive,
/// for a directory that starts at [offset].
Uint8List _archiveTail(List<ZipRecord> records, int offset) {
  if (offset > _maxStandardZipUint32) {
    throw const ZipException(
      'ZIP Central Directory offset exceeds non-ZIP64 32-bit limit',
    );
  }
  final out = BytesBuilder(copy: false);
  for (final record in records) {
    out.add(centralDirectoryHeader(record));
  }
  final size = out.length;
  if (size > _maxStandardZipUint32) {
    throw const ZipException(
      'ZIP Central Directory exceeds non-ZIP64 32-bit limit',
    );
  }
  out.add(
    endOfCentralDirectory(
      entries: records.length,
      size: size,
      offset: offset,
    ),
  );
  return out.takeBytes();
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
    final records = <ZipRecord>[];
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

      final record = (
        nameBytes: nameBytes,
        methodCode: method.code,
        dosTime: dosTime,
        dosDate: dosDate,
        crc32: checksum,
        compressedSize: compressed.length,
        uncompressedSize: payload.length,
        localHeaderOffset: localOffset,
        isDirectory: entry.isDirectory,
      );
      out
        ..add(localFileHeader(record))
        ..add(compressed);
      records.add(record);
    }

    out.add(_archiveTail(records, out.length));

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
      final records = <ZipRecord>[];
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

        // The CRC and the sizes are known only after the data, so the header
        // is written with zeros here and again over itself once they are.
        ZipRecord record({
          int crc32 = 0,
          int compressedSize = 0,
          int uncompressedSize = 0,
        }) => (
          nameBytes: nameBytes,
          methodCode: ZipCompressionMethod.deflate.code,
          dosTime: dosTime,
          dosDate: dosDate,
          crc32: crc32,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
          localHeaderOffset: localOffset,
          isDirectory: false,
        );
        final headerBytes = localFileHeader(record());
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
        final written = record(
          crc32: checksum,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
        );
        outRaf
          ..setPositionSync(localOffset)
          ..writeFromSync(localFileHeader(written));
        offset += compressedSize;
        outRaf.setPositionSync(offset);

        records.add(written);
      }

      outRaf
        ..writeFromSync(_archiveTail(records, offset))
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
    final record = (
      nameBytes: nameBytes,
      methodCode: ZipCompressionMethod.store.code,
      dosTime: dosTime,
      dosDate: dosDate,
      crc32: checksum,
      compressedSize: totalBytes,
      uncompressedSize: totalBytes,
      localHeaderOffset: 0,
      isDirectory: false,
    );
    final header = localFileHeader(record);
    final tail = _archiveTail([record], header.length + totalBytes);

    final inRaf2 = sourceFile.openSync();
    RandomAccessFile? outRaf;
    var succeeded = false;
    try {
      outRaf = outFile.openSync(mode: FileMode.write)..writeFromSync(header);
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
        ..writeFromSync(tail)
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
