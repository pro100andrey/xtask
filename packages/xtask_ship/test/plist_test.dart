import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xtask_ship/src/apple/plist.dart';

bool _hasPython3() {
  try {
    return Process.runSync('python3', const ['--version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// Minimal pure-Dart `bplist00` writer for constructing valid and malformed
/// binary test fixtures without shelling out to external tools.
Uint8List _buildBinaryPlist({
  required List<Uint8List> encodedObjects,
  int topObject = 0,
  int offsetIntSize = 2,
  int objectRefSize = 1,
}) {
  final out = BytesBuilder(copy: false)..add(ascii.encode('bplist00'));

  final offsets = <int>[];
  for (final obj in encodedObjects) {
    offsets.add(out.length);
    out.add(obj);
  }

  final offsetTableOffset = out.length;
  for (final off in offsets) {
    out.add(_encodeUintBe(off, offsetIntSize));
  }

  // 32-byte trailer: 6 unused + offsetIntSize + objectRefSize + 3*uint64
  final trailer = Uint8List(32)
    ..[6] = offsetIntSize
    ..[7] = objectRefSize;
  ByteData.sublistView(trailer)
    ..setUint64(8, encodedObjects.length)
    ..setUint64(16, topObject)
    ..setUint64(24, offsetTableOffset);
  out.add(trailer);
  return out.takeBytes();
}

Uint8List _encodeUintBe(int value, int width) {
  final out = Uint8List(width);
  var remaining = value;
  for (var i = width - 1; i >= 0; i--) {
    out[i] = remaining & 0xff;
    remaining >>>= 8;
  }
  return out;
}

Uint8List _bplistLengthHeader(int highNibble, int length) {
  if (length < 15) {
    return Uint8List.fromList([(highNibble << 4) | length]);
  }
  if (length <= 0xff) {
    return Uint8List.fromList([(highNibble << 4) | 0x0f, 0x10, length]);
  }
  return Uint8List.fromList([
    (highNibble << 4) | 0x0f,
    0x11,
    (length >> 8) & 0xff,
    length & 0xff,
  ]);
}

Uint8List _bplistAscii(String s) {
  final bytes = ascii.encode(s);
  return Uint8List.fromList([
    ..._bplistLengthHeader(0x5, bytes.length),
    ...bytes,
  ]);
}

Uint8List _bplistUtf16Be(String s) {
  final units = s.codeUnits;
  final out = BytesBuilder(copy: false)
    ..add(_bplistLengthHeader(0x6, units.length));
  for (final u in units) {
    out.add([(u >> 8) & 0xff, u & 0xff]);
  }
  return out.takeBytes();
}

Uint8List _bplistData(List<int> bytes) =>
    Uint8List.fromList([..._bplistLengthHeader(0x4, bytes.length), ...bytes]);

Uint8List _bplistDate(DateTime utc) {
  final seconds =
      utc.toUtc().difference(DateTime.utc(2001)).inMicroseconds /
      Duration.microsecondsPerSecond;
  final buf = Uint8List(9);
  buf[0] = 0x33;
  ByteData.sublistView(buf, 1).setFloat64(0, seconds);
  return buf;
}

Uint8List _bplistFloat32(double value) {
  final buf = Uint8List(5);
  buf[0] = 0x22;
  ByteData.sublistView(buf, 1).setFloat32(0, value);
  return buf;
}

Uint8List _bplistFloat64(double value) {
  final buf = Uint8List(9);
  buf[0] = 0x23;
  ByteData.sublistView(buf, 1).setFloat64(0, value);
  return buf;
}

Uint8List _bplistInt64(int value) {
  final buf = Uint8List(9);
  buf[0] = 0x13;
  ByteData.sublistView(buf, 1).setInt64(0, value);
  return buf;
}

void main() {
  final hasPython3 = _hasPython3();

  group('parsePlistXml', () {
    test('parses realistic Apple .mobileprovision XML plist', () {
      final certBytes = Uint8List.fromList([
        0x30,
        0x82,
        0x01,
        0x0a,
        0xde,
        0xad,
      ]);
      final certB64 = base64.encode(certBytes);
      final xml =
          '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- Signed provisioning profile payload -->
<plist version="1.0">
<dict>
  <key>AppIDName</key>
  <string>Acme &amp; Co &lt;Prod&gt; &#x1F680;</string>
  <key>ApplicationIdentifierPrefix</key>
  <array>
    <string>TEAM123456</string>
  </array>
  <key>CreationDate</key>
  <date>2026-01-15T10:30:00Z</date>
  <key>DeveloperCertificates</key>
  <array>
    <data>
      ${certB64.substring(0, 4)}
      ${certB64.substring(4)}
    </data>
  </array>
  <key>Entitlements</key>
  <dict>
    <key>application-identifier</key>
    <string>TEAM123456.com.acme.demo</string>
    <key>get-task-allow</key>
    <false/>
    <key>aps-environment</key>
    <string>production</string>
    <key>keychain-access-groups</key>
    <array>
      <string>TEAM123456.*</string>
    </array>
  </dict>
  <key>ExpirationDate</key>
  <date>2027-01-15T10:30:00Z</date>
  <key>Name</key>
  <string><![CDATA[iOS Distribution "Main" 'Profile']]></string>
  <key>ProvisionsAllDevices</key>
  <true/>
  <key>TimeToLive</key>
  <integer>365</integer>
  <key>NegativeInt</key>
  <integer>-42</integer>
  <key>HexInt</key>
  <integer>0x10</integer>
  <key>Score</key>
  <real>3.25</real>
  <key>EmptyString</key>
  <string/>
  <key>EmptyDict</key>
  <dict/>
  <key>EmptyArray</key>
  <array/>
  <key>EmptyData</key>
  <data/>
  <key>NumericEntity</key>
  <string>&#65;&#x42;&quot;&apos;</string>
</dict>
</plist>
''';

      final parsed = parsePlistBytes(Uint8List.fromList(utf8.encode(xml)));
      expect(parsed, isA<Map<String, Object?>>());
      final map = parsed! as Map<String, Object?>;

      expect(map['AppIDName'], 'Acme & Co <Prod> 🚀');
      expect(map['ApplicationIdentifierPrefix'], ['TEAM123456']);
      expect(map['CreationDate'], DateTime.utc(2026, 1, 15, 10, 30));
      expect(map['ExpirationDate'], DateTime.utc(2027, 1, 15, 10, 30));
      expect((map['CreationDate']! as DateTime).isUtc, isTrue);
      expect(map['DeveloperCertificates'], [certBytes]);
      expect(map['Name'], 'iOS Distribution "Main" \'Profile\'');
      expect(map['ProvisionsAllDevices'], isTrue);
      expect(map['TimeToLive'], 365);
      expect(map['NegativeInt'], -42);
      expect(map['HexInt'], 16);
      expect(map['Score'], 3.25);
      expect(map['EmptyString'], '');
      expect(map['EmptyDict'], isEmpty);
      expect(map['EmptyArray'], isEmpty);
      expect(map['EmptyData'], Uint8List(0));
      expect(map['NumericEntity'], 'AB"\'');

      final entitlements = map['Entitlements']! as Map<String, Object?>;
      expect(
        entitlements['application-identifier'],
        'TEAM123456.com.acme.demo',
      );
      expect(entitlements['get-task-allow'], isFalse);
      expect(entitlements['keychain-access-groups'], ['TEAM123456.*']);
    });

    test(
      'handles UTF-8 BOM, DOCTYPE internal subset, comments inside text, and '
      'explicit <true></true>',
      () {
        const xml =
            '\uFEFF<?xml version="1.0"?>\n'
            '<!DOCTYPE plist [ <!ENTITY ignored "ok"> ]>\n'
            '<plist version="1.0"><dict>\n'
            '<key>a</key><string>hel<!-- c -->lo</string>\n'
            '<key>b</key><true></true>\n'
            '<key>c</key><false></false>\n'
            '<key/><string>empty-key</string>\n'
            '</dict></plist>';
        final map = parsePlistXml(xml)! as Map<String, Object?>;
        expect(map['a'], 'hello');
        expect(map['b'], isTrue);
        expect(map['c'], isFalse);
        expect(map[''], 'empty-key');
      },
    );

    test('rejects malformed XML plists with FormatException', () {
      const badInputs = <String>[
        '',
        '<dict/>',
        '<plist/>',
        '<plist></plist>',
        '<plist><dict><key>orphan</key></dict></plist>',
        '<plist><dict><string>no-key</string></dict></plist>',
        '<plist><key>outside</key></plist>',
        '<plist><dict><key>k</key><string>unclosed</dict></plist>',
        '<plist><array><string>a</string></dict></plist>',
        '<plist><string>&unknown;</string></plist>',
        '<plist><string>bad &amp</string></plist>',
        '<plist><string>&#0;</string></plist>',
        '<plist><string><nested/></string></plist>',
        '<plist><integer>not-a-number</integer></plist>',
        '<plist><integer/></plist>',
        '<plist><real>nope</real></plist>',
        '<plist><date>not-a-date</date></plist>',
        '<plist><data>!!!not-base64!!!</data></plist>',
        '<plist><true>extra</true></plist>',
        '<plist><unknown/></plist>',
        '<plist><dict/></plist><extra/>',
        '<!-- unclosed comment <plist><dict/></plist>',
      ];
      for (final bad in badInputs) {
        expect(
          () => parsePlistXml(bad),
          throwsFormatException,
          reason: 'expected FormatException for: $bad',
        );
      }
    });
  });

  group('parseBinaryPlist (bplist00)', () {
    test('decodes all bplist00 object types including nested dicts, dates, '
        'UTF-16BE strings, float32/float64, and negative int64', () {
      final expectedDate = DateTime.utc(2026, 12, 3, 14, 30, 45);
      final rawBytes = Uint8List.fromList([0x00, 0x11, 0x22, 0x33, 0xff]);
      const longAscii = '0123456789abcdefghijklmnopqrstuvwxyz'; // > 14 chars
      const unicodeText = 'Привет 日本語 🚀';

      // Object table:
      // 0: root dict (10 pairs)
      // 1..10: keys
      // 11..20: values (including nested array 19 and nested dict 20)
      final objects = <Uint8List>[
        // 0: root dict with 10 entries: keys 1..10, values 11..20
        Uint8List.fromList([
          0xda,
          1,
          2,
          3,
          4,
          5,
          6,
          7,
          8,
          9,
          10,
          11,
          12,
          13,
          14,
          15,
          16,
          17,
          18,
          19,
          20,
        ]),
        // Keys (1..10)
        _bplistAscii('nullVal'), // 1
        _bplistAscii('boolTrue'), // 2
        _bplistAscii('boolFalse'), // 3
        _bplistAscii('smallInt'), // 4
        _bplistAscii('negInt64'), // 5
        _bplistAscii('float32'), // 6
        _bplistAscii('float64'), // 7
        _bplistAscii('date'), // 8
        _bplistAscii('data'), // 9
        _bplistAscii('nested'), // 10
        // Values (11..20)
        Uint8List.fromList([0x00]), // 11: null
        Uint8List.fromList([0x09]), // 12: true
        Uint8List.fromList([0x08]), // 13: false
        Uint8List.fromList([0x11, 0x01, 0x02]), // 14: 258 (2-byte unsigned)
        _bplistInt64(-9876543210), // 15: signed 64-bit negative int
        _bplistFloat32(1.5), // 16: float32
        _bplistFloat64(3.141592653589793), // 17: float64
        _bplistDate(expectedDate), // 18: Apple epoch date
        _bplistData(rawBytes), // 19: binary data
        // 20: nested dict { 'long': 22, 'unicode': 24, 'arr': 25 }
        Uint8List.fromList([0xd3, 21, 23, 25, 22, 24, 26]),
        _bplistAscii('long'), // 21
        _bplistAscii(longAscii), // 22 (extended length >= 15)
        _bplistAscii('unicode'), // 23
        _bplistUtf16Be(unicodeText), // 24 (UTF-16BE with surrogate pair)
        _bplistAscii('arr'), // 25
        Uint8List.fromList([0xa2, 12, 14]), // 26: [true, 258]
      ];

      final bplist = _buildBinaryPlist(encodedObjects: objects);
      final parsed = parsePlistBytes(bplist)! as Map<String, Object?>;

      expect(parsed['nullVal'], isNull);
      expect(parsed['boolTrue'], isTrue);
      expect(parsed['boolFalse'], isFalse);
      expect(parsed['smallInt'], 258);
      expect(parsed['negInt64'], -9876543210);
      expect(parsed['float32'], 1.5);
      expect(parsed['float64'], closeTo(3.141592653589793, 1e-12));
      expect(parsed['date'], expectedDate);
      expect((parsed['date']! as DateTime).isUtc, isTrue);
      expect(parsed['data'], rawBytes);

      final nested = parsed['nested']! as Map<String, Object?>;
      expect(nested['long'], longAscii);
      expect(nested['unicode'], unicodeText);
      expect(nested['arr'], [true, 258]);
    });

    test('rejects cyclic references, DAG expansion bombs, bad headers, and '
        'out-of-bounds offsets', () {
      // Truncated / empty / unsupported version
      expect(() => parsePlistBytes(Uint8List(0)), throwsFormatException);
      expect(
        () => parsePlistBytes(Uint8List.fromList(ascii.encode('bplist01'))),
        throwsFormatException,
      );
      expect(() => parseBinaryPlist(Uint8List(39)), throwsFormatException);

      // Direct cycle: object 0 is an array containing object 0.
      final cyclicArray = _buildBinaryPlist(
        encodedObjects: [
          Uint8List.fromList([0xa1, 0]),
        ],
      );
      expect(() => parseBinaryPlist(cyclicArray), throwsFormatException);

      // Mutual cycle: dict 0 -> array 1 -> dict 0.
      final mutualCycle = _buildBinaryPlist(
        encodedObjects: [
          Uint8List.fromList([0xd1, 2, 1]), // 0: {'loop': obj 1}
          Uint8List.fromList([0xa1, 0]), // 1: [obj 0]
          _bplistAscii('loop'), // 2
        ],
      );
      expect(() => parseBinaryPlist(mutualCycle), throwsFormatException);

      // Non-string dict key (integer key)
      final nonStringKey = _buildBinaryPlist(
        encodedObjects: [
          Uint8List.fromList([0xd1, 1, 2]),
          Uint8List.fromList([0x10, 42]),
          _bplistAscii('val'),
        ],
      );
      expect(() => parseBinaryPlist(nonStringKey), throwsFormatException);

      // Exponential DAG expansion bomb (25 levels of doubling -> 2^25 nodes)
      final dagObjects = <Uint8List>[
        for (var i = 0; i < 24; i++) Uint8List.fromList([0xa2, i + 1, i + 1]),
        Uint8List.fromList([0x09]), // leaf true
      ];
      final dagBomb = _buildBinaryPlist(encodedObjects: dagObjects);
      expect(() => parseBinaryPlist(dagBomb), throwsFormatException);

      // Corrupted offset pointing into header (< 8)
      final valid = _buildBinaryPlist(
        encodedObjects: [
          Uint8List.fromList([0x09]),
        ],
        offsetIntSize: 1,
      );
      final badOffset = Uint8List.fromList(valid);
      badOffset[valid.length - 33] = 2; // inside 'bplist00' header
      expect(() => parseBinaryPlist(badOffset), throwsFormatException);
    });

    test(
      'cross-checks binary and XML plists generated by python3 plistlib',
      () {
        const script = r'''
import base64, datetime, plistlib, sys
payload = {
    "CFBundleIdentifier": "com.example.demo",
    "CFBundleShortVersionString": "2.4.1",
    "CFBundleVersion": "42",
    "MinimumOSVersion": "15.0",
    "UIRequiredDeviceCapabilities": ["arm64", "metal"],
    "BuildNumber": 42,
    "NegativeDelta": -1234567890123,
    "Scale": 2.5,
    "IsBeta": True,
    "Timestamp": datetime.datetime(2026, 6, 15, 12, 0, 0),
    "RawIcon": b"\x89PNG\r\n\x1a\n",
    "UnicodeName": "Демо アプリ 🚀",
    "Nested": {"Empty": "", "Count": 0, "Enabled": False},
}
fmt = plistlib.FMT_BINARY if sys.argv[1] == "bin" else plistlib.FMT_XML
sys.stdout.buffer.write(plistlib.dumps(payload, fmt=fmt))
''';
        for (final mode in const ['bin', 'xml']) {
          final res = Process.runSync(
            'python3',
            ['-c', script, mode],
            stdoutEncoding: null,
          );
          expect(res.exitCode, 0, reason: '${res.stderr}');
          final bytes = Uint8List.fromList(res.stdout as List<int>);
          final parsed = parsePlistBytes(bytes)! as Map<String, Object?>;

          expect(parsed['CFBundleIdentifier'], 'com.example.demo');
          expect(parsed['CFBundleShortVersionString'], '2.4.1');
          expect(parsed['CFBundleVersion'], '42');
          expect(parsed['UIRequiredDeviceCapabilities'], ['arm64', 'metal']);
          expect(parsed['BuildNumber'], 42);
          expect(parsed['NegativeDelta'], -1234567890123);
          expect(parsed['Scale'], 2.5);
          expect(parsed['IsBeta'], isTrue);
          expect(parsed['Timestamp'], DateTime.utc(2026, 6, 15, 12));
          expect(
            parsed['RawIcon'],
            Uint8List.fromList([
              0x89,
              0x50,
              0x4e,
              0x47,
              0x0d,
              0x0a,
              0x1a,
              0x0a,
            ]),
          );
          expect(parsed['UnicodeName'], 'Демо アプリ 🚀');
          expect(parsed['Nested'], {'Empty': '', 'Count': 0, 'Enabled': false});
        }
      },
      skip: hasPython3 ? false : 'python3 not installed',
    );
  });

  group('audit regressions', () {
    test('rejects bplist00 DAG amplification exceeding maxDecodedBytes', () {
      // Build a minimal bplist00 with 1 data blob of 64 bytes referenced 8
      // times from a root array (512 bytes of data amplification).
      final body = BytesBuilder(copy: false)
        // 8-byte header
        ..add(ascii.encode('bplist00'));
      final obj0Offset = body.length;
      // obj 0: 64-byte data (0x4f, 0x10, 0x40, <64 bytes>)
      body
        ..addByte(0x4f)
        ..addByte(0x10)
        ..addByte(64)
        ..add(List<int>.filled(64, 0x41));
      final obj1Offset = body.length;
      // obj 1: array of 8 references to obj 0 (0xa8, 8 × 1-byte refs)
      body
        ..addByte(0xa8)
        ..add(List<int>.filled(8, 0));
      final offsetTableOffset = body.length;
      body
        ..addByte(obj0Offset)
        ..addByte(obj1Offset);
      // 32-byte trailer: 6 unused, offsetIntSize=1, refSize=1, numObj=2, top=1,
      // offsetTableOffset
      final trailer = ByteData(32)
        ..setUint8(6, 1)
        ..setUint8(7, 1)
        ..setUint64(8, 2)
        ..setUint64(16, 1)
        ..setUint64(24, offsetTableOffset);
      body.add(trailer.buffer.asUint8List());
      final bytes = body.takeBytes();

      expect(
        parsePlistBytes(bytes, maxDecodedBytes: 1024),
        isA<List<Object?>>(),
      );
      expect(
        () => parsePlistBytes(bytes, maxDecodedBytes: 256),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('decoded byte budget'),
          ),
        ),
      );
    });

    test('sanitizes control chars in unsupported bplistXX version error', () {
      final bytes = Uint8List.fromList([
        ...ascii.encode('bplist'),
        0x1b,
        0x07,
      ]);
      expect(
        () => parsePlistBytes(bytes),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('bplist??'),
          ),
        ),
      );
    });
  });
}
