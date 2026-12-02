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
}
