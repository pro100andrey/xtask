import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask_ship/src/zip.dart';

bool _hasCommand(String executable, List<String> args) {
  try {
    final result = Process.runSync(executable, args);
    return result.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

List<int> _hex(String text) {
  final digits = text.replaceAll(' ', '');
  return [
    for (var i = 0; i < digits.length; i += 2)
      int.parse(digits.substring(i, i + 2), radix: 16),
  ];
}

Matcher _zipError(String reason) => throwsA(
  isA<ZipException>().having((e) => e.message, 'message', contains(reason)),
);

/// [bytes] with every occurrence of the entry name [from] replaced by [to] of
/// the same length, for archives [ZipWriter] refuses to produce. Entry CRCs do
/// not cover names, so the result stays well formed.
Uint8List _renameEntry(List<int> bytes, String from, String to) {
  final patched = latin1.decode(bytes).replaceAll(from, to);
  return Uint8List.fromList(latin1.encode(patched));
}

/// Builds a minimal raw single-entry Store ZIP bypassing path validation so
/// reader security checks can be tested against hostile archives.
Uint8List _craftRawStoreZip(
  String rawName,
  List<int> payload, {
  int? crcOverride,
  int? flagsOverride,
  int? methodOverride,
}) {
  final nameBytes = utf8.encode(rawName);
  final checksum = crcOverride ?? crc32(payload);
  final flags = flagsOverride ?? 0x0800;
  final method = methodOverride ?? 0;

  void u16(BytesBuilder b, int v) => b.add(<int>[v & 0xff, (v >>> 8) & 0xff]);
  void u32(BytesBuilder b, int v) => b.add(<int>[
    v & 0xff,
    (v >>> 8) & 0xff,
    (v >>> 16) & 0xff,
    (v >>> 24) & 0xff,
  ]);

  final out = BytesBuilder(copy: false);
  // LFH
  u32(out, 0x04034b50);
  u16(out, 20);
  u16(out, flags);
  u16(out, method);
  u16(out, 0);
  u16(out, 0x0021);
  u32(out, checksum);
  u32(out, payload.length);
  u32(out, payload.length);
  u16(out, nameBytes.length);
  u16(out, 0);
  out
    ..add(nameBytes)
    ..add(payload);

  final cdOffset = out.length;
  // CDH
  u32(out, 0x02014b50);
  u16(out, 0x0314);
  u16(out, 20);
  u16(out, flags);
  u16(out, method);
  u16(out, 0);
  u16(out, 0x0021);
  u32(out, checksum);
  u32(out, payload.length);
  u32(out, payload.length);
  u16(out, nameBytes.length);
  u16(out, 0);
  u16(out, 0);
  u16(out, 0);
  u16(out, 0);
  u32(out, 0);
  u32(out, 0);
  out.add(nameBytes);

  final cdSize = out.length - cdOffset;
  // EOCD
  u32(out, 0x06054b50);
  u16(out, 0);
  u16(out, 0);
  u16(out, 1);
  u16(out, 1);
  u32(out, cdSize);
  u32(out, cdOffset);
  u16(out, 0);

  return out.takeBytes();
}

void main() {
  final hasUnzip = _hasCommand('unzip', const ['-v']);
  final hasPython3 = _hasCommand('python3', const ['--version']);

  group('IEEE 802.3 CRC-32', () {
    test('matches standard check value 0xcbf43926', () {
      expect(crc32(const <int>[]), 0x00000000);
      expect(crc32(utf8.encode('123456789')), 0xcbf43926);
    });
  });

  group('ZipWriter & ZipReader round-trip', () {
    test('round-trips Store, Deflate, UTF-8 names, empty files, and '
        'findEntries', () {
      final timestamp = DateTime.utc(2026, 6, 15, 14, 30, 22);
      final repeating = Uint8List.fromList(
        utf8.encode('xtask_ship-deflate-test-' * 200),
      );
      final binary = Uint8List.fromList(
        List<int>.generate(512, (i) => (i * 73 + 19) & 0xff),
      );

      final entries = <ZipEntry>[
        ZipEntry(
          name: 'Payload/MyApp.app/Info.plist',
          bytes: Uint8List.fromList(utf8.encode('<plist><dict/></plist>')),
          lastModified: timestamp,
        ),
        ZipEntry(
          name: 'stored/binary.dat',
          bytes: binary,
          compressionMethod: ZipCompressionMethod.store,
          lastModified: timestamp,
        ),
        ZipEntry(
          name: 'empty.txt',
          bytes: Uint8List(0),
        ),
        ZipEntry(
          name: 'empty_stored.txt',
          bytes: Uint8List(0),
          compressionMethod: ZipCompressionMethod.store,
        ),
        ZipEntry(
          name: 'utf8/привет-日本語-🚀.txt',
          bytes: repeating,
          lastModified: timestamp,
        ),
        ZipEntry(
          name: 'nested/empty_dir/',
          bytes: Uint8List(0),
          compressionMethod: ZipCompressionMethod.store,
        ),
      ];

      final archiveBytes = writeZipBytes(entries);
      final reader = readZipBytes(archiveBytes);

      final headers = reader.listEntries();
      expect(headers.map((h) => h.name).toList(), [
        'Payload/MyApp.app/Info.plist',
        'stored/binary.dat',
        'empty.txt',
        'empty_stored.txt',
        'utf8/привет-日本語-🚀.txt',
        'nested/empty_dir/',
      ]);

      // Verify Deflate actually compressed repeating text.
      final utf8Header = headers.firstWhere(
        (h) => h.name == 'utf8/привет-日本語-🚀.txt',
      );
      expect(utf8Header.compressionMethod, ZipCompressionMethod.deflate);
      expect(utf8Header.compressedSize, lessThan(utf8Header.uncompressedSize));

      final plist = reader.readEntry('Payload/MyApp.app/Info.plist')!;
      expect(utf8.decode(plist.bytes), '<plist><dict/></plist>');
      expect(plist.lastModified, timestamp);

      expect(reader.readEntry('stored/binary.dat')!.bytes, binary);
      expect(reader.readEntry('empty.txt')!.bytes, isEmpty);
      expect(reader.readEntry('empty_stored.txt')!.bytes, isEmpty);
      expect(reader.readEntry('utf8/привет-日本語-🚀.txt')!.bytes, repeating);
      expect(reader.readEntry('nested/empty_dir/')!.isDirectory, isTrue);
      expect(reader.readEntry('missing.txt'), isNull);
      expect(reader.containsEntry('empty.txt'), isTrue);
      expect(reader.containsEntry('missing.txt'), isFalse);

      final plists = reader.findEntries(
        (name) => name.startsWith('Payload/') && name.endsWith('/Info.plist'),
      );
      expect(plists.length, 1);
      expect(plists.first.name, 'Payload/MyApp.app/Info.plist');
    });

    test('zipDirectory archives nested dirs, empty dirs, and rejects symlinks '
        'or output inside source', () {
      final tmp = Directory.systemTemp.createTempSync('xtask_ship_zipdir_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final src = Directory(p.join(tmp.path, 'symbols'))..createSync();
      File(p.join(src.path, 'arm64-v8a', 'libapp.so.sym'))
        ..createSync(recursive: true)
        ..writeAsStringSync('symbol-table-arm64' * 20);
      File(p.join(src.path, 'armeabi-v7a', 'libapp.so.sym'))
        ..createSync(recursive: true)
        ..writeAsStringSync('symbol-table-armv7' * 20);
      Directory(p.join(src.path, 'empty_sub')).createSync();

      final outZip = File(p.join(tmp.path, 'native-debug-symbols.zip'));
      zipDirectory(src, outZip);

      final reader = readZipFile(outZip);
      expect(reader.listEntries().map((e) => e.name).toList(), [
        'arm64-v8a/libapp.so.sym',
        'armeabi-v7a/libapp.so.sym',
        'empty_sub/',
      ]);
      expect(
        utf8.decode(reader.readEntry('arm64-v8a/libapp.so.sym')!.bytes),
        'symbol-table-arm64' * 20,
      );

      // Output inside source directory must be rejected.
      expect(
        () => zipDirectory(src, File(p.join(src.path, 'self.zip'))),
        throwsA(isA<ZipException>()),
      );

      // Symlinks must be rejected (both output symlink and inside source).
      if (!Platform.isWindows) {
        final outLink = Link(p.join(tmp.path, 'out_link.zip'))
          ..createSync(p.join(src.path, 'target.zip'));
        expect(
          () => zipDirectory(src, File(outLink.path)),
          throwsA(isA<ZipException>()),
        );
        outLink.deleteSync();

        Link(p.join(src.path, 'escape')).createSync(tmp.path);
        expect(
          () => zipDirectory(src, File(p.join(tmp.path, 'bad.zip'))),
          throwsA(isA<ZipException>()),
        );
      }
    });
  });

  group('ZIP security & corruption checks', () {
    test('rejects zip-slip path traversal on write and on read', () {
      const hostilePaths = <String>[
        '',
        '.',
        './',
        './evil.txt',
        'foo/./bar.txt',
        'foo/.',
        'foo//bar.txt',
        'foo//',
        '../evil.txt',
        'foo/../../evil.txt',
        'foo/bar/..',
        '/etc/passwd',
        r'dir\file.txt',
        'C:/Windows/System32/cmd.exe',
        'C:relative.txt',
        'bad\x00name.txt',
      ];
      for (final path in hostilePaths) {
        expect(
          () => ZipEntry(name: path, bytes: Uint8List(0)),
          throwsA(isA<ZipException>()),
          reason: 'ZipEntry should reject "$path"',
        );
        if (path.isNotEmpty) {
          final crafted = _craftRawStoreZip(path, utf8.encode('pwn'));
          expect(
            () => readZipBytes(crafted),
            throwsA(isA<ZipException>()),
            reason: 'ZipReader should reject crafted "$path"',
          );
        }
      }
    });

    test('rejects corrupted CRC-32 and tampered payloads', () {
      // Tampered Store payload
      final stored = writeZipBytes(<ZipEntry>[
        ZipEntry(
          name: 'data.txt',
          bytes: Uint8List.fromList(utf8.encode('integrity check')),
          compressionMethod: ZipCompressionMethod.store,
        ),
      ]);
      // Local header is 30 + 8 ('data.txt') = 38 bytes; payload starts at 38.
      final tamperedStore = Uint8List.fromList(stored)..[38] ^= 0x01;
      final storeReader = readZipBytes(tamperedStore);
      expect(
        () => storeReader.readEntry('data.txt'),
        throwsA(isA<ZipException>()),
      );

      // Wrong CRC-32 in header
      final badCrc = _craftRawStoreZip(
        'bad_crc.txt',
        utf8.encode('hello'),
        crcOverride: 0xdeadbeef,
      );
      expect(
        () => readZipBytes(badCrc).readEntry('bad_crc.txt'),
        throwsA(isA<ZipException>()),
      );

      // Tampered Deflate payload
      final deflated = writeZipBytes(<ZipEntry>[
        ZipEntry(
          name: 'comp.txt',
          bytes: Uint8List.fromList(utf8.encode('compress me please ' * 30)),
        ),
      ]);
      final tamperedDeflate = Uint8List.fromList(deflated)..[40] ^= 0xff;
      final defReader = readZipBytes(tamperedDeflate);
      expect(
        () => defReader.readEntry('comp.txt'),
        throwsA(isA<ZipException>()),
      );
    });

    test('rejects encrypted entries, unsupported methods, duplicates, and '
        'truncated archives', () {
      final encrypted = _craftRawStoreZip(
        'secret.txt',
        utf8.encode('abc'),
        flagsOverride: 0x0801,
      );
      expect(() => readZipBytes(encrypted), throwsA(isA<ZipException>()));

      final bzip2 = _craftRawStoreZip(
        'file.bz2',
        utf8.encode('abc'),
        methodOverride: 12,
      );
      expect(() => readZipBytes(bzip2), throwsA(isA<ZipException>()));

      expect(
        () => writeZipBytes(<ZipEntry>[
          ZipEntry(name: 'dup.txt', bytes: Uint8List(1)),
          ZipEntry(name: 'dup.txt', bytes: Uint8List(2)),
        ]),
        throwsA(isA<ZipException>()),
      );

      expect(
        () => readZipBytes(Uint8List(10)),
        throwsA(isA<ZipException>()),
      );
      expect(
        () => readZipBytes(Uint8List(100)),
        throwsA(isA<ZipException>()),
      );

      // Local File Header filename mismatch vs Central Directory
      final raw = _craftRawStoreZip('safe.txt', utf8.encode('ok'));
      final mismatch = Uint8List.fromList(raw)..[30] = 0x58; // 'Xafe.txt'
      expect(
        () => readZipBytes(mismatch).readEntry('safe.txt'),
        throwsA(isA<ZipException>()),
      );
    });

    test('rejects entry payload overlapping Central Directory', () {
      // Craft an archive where CD claims compressedSize larger than the space
      // before Central Directory so dataEnd > cdOffset.
      final payload = utf8.encode('hello');
      final raw = _craftRawStoreZip('overlap.txt', payload);
      // LFH is 30 + 11 ('overlap.txt') = 41, payload = 5 -> cdOffset = 46.
      // Bump compressedSize & uncompressedSize in both LFH and CDH to 20 so
      // dataEnd (41 + 20 = 61) overlaps CD at 46 while staying < buffer.length.
      final crafted = Uint8List.fromList(raw);
      crafted[18] = 20; // LFH compressedSize
      crafted[22] = 20; // LFH uncompressedSize
      crafted[46 + 20] = 20; // CDH compressedSize
      crafted[46 + 24] = 20; // CDH uncompressedSize
      final reader = readZipBytes(crafted);
      expect(
        () => reader.readEntry('overlap.txt'),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'message',
            contains('overlaps Central Directory'),
          ),
        ),
      );
    });

    test('aborts bounded deflate inflation on mismatch-header zip bomb', () {
      // Compress 1 MiB of zeros into ~1 KiB, but declare uncompressedSize = 16.
      final bigPayload = Uint8List(1024 * 1024);
      final compressed = Uint8List.fromList(
        ZLibCodec(raw: true).encode(bigPayload),
      );
      expect(compressed.length, lessThan(4096));

      final nameBytes = utf8.encode('bomb.bin');
      const declaredUncompressed = 16;
      final fakeCrc = crc32(Uint8List(declaredUncompressed));

      void u16(BytesBuilder b, int v) =>
          b.add(<int>[v & 0xff, (v >>> 8) & 0xff]);
      void u32(BytesBuilder b, int v) => b.add(<int>[
        v & 0xff,
        (v >>> 8) & 0xff,
        (v >>> 16) & 0xff,
        (v >>> 24) & 0xff,
      ]);

      final out = BytesBuilder(copy: false);
      u32(out, 0x04034b50);
      u16(out, 20);
      u16(out, 0x0800);
      u16(out, 8); // deflate
      u16(out, 0);
      u16(out, 0x0021);
      u32(out, fakeCrc);
      u32(out, compressed.length);
      u32(out, declaredUncompressed);
      u16(out, nameBytes.length);
      u16(out, 0);
      out
        ..add(nameBytes)
        ..add(compressed);

      final cdOffset = out.length;
      u32(out, 0x02014b50);
      u16(out, 0x0314);
      u16(out, 20);
      u16(out, 0x0800);
      u16(out, 8);
      u16(out, 0);
      u16(out, 0x0021);
      u32(out, fakeCrc);
      u32(out, compressed.length);
      u32(out, declaredUncompressed);
      u16(out, nameBytes.length);
      u16(out, 0);
      u16(out, 0);
      u16(out, 0);
      u16(out, 0);
      u32(out, 0);
      u32(out, 0);
      out.add(nameBytes);

      final cdSize = out.length - cdOffset;
      u32(out, 0x06054b50);
      u16(out, 0);
      u16(out, 0);
      u16(out, 1);
      u16(out, 1);
      u32(out, cdSize);
      u32(out, cdOffset);
      u16(out, 0);

      final reader = readZipBytes(out.takeBytes());
      expect(
        () => reader.readEntry('bomb.bin'),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'message',
            contains('exceeds declared size'),
          ),
        ),
      );
    });

    test('supports ZIP64 0xffff EOCD disk sentinels and rejects non-zero '
        'ZIP64 disk numbers', () {
      Uint8List buildZip64WithSentinels({required int zip64DiskNumber}) {
        final nameBytes = utf8.encode('z64.txt');
        final payload = utf8.encode('zip64 sentinel payload');
        final checksum = crc32(payload);

        void u16(BytesBuilder b, int v) =>
            b.add(<int>[v & 0xff, (v >>> 8) & 0xff]);
        void u32(BytesBuilder b, int v) => b.add(<int>[
          v & 0xff,
          (v >>> 8) & 0xff,
          (v >>> 16) & 0xff,
          (v >>> 24) & 0xff,
        ]);
        void u64(BytesBuilder b, int v) {
          u32(b, v & 0xffffffff);
          u32(b, v ~/ 0x100000000);
        }

        final out = BytesBuilder(copy: false);
        // LFH
        u32(out, 0x04034b50);
        u16(out, 45);
        u16(out, 0x0800);
        u16(out, 0);
        u16(out, 0);
        u16(out, 0x0021);
        u32(out, checksum);
        u32(out, payload.length);
        u32(out, payload.length);
        u16(out, nameBytes.length);
        u16(out, 0);
        out
          ..add(nameBytes)
          ..add(payload);

        final cdOffset = out.length;
        // CDH
        u32(out, 0x02014b50);
        u16(out, 0x032d);
        u16(out, 45);
        u16(out, 0x0800);
        u16(out, 0);
        u16(out, 0);
        u16(out, 0x0021);
        u32(out, checksum);
        u32(out, payload.length);
        u32(out, payload.length);
        u16(out, nameBytes.length);
        u16(out, 0);
        u16(out, 0);
        u16(out, 0);
        u16(out, 0);
        u32(out, 0);
        u32(out, 0);
        out.add(nameBytes);

        final cdSize = out.length - cdOffset;
        final zip64EocdOffset = out.length;

        // ZIP64 EOCD (56 bytes)
        u32(out, 0x06064b50);
        u64(out, 44); // record size
        u16(out, 0x032d);
        u16(out, 45);
        u32(out, zip64DiskNumber); // this disk
        u32(out, zip64DiskNumber); // cd start disk
        u64(out, 1);
        u64(out, 1);
        u64(out, cdSize);
        u64(out, cdOffset);

        // ZIP64 EOCD Locator (20 bytes)
        u32(out, 0x07064b50);
        u32(out, 0);
        u64(out, zip64EocdOffset);
        u32(out, 1);

        // Standard EOCD with 0xffff disk sentinels
        u32(out, 0x06054b50);
        u16(out, 0xffff);
        u16(out, 0xffff);
        u16(out, 0xffff);
        u16(out, 0xffff);
        u32(out, 0xffffffff);
        u32(out, 0xffffffff);
        u16(out, 0);

        return out.takeBytes();
      }

      final valid = buildZip64WithSentinels(zip64DiskNumber: 0);
      expect(
        utf8.decode(readZipBytes(valid).readEntry('z64.txt')!.bytes),
        'zip64 sentinel payload',
      );

      final multiDisk = buildZip64WithSentinels(zip64DiskNumber: 1);
      expect(() => readZipBytes(multiDisk), throwsA(isA<ZipException>()));
    });

    test('enforces configurable per-entry and cumulative zip-bomb caps and '
        'rejects overlapping local spans', () {
      final zipBytes = writeZipBytes(<ZipEntry>[
        ZipEntry(name: 'a.bin', bytes: Uint8List(60)),
        ZipEntry(name: 'b.bin', bytes: Uint8List(60)),
      ]);

      // Per-entry cap rejects entry exceeding maxEntryUncompressedBytes.
      final entryCapped = readZipBytes(
        zipBytes,
        maxEntryUncompressedBytes: 50,
      );
      expect(
        () => entryCapped.readEntry('a.bin'),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'exceeds limit',
            contains('exceeds limit'),
          ),
        ),
      );
      expect(entryCapped.readAllEntries, throwsA(isA<ZipException>()));

      // Cumulative cap allows single 60-byte entry, rejects second (120 > 100).
      final totalCapped1 = readZipBytes(
        zipBytes,
        maxTotalUncompressedBytes: 100,
      );
      expect(totalCapped1.readEntry('a.bin')!.bytes.length, 60);
      expect(
        () => totalCapped1.readEntry('b.bin'),
        throwsA(isA<ZipException>()),
      );

      final totalCapped2 = readZipBytes(
        zipBytes,
        maxTotalUncompressedBytes: 100,
      );
      expect(totalCapped2.readAllEntries, throwsA(isA<ZipException>()));

      // Overlapping local spans: two CD entries pointing at the same offset 0.
      final payload = utf8.encode('shared');
      final checksum = crc32(payload);
      final nameA = utf8.encode('a.txt');
      final nameB = utf8.encode('b.txt');
      void u16(BytesBuilder b, int v) =>
          b.add(<int>[v & 0xff, (v >>> 8) & 0xff]);
      void u32(BytesBuilder b, int v) => b.add(<int>[
        v & 0xff,
        (v >>> 8) & 0xff,
        (v >>> 16) & 0xff,
        (v >>> 24) & 0xff,
      ]);
      final bomb = BytesBuilder(copy: false);
      // Single LFH at offset 0
      u32(bomb, 0x04034b50);
      u16(bomb, 20);
      u16(bomb, 0x0800);
      u16(bomb, 0);
      u16(bomb, 0);
      u16(bomb, 0x0021);
      u32(bomb, checksum);
      u32(bomb, payload.length);
      u32(bomb, payload.length);
      u16(bomb, nameA.length);
      u16(bomb, 0);
      bomb
        ..add(nameA)
        ..add(payload);
      final cdOff = bomb.length;
      for (final n in [nameA, nameB]) {
        u32(bomb, 0x02014b50);
        u16(bomb, 0x0314);
        u16(bomb, 20);
        u16(bomb, 0x0800);
        u16(bomb, 0);
        u16(bomb, 0);
        u16(bomb, 0x0021);
        u32(bomb, checksum);
        u32(bomb, payload.length);
        u32(bomb, payload.length);
        u16(bomb, n.length);
        u16(bomb, 0);
        u16(bomb, 0);
        u16(bomb, 0);
        u16(bomb, 0);
        u32(bomb, 0);
        u32(bomb, 0); // Both point to localHeaderOffset 0!
        bomb.add(n);
      }
      final cdSz = bomb.length - cdOff;
      u32(bomb, 0x06054b50);
      u16(bomb, 0);
      u16(bomb, 0);
      u16(bomb, 2);
      u16(bomb, 2);
      u32(bomb, cdSz);
      u32(bomb, cdOff);
      u16(bomb, 0);

      expect(
        () => readZipBytes(bomb.takeBytes()),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'overlapping',
            contains('Overlapping'),
          ),
        ),
      );
    });

    test('rejects crafted ZIP64 entries with huge compressedSize without '
        '64-bit integer overflow and checks Store size before reading', () {
      void u16(BytesBuilder b, int v) =>
          b.add(<int>[v & 0xff, (v >>> 8) & 0xff]);
      void u32(BytesBuilder b, int v) => b.add(<int>[
        v & 0xff,
        (v >>> 8) & 0xff,
        (v >>> 16) & 0xff,
        (v >>> 24) & 0xff,
      ]);
      void u64(BytesBuilder b, int v) {
        u32(b, v & 0xffffffff);
        u32(b, v ~/ 0x100000000);
      }

      // Max 53-bit value accepted by _readU64LeChecked (0x001fffffffffffff).
      const hugeCompressedSize = 0x001fffffffffffff;
      Uint8List buildHugeCompressedZip64({required bool twoEntries}) {
        final payload = utf8.encode('hi');
        final checksum = crc32(payload);
        final name1 = utf8.encode('one.txt');
        final name2 = utf8.encode('two.txt');

        final out = BytesBuilder(copy: false);
        // LFH 1
        final lfh1Offset = out.length;
        u32(out, 0x04034b50);
        u16(out, 45);
        u16(out, 0x0800);
        u16(out, 0);
        u16(out, 0);
        u16(out, 0x0021);
        u32(out, checksum);
        u32(out, 0xffffffff);
        u32(out, payload.length);
        u16(out, name1.length);
        u16(out, 0);
        out
          ..add(name1)
          ..add(payload);

        var lfh2Offset = 0;
        if (twoEntries) {
          lfh2Offset = out.length;
          u32(out, 0x04034b50);
          u16(out, 45);
          u16(out, 0x0800);
          u16(out, 0);
          u16(out, 0);
          u16(out, 0x0021);
          u32(out, checksum);
          u32(out, payload.length);
          u32(out, payload.length);
          u16(out, name2.length);
          u16(out, 0);
          out
            ..add(name2)
            ..add(payload);
        }

        final cdOffset = out.length;
        // ZIP64 extra field for entry 1 carrying hugeCompressedSize.
        final extra1 = BytesBuilder(copy: false);
        u16(extra1, 0x0001);
        u16(extra1, 8);
        u64(extra1, hugeCompressedSize);
        final extra1Bytes = extra1.takeBytes();

        // CDH 1
        u32(out, 0x02014b50);
        u16(out, 0x032d);
        u16(out, 45);
        u16(out, 0x0800);
        u16(out, 0);
        u16(out, 0);
        u16(out, 0x0021);
        u32(out, checksum);
        u32(out, 0xffffffff); // triggers ZIP64 compressedSize lookup
        u32(out, payload.length);
        u16(out, name1.length);
        u16(out, extra1Bytes.length);
        u16(out, 0);
        u16(out, 0);
        u16(out, 0);
        u32(out, 0);
        u32(out, lfh1Offset);
        out
          ..add(name1)
          ..add(extra1Bytes);

        if (twoEntries) {
          // CDH 2
          u32(out, 0x02014b50);
          u16(out, 0x032d);
          u16(out, 45);
          u16(out, 0x0800);
          u16(out, 0);
          u16(out, 0);
          u16(out, 0x0021);
          u32(out, checksum);
          u32(out, payload.length);
          u32(out, payload.length);
          u16(out, name2.length);
          u16(out, 0);
          u16(out, 0);
          u16(out, 0);
          u16(out, 0);
          u32(out, 0);
          u32(out, lfh2Offset);
          out.add(name2);
        }

        final cdSize = out.length - cdOffset;
        final count = twoEntries ? 2 : 1;
        u32(out, 0x06054b50);
        u16(out, 0);
        u16(out, 0);
        u16(out, count);
        u16(out, count);
        u32(out, cdSize);
        u32(out, cdOffset);
        u16(out, 0);
        return out.takeBytes();
      }

      // Two-entry archive: rejected immediately by overflow-safe overlap check.
      expect(
        () => readZipBytes(buildHugeCompressedZip64(twoEntries: true)),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'overlapping',
            contains('Overlapping'),
          ),
        ),
      );

      // Single-entry archive: rejected by overflow-safe CD overlap check
      // before allocating/reading.
      final singleReader = readZipBytes(
        buildHugeCompressedZip64(twoEntries: false),
      );
      expect(
        () => singleReader.readEntry('one.txt'),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'overlaps CD',
            contains('overlaps Central Directory'),
          ),
        ),
      );

      // Corrupt Stored entry where compressedSize != uncompressedSize (both
      // within CD bounds) is rejected with Stored size mismatch.
      final rawStore = _craftRawStoreZip('bad_store.txt', utf8.encode('12345'));
      final badStore = Uint8List.fromList(rawStore);
      // Reduce uncompressedSize in both LFH and CDH from 5 to 3 while leaving
      // compressedSize = 5.
      const lfhLen = 30 + 'bad_store.txt'.length + 5;
      badStore[22] = 3;
      badStore[lfhLen + 24] = 3;
      expect(
        () => readZipBytes(badStore).readEntry('bad_store.txt'),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'stored size mismatch',
            contains('Stored ZIP entry size mismatch'),
          ),
        ),
      );
    });

    test(
      'ZipReader.fromFile reads small entries via RandomAccessFile and '
      'ZipWriter.writeSingleStoredFile streams multi-chunk files cleanly',
      () {
        final tmp = Directory.systemTemp.createTempSync('xtask_zip_stream_');
        addTearDown(() => tmp.deleteSync(recursive: true));

        // Stream a 200 KiB file (> 3 chunks of 64 KiB) into a stored ZIP.
        final sourcePayload = Uint8List.fromList(
          List<int>.generate(200 * 1024 + 137, (i) => (i * 31 + 7) & 0xff),
        );
        final msixFile = File(p.join(tmp.path, 'app.msix'))
          ..writeAsBytesSync(sourcePayload);
        final uploadZip = File(p.join(tmp.path, 'app.msixupload'));
        final stamp = DateTime.utc(2026, 8, 20, 12, 34, 56);

        ZipWriter.writeSingleStoredFile(
          msixFile,
          'app.msix',
          uploadZip,
          lastModified: stamp,
        );

        final reader = readZipFile(uploadZip);
        final headers = reader.listEntries();
        expect(headers, hasLength(1));
        expect(headers.single.name, 'app.msix');
        expect(headers.single.compressionMethod, ZipCompressionMethod.store);
        expect(headers.single.uncompressedSize, sourcePayload.length);
        expect(headers.single.compressedSize, sourcePayload.length);

        final entry = reader.readEntry('app.msix')!;
        expect(entry.bytes, sourcePayload);
        expect(entry.lastModified, stamp);

        // Refuses directory entry name, missing source, or overwriting source.
        expect(
          () => ZipWriter.writeSingleStoredFile(msixFile, 'dir/', uploadZip),
          throwsA(isA<ZipException>()),
        );
        expect(
          () => ZipWriter.writeSingleStoredFile(
            File(p.join(tmp.path, 'missing.msix')),
            'app.msix',
            uploadZip,
          ),
          throwsA(isA<ZipException>()),
        );
        expect(
          () => ZipWriter.writeSingleStoredFile(msixFile, 'app.msix', msixFile),
          throwsA(isA<ZipException>()),
        );

        if (hasUnzip) {
          final res = Process.runSync('unzip', ['-t', uploadZip.path]);
          expect(res.exitCode, 0, reason: '${res.stdout} ${res.stderr}');
        }
      },
    );
  });

  group(
    'System unzip & Python zipfile interoperability',
    () {
      late Directory tmp;

      setUp(() {
        tmp = Directory.systemTemp.createTempSync('xtask_ship_zip_interop_');
        addTearDown(() => tmp.deleteSync(recursive: true));
      });

      test('Dart-written ZIP passes unzip -t and extracts cleanly', () {
        final zipFile = File(p.join(tmp.path, 'dart_out.zip'));
        writeZipFile(zipFile, <ZipEntry>[
          ZipEntry(
            name: 'AppxManifest.xml',
            bytes: Uint8List.fromList(utf8.encode('<Package/>')),
          ),
          ZipEntry(
            name: 'assets/raw.bin',
            bytes: Uint8List.fromList(List<int>.generate(256, (i) => i)),
            compressionMethod: ZipCompressionMethod.store,
          ),
          ZipEntry(
            name: 'docs/реліз-notes.txt',
            bytes: Uint8List.fromList(utf8.encode('Випуск 1.0.0\n' * 10)),
          ),
          ZipEntry(name: 'empty.txt', bytes: Uint8List(0)),
        ]);

        final testRes = Process.runSync('unzip', ['-t', zipFile.path]);
        expect(
          testRes.exitCode,
          0,
          reason: '${testRes.stdout} ${testRes.stderr}',
        );

        final extractDir = Directory(p.join(tmp.path, 'extracted'))
          ..createSync();
        final extRes = Process.runSync('unzip', [
          '-q',
          zipFile.path,
          '-d',
          extractDir.path,
        ]);
        expect(
          extRes.exitCode,
          0,
          reason: '${extRes.stdout} ${extRes.stderr}',
        );
        expect(
          File(p.join(extractDir.path, 'AppxManifest.xml')).readAsStringSync(),
          '<Package/>',
        );
        expect(
          File(p.join(extractDir.path, 'empty.txt')).readAsBytesSync(),
          isEmpty,
        );
      }, skip: hasUnzip ? false : 'unzip CLI not installed');

      test('Bidirectional interop with python3 zipfile (including Store & '
          'Deflate)', () {
        final dartZip = File(p.join(tmp.path, 'from_dart.zip'));
        writeZipFile(dartZip, <ZipEntry>[
          ZipEntry(
            name: 'base/manifest/AndroidManifest.xml',
            bytes: Uint8List.fromList(utf8.encode('<manifest package="a.b"/>')),
          ),
          ZipEntry(
            name: 'utf8/café.txt',
            bytes: Uint8List.fromList(utf8.encode('espresso' * 25)),
          ),
        ]);

        const verifyScript =
            'import zipfile, sys; '
            'zf = zipfile.ZipFile(sys.argv[1]); '
            'assert zf.testzip() is None; '
            'assert zf.read("base/manifest/AndroidManifest.xml") == '
            r'b"<manifest package=\"a.b\"/>"; '
            'assert zf.read("utf8/café.txt") == b"espresso" * 25';
        final pyVerify = Process.runSync('python3', [
          '-c',
          verifyScript,
          dartZip.path,
        ]);
        expect(
          pyVerify.exitCode,
          0,
          reason: '${pyVerify.stdout} ${pyVerify.stderr}',
        );

        // Create a ZIP with Python (Store, Deflate, archive comment, ZIP64).
        final pyZip = File(p.join(tmp.path, 'from_python.zip'));
        const createScript =
            'import zipfile, sys; '
            'zf = zipfile.ZipFile(sys.argv[1], "w"); '
            'zf.comment = b"python archive comment"; '
            'zf.writestr("Payload/Demo.app/Info.plist", "<plist/>", '
            'compress_type=zipfile.ZIP_DEFLATED); '
            'zf.writestr("raw.bin", bytes(range(256)), '
            'compress_type=zipfile.ZIP_STORED); '
            'zf.writestr("empty.txt", b"", '
            'compress_type=zipfile.ZIP_DEFLATED); '
            'zf.close()';
        final pyCreate = Process.runSync('python3', [
          '-c',
          createScript,
          pyZip.path,
        ]);
        expect(
          pyCreate.exitCode,
          0,
          reason: '${pyCreate.stdout} ${pyCreate.stderr}',
        );

        final reader = readZipFile(pyZip);
        expect(
          utf8.decode(reader.readEntry('Payload/Demo.app/Info.plist')!.bytes),
          '<plist/>',
        );
        expect(
          reader.readEntry('raw.bin')!.bytes,
          Uint8List.fromList(List<int>.generate(256, (i) => i)),
        );
        expect(reader.readEntry('empty.txt')!.bytes, isEmpty);

        // Also test ZIP64 extra field + Data Descriptor (bit 3) from Python.
        final pyZip64 = File(p.join(tmp.path, 'from_python_zip64.zip'));
        const zip64Script =
            'import zipfile, sys; '
            'zf = zipfile.ZipFile(sys.argv[1], "w"); '
            'f = zf.open("streamed.txt", "w", force_zip64=True); '
            'f.write(b"streamed zip64 data" * 10); '
            'f.close(); '
            'zf.close()';
        final py64Res = Process.runSync('python3', [
          '-c',
          zip64Script,
          pyZip64.path,
        ]);
        expect(
          py64Res.exitCode,
          0,
          reason: '${py64Res.stdout} ${py64Res.stderr}',
        );
        final reader64 = readZipFile(pyZip64);
        expect(
          utf8.decode(reader64.readEntry('streamed.txt')!.bytes),
          'streamed zip64 data' * 10,
        );
      }, skip: hasPython3 ? false : 'python3 not installed');
    },
  );

  group('audit regressions', () {
    Uint8List twoEntries(String first, String second) {
      final bytes = ZipWriter.writeBytes([
        ZipEntry(name: first, bytes: Uint8List.fromList([1])),
        ZipEntry(name: 'res/zz.xml', bytes: Uint8List.fromList([2])),
      ]);
      return _renameEntry(bytes, 'res/zz.xml', second);
    }

    test('reads entries whose names differ only in letter case', () {
      final reader = ZipReader.fromBytes(
        twoEntries('res/aB.xml', 'res/ab.xml'),
      );
      expect(reader.readEntry('res/aB.xml')!.bytes, [1]);
      expect(reader.readEntry('res/ab.xml')!.bytes, [2]);
    });

    test('rejects an entry name that occurs twice', () {
      expect(
        () => ZipReader.fromBytes(twoEntries('res/ab.xml', 'res/ab.xml')),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'message',
            contains('Duplicate ZIP entry name'),
          ),
        ),
      );
    });

    test('writer rejects case-insensitive duplicate entries and reader '
        'respects maxCentralDirectoryBytes', () {
      expect(
        () => ZipWriter.writeBytes([
          ZipEntry(name: 'App.txt', bytes: Uint8List.fromList([1])),
          ZipEntry(name: 'app.txt', bytes: Uint8List.fromList([2])),
        ]),
        throwsA(isA<ZipException>()),
      );

      final bytes = ZipWriter.writeBytes([
        ZipEntry(name: 'hello.txt', bytes: Uint8List.fromList([1, 2, 3])),
      ]);
      expect(
        () => ZipReader.fromBytes(bytes, maxCentralDirectoryBytes: 4),
        throwsA(
          isA<ZipException>().having(
            (e) => e.message,
            'message',
            contains('Central Directory size'),
          ),
        ),
      );
    });

    test('surfaces POSIX symlink entries via isSymlink', () {
      final zipBytes = Uint8List.fromList(
        ZipWriter.writeBytes([
          ZipEntry(name: 'link', bytes: utf8.encode('/etc/passwd')),
        ]),
      );
      // Locate Central Directory header and set POSIX S_IFLNK (0xa1ff << 16).
      final bd = ByteData.sublistView(zipBytes);
      for (var i = 0; i <= zipBytes.length - 46; i++) {
        if (bd.getUint32(i, Endian.little) == 0x02014b50) {
          bd.setUint32(i + 38, 0xa1ff << 16, Endian.little);
          break;
        }
      }
      final reader = ZipReader.fromBytes(zipBytes);
      expect(reader.listEntries().single.isSymlink, isTrue);
    });

    test('ZipWriter.writeFile refuses symlink target and writeStreamedFiles '
        'round-trips multiple files', () {
      final tmp = Directory.systemTemp.createTempSync('xtask_zip_reg_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final victim = File(p.join(tmp.path, 'victim.zip'))
        ..writeAsStringSync('keep');
      final link = Link(p.join(tmp.path, 'link.zip'))..createSync(victim.path);
      if (!Platform.isWindows) {
        expect(
          () => ZipWriter.writeFile(
            File(link.path),
            [
              ZipEntry(name: 'a.txt', bytes: Uint8List.fromList([1])),
            ],
          ),
          throwsA(isA<ZipException>()),
        );
      }
      expect(victim.readAsStringSync(), 'keep');

      final f1 = File(p.join(tmp.path, 'a.so'))
        ..writeAsBytesSync(List<int>.generate(1024, (i) => i & 0xff));
      final f2 = File(p.join(tmp.path, 'b.so'))
        ..writeAsBytesSync(utf8.encode('second-symbol-file'));
      final outZip = File(p.join(tmp.path, 'symbols.zip'));
      ZipWriter.writeStreamedFiles(outZip, [
        (name: 'arm64-v8a/a.so', file: f1, lastModified: null),
        (name: 'armeabi-v7a/b.so', file: f2, lastModified: null),
      ]);
      final reader = ZipReader.fromFile(outZip);
      expect(reader.readEntry('arm64-v8a/a.so')!.bytes, f1.readAsBytesSync());
      expect(reader.readEntry('armeabi-v7a/b.so')!.bytes, f2.readAsBytesSync());
    });

    Directory scratch() {
      final dir = Directory.systemTemp.createTempSync('xtask_zip_streamed_');
      addTearDown(() => dir.deleteSync(recursive: true));
      return dir;
    }

    test('writeStreamedFiles refuses a source that is a symbolic link', () {
      final tmp = scratch();
      final target = File(p.join(tmp.path, 'id_rsa'))
        ..writeAsStringSync('not for the archive');
      final link = Link(p.join(tmp.path, 'a.so'))..createSync(target.path);
      final out = File(p.join(tmp.path, 'symbols.zip'));

      expect(
        () => ZipWriter.writeStreamedFiles(out, [
          (name: 'a.so', file: File(link.path), lastModified: null),
        ]),
        _zipError('symbolic link'),
      );
      expect(out.existsSync(), isFalse);
    }, testOn: '!windows');

    test('writeStreamedFiles leaves a source alone when the output is that '
        'file', () {
      final tmp = scratch();
      final source = File(p.join(tmp.path, 'a.so'))
        ..writeAsStringSync('keep me');

      expect(
        () => ZipWriter.writeStreamedFiles(File(source.path), [
          (name: 'a.so', file: source, lastModified: null),
        ]),
        _zipError('must not overwrite source'),
      );
      expect(source.readAsStringSync(), 'keep me');
    });
  });

  // These archives are uploaded to the stores, so the writers' output is held
  // byte for byte: every header field spelled out, little-endian.
  group('the bytes the writers produce', () {
    final stamp = DateTime.utc(2026, 8, 20, 12, 34, 56);
    const dosStamp = '5c64 145d';
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('xtask_zip_bytes_');
      addTearDown(() => tmp.deleteSync(recursive: true));
    });

    File source(String name, String content) =>
        File(p.join(tmp.path, name))..writeAsStringSync(content);

    test('writeStreamedFiles: deflate, no data descriptor, no extra field, '
        'the UTF-8 flag on every name', () {
      final out = File(p.join(tmp.path, 'out.zip'));
      ZipWriter.writeStreamedFiles(out, [
        (name: 'a.so', file: source('a', 'abc'), lastModified: stamp),
        (name: 'lib/é.so', file: source('e', ''), lastModified: stamp),
      ]);

      expect(out.readAsBytesSync(), [
        // local header 'a.so' at 0
        ..._hex('504b0304 1400 0008 0800 $dosStamp c2412435'),
        ..._hex('05000000 03000000 0400 0000'),
        ...utf8.encode('a.so'),
        ..._hex('4b4c4a0600'),
        // local header 'lib/é.so' at 39
        ..._hex('504b0304 1400 0008 0800 $dosStamp 00000000'),
        ..._hex('02000000 00000000 0900 0000'),
        ...utf8.encode('lib/é.so'),
        ..._hex('0300'),
        // central directory at 80
        ..._hex('504b0102 1403 1400 0008 0800 $dosStamp c2412435'),
        ..._hex('05000000 03000000 0400 0000 0000 0000 0000'),
        ..._hex('0000a481 00000000'),
        ...utf8.encode('a.so'),
        ..._hex('504b0102 1403 1400 0008 0800 $dosStamp 00000000'),
        ..._hex('02000000 00000000 0900 0000 0000 0000 0000'),
        ..._hex('0000a481 27000000'),
        ...utf8.encode('lib/é.so'),
        // end of central directory
        ..._hex('504b0506 0000 0000 0200 0200 69000000 50000000 0000'),
      ]);
    });

    test('writeSingleStoredFile: store, no data descriptor, no extra '
        'field', () {
      final out = File(p.join(tmp.path, 'out.msixupload'));
      ZipWriter.writeSingleStoredFile(
        source('app', 'abc'),
        'é.msix',
        out,
        lastModified: stamp,
      );

      expect(out.readAsBytesSync(), [
        ..._hex('504b0304 1400 0008 0000 $dosStamp c2412435'),
        ..._hex('03000000 03000000 0700 0000'),
        ...utf8.encode('é.msix'),
        ...utf8.encode('abc'),
        ..._hex('504b0102 1403 1400 0008 0000 $dosStamp c2412435'),
        ..._hex('03000000 03000000 0700 0000 0000 0000 0000'),
        ..._hex('0000a481 00000000'),
        ...utf8.encode('é.msix'),
        ..._hex('504b0506 0000 0000 0100 0100 35000000 28000000 0000'),
      ]);
    });

    test('both writers clamp a time outside the DOS range by its year and '
        'take the file time when none is given', () {
      final file = source('a', 'abc')..setLastModifiedSync(stamp);
      // Where each writer puts the time of its first entry's local header.
      List<int> timeOf(DateTime? lastModified, {required bool stored}) {
        final out = File(p.join(tmp.path, 'out.zip'));
        if (stored) {
          ZipWriter.writeSingleStoredFile(
            file,
            'a',
            out,
            lastModified: lastModified,
          );
        } else {
          ZipWriter.writeStreamedFiles(out, [
            (name: 'a', file: file, lastModified: lastModified),
          ]);
        }
        return out.readAsBytesSync().sublist(10, 14);
      }

      for (final stored in [false, true]) {
        expect(
          timeOf(DateTime.utc(1970, 8, 20, 12, 34, 56), stored: stored),
          _hex('5c64 1401'),
        );
        expect(
          timeOf(DateTime.utc(2200, 8, 20, 12, 34, 56), stored: stored),
          _hex('5c64 14ff'),
        );
        expect(timeOf(null, stored: stored), _hex(dosStamp));
      }
    });

    test('writeStreamedFiles refuses more entries than a ZIP without ZIP64 '
        'holds, and leaves no output', () {
      final out = File(p.join(tmp.path, 'out.zip'));
      final file = source('a', 'abc');
      expect(
        () => ZipWriter.writeStreamedFiles(
          out,
          List.filled(65535, (name: 'a', file: file, lastModified: null)),
        ),
        _zipError('at most 65534 entries'),
      );
      expect(out.existsSync(), isFalse);
    });

    test('both writers refuse a name longer than its length field, and leave '
        'no output', () {
      final out = File(p.join(tmp.path, 'out.zip'));
      final file = source('a', 'abc');
      final name = 'n' * 65536;
      expect(
        () => ZipWriter.writeStreamedFiles(out, [
          (name: name, file: file, lastModified: null),
        ]),
        _zipError('exceeds 65535 bytes'),
      );
      expect(out.existsSync(), isFalse);
      expect(
        () => ZipWriter.writeSingleStoredFile(file, name, out),
        _zipError('exceeds 65535 bytes'),
      );
      expect(out.existsSync(), isFalse);
    });

    test('writeStreamedFiles refuses a directory entry and two names that '
        'differ at most in letter case', () {
      final out = File(p.join(tmp.path, 'out.zip'));
      final file = source('a', 'abc');
      expect(
        () => ZipWriter.writeStreamedFiles(out, [
          (name: 'dir/', file: file, lastModified: null),
        ]),
        _zipError('must not be a directory'),
      );
      for (final second in ['dup.txt', 'Dup.txt']) {
        expect(
          () => ZipWriter.writeStreamedFiles(out, [
            (name: 'dup.txt', file: file, lastModified: null),
            (name: second, file: file, lastModified: null),
          ]),
          _zipError('Duplicate ZIP entry name'),
        );
      }
      expect(out.existsSync(), isFalse);
    });

    test('both writers refuse an output that is a symbolic link', () {
      final victim = source('victim', 'keep');
      final link = Link(p.join(tmp.path, 'link.zip'))..createSync(victim.path);
      final file = source('a', 'abc');
      expect(
        () => ZipWriter.writeStreamedFiles(File(link.path), [
          (name: 'a', file: file, lastModified: null),
        ]),
        _zipError('must not be a symbolic link'),
      );
      expect(
        () => ZipWriter.writeSingleStoredFile(file, 'a', File(link.path)),
        _zipError('must not be a symbolic link'),
      );
      expect(victim.readAsStringSync(), 'keep');
    }, testOn: '!windows');
  });
}
