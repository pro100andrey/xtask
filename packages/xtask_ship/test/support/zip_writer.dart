/// Builds the archives the tests hand to the code under test. It shares no
/// record layout with the shipped writers, so a mistake there is not repeated
/// here, and it refuses nothing a test may want an archive to hold.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask_ship/src/zip/layout.dart';
import 'package:xtask_ship/src/zip/model.dart';

/// One entry of a [rawZip] archive, every header field as the caller states it.
typedef RawZipEntry = ({
  List<int> name,
  List<int> data,
  int method,
  int flags,
  int dosTime,
  int dosDate,
  int crc32,
  int uncompressedSize,
  int externalAttributes,
});

/// The archive of [entries] in the order given.
Uint8List rawZip(List<RawZipEntry> entries) {
  final out = BytesBuilder(copy: false);
  void u16(int v) => out.add([v & 0xff, (v >>> 8) & 0xff]);
  void u32(int v) {
    u16(v & 0xffff);
    u16((v >>> 16) & 0xffff);
  }

  // What the local and the central header both say about an entry.
  void shared(RawZipEntry e) {
    u16(20); // version needed to extract
    u16(e.flags);
    u16(e.method);
    u16(e.dosTime);
    u16(e.dosDate);
    u32(e.crc32);
    u32(e.data.length);
    u32(e.uncompressedSize);
    u16(e.name.length);
    u16(0); // extra field length
  }

  final offsets = <int>[];
  for (final e in entries) {
    offsets.add(out.length);
    u32(0x04034b50);
    shared(e);
    out
      ..add(e.name)
      ..add(e.data);
  }

  final cdOffset = out.length;
  for (final (i, e) in entries.indexed) {
    u32(0x02014b50);
    u16(0x0314); // made by Unix
    shared(e);
    u16(0); // comment length
    u16(0); // disk number start
    u16(0); // internal attributes
    u32(e.externalAttributes);
    u32(offsets[i]);
    out.add(e.name);
  }

  final cdSize = out.length - cdOffset;
  u32(0x06054b50);
  u16(0); // disk number
  u16(0); // central directory start disk
  u16(entries.length);
  u16(entries.length);
  u32(cdSize);
  u32(cdOffset);
  u16(0); // comment length
  return out.takeBytes();
}

/// The archive of [entries], each stored or deflated as it asks.
Uint8List writeZipBytes(Iterable<ZipEntry> entries) => rawZip([
  for (final entry in entries) _raw(entry),
]);

/// Writes [writeZipBytes] of [entries] to [file], making its directory.
void writeZipFile(File file, Iterable<ZipEntry> entries) {
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(writeZipBytes(entries), flush: true);
}

/// Archives the files under [dir] into [outFile] by their relative paths.
void zipDirectory(Directory dir, File outFile) {
  final files = dir.listSync(recursive: true).whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  writeZipFile(outFile, [
    for (final file in files)
      ZipEntry(
        name: p.split(p.relative(file.path, from: dir.path)).join('/'),
        bytes: file.readAsBytesSync(),
      ),
  ]);
}

RawZipEntry _raw(ZipEntry entry) {
  final t = entry.lastModified; // UTC, and no earlier than the DOS epoch
  return (
    name: utf8.encode(entry.name),
    data: entry.compressionMethod == ZipCompressionMethod.deflate
        ? ZLibCodec(raw: true).encode(entry.bytes)
        : entry.bytes,
    method: entry.compressionMethod.code,
    flags: 0x0800, // the name is UTF-8
    dosTime: t.hour << 11 | t.minute << 5 | t.second ~/ 2,
    dosDate: (t.year - 1980) << 9 | t.month << 5 | t.day,
    crc32: crc32(entry.bytes),
    uncompressedSize: entry.bytes.length,
    externalAttributes: entry.isDirectory ? 0x41ed << 16 | 0x10 : 0x81a4 << 16,
  );
}
