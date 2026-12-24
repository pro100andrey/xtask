import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask_ship/src/crypto.dart';

Uint8List _hexToBytes(String hex) {
  final clean = hex.replaceAll(RegExp(r'\s+'), '');
  if (clean.length.isOdd) {
    throw ArgumentError('Odd hex string length');
  }
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _bytesToHex(List<int> bytes) {
  final buf = StringBuffer();
  for (final b in bytes) {
    buf.write((b & 0xff).toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}

/// What `openssl version` says, or null where there is no `openssl`.
String? _openSslVersion() {
  try {
    final result = Process.runSync('openssl', const ['version']);
    return result.exitCode == 0 ? '${result.stdout}' : null;
  } on ProcessException {
    return null;
  }
}

void main() {
  final openSslVersion = _openSslVersion();
  final openSslAvailable = openSslVersion != null;
  // `openssl` of macOS is LibreSSL, whose `rsa` writes PKCS#1 unasked and
  // refuses the flag OpenSSL 3 needs for it.
  final libreSsl = openSslVersion?.startsWith('LibreSSL') ?? false;

  group('Fastlane match V2 against Ruby OpenSSL', () {
    const passphrase = 'fixture-passphrase';
    final dir = p.join('test', 'fixtures');

    for (final name in ['match_v2_short', 'match_v2_binary']) {
      test('decrypts the fastlane-written $name fixture', () {
        final enc = File(p.join(dir, '$name.enc')).readAsBytesSync();
        final plain = File(p.join(dir, '$name.plain')).readAsBytesSync();
        expect(FastlaneMatchV2Cipher.isV2Payload(enc), isTrue);
        expect(FastlaneMatchV2Cipher().decrypt(enc, passphrase), plain);
        expect(
          () => FastlaneMatchV2Cipher().decrypt(enc, 'wrong'),
          throwsA(isA<CryptoException>()),
        );
      });
    }

    test('writes fastlane layout: 60-char lines, 8-byte salt, no IV', () {
      final plain = Uint8List.fromList(utf8.encode('layout'));
      final sealed = FastlaneMatchV2Cipher().encrypt(plain, passphrase);
      final text = ascii.decode(sealed);
      expect(text.endsWith('\n'), isTrue);
      for (final line in text.trimRight().split('\n')) {
        expect(line.length, lessThanOrEqualTo(60));
      }
      final raw = base64.decode(text.replaceAll('\n', ''));
      expect(raw.length, 20 + 8 + 16 + plain.length);
    });

    Future<bool> hasRuby() async {
      try {
        return (await Process.run('ruby', const ['--version'])).exitCode == 0;
      } on ProcessException {
        return false;
      }
    }

    test('Ruby decrypts what we encrypt', () async {
      if (!await hasRuby()) {
        markTestSkipped('ruby not installed');
        return;
      }
      final linked = await Process.run('ruby', const [
        '-ropenssl',
        '-e',
        'puts OpenSSL::OPENSSL_LIBRARY_VERSION',
      ]);
      if ('${linked.stdout}'.startsWith('LibreSSL')) {
        markTestSkipped(
          'ruby is linked with LibreSSL, which refuses GCM `auth_data=`',
        );
        return;
      }
      final tmp = Directory.systemTemp.createTempSync('match_v2_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final plain = File(
        p.join(dir, 'match_v2_binary.plain'),
      ).readAsBytesSync();
      final encFile = File(p.join(tmp.path, 'ours.enc'))
        ..writeAsBytesSync(FastlaneMatchV2Cipher().encrypt(plain, passphrase));
      final out = p.join(tmp.path, 'out.bin');
      final r = await Process.run('ruby', [
        p.join(dir, 'match_v2_gen.rb'),
        '--decrypt',
        passphrase,
        encFile.path,
        out,
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(File(out).readAsBytesSync(), plain);
    });
  });

  group('FIPS-197 AES-256 block cipher vectors', () {
    test('matches FIPS-197 Appendix C.3 AES-256 encrypt and decrypt', () {
      final key = _hexToBytes(
        '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f',
      );
      final plaintext = _hexToBytes('00112233445566778899aabbccddeeff');
      const expectedHex = '8ea2b7ca516745bfeafc49904b496089';

      final ciphertext = aes256EncryptBlock(key, plaintext);
      expect(_bytesToHex(ciphertext), expectedHex);

      final decrypted = aes256DecryptBlock(key, ciphertext);
      expect(decrypted, plaintext);
    });

    test('matches zero-key zero-block vector (GCM H for TC 13)', () {
      final ct = aes256EncryptBlock(Uint8List(32), Uint8List(16));
      expect(_bytesToHex(ct), 'dc95c078a2408989ad48a21492842087');
      expect(aes256DecryptBlock(Uint8List(32), ct), Uint8List(16));
    });
  });

  group('NIST SP 800-38D AES-256-GCM official test vectors', () {
    test('Test Case 13: empty plaintext, empty AAD, 96-bit IV', () {
      final key = Uint8List(32);
      final iv = Uint8List(12);
      final res = aes256GcmEncrypt(
        key: key,
        iv: iv,
        plaintext: Uint8List(0),
      );
      expect(res.ciphertext, isEmpty);
      expect(_bytesToHex(res.tag), '530f8afbc74536b9a963b4f1c4cb738b');
      expect(
        aes256GcmDecrypt(
          key: key,
          iv: iv,
          ciphertext: res.ciphertext,
          tag: res.tag,
        ),
        isEmpty,
      );
    });

    test('Test Case 14: 16-byte zero plaintext, empty AAD, 96-bit IV', () {
      final key = Uint8List(32);
      final iv = Uint8List(12);
      final pt = Uint8List(16);
      final res = aes256GcmEncrypt(key: key, iv: iv, plaintext: pt);
      expect(_bytesToHex(res.ciphertext), 'cea7403d4d606b6e074ec5d3baf39d18');
      expect(_bytesToHex(res.tag), 'd0d1c8a799996bf0265b98b5d48ab919');
      expect(
        aes256GcmDecrypt(
          key: key,
          iv: iv,
          ciphertext: res.ciphertext,
          tag: res.tag,
        ),
        pt,
      );
    });

    test('Test Case 15: 64-byte plaintext, empty AAD, 96-bit IV', () {
      final key = _hexToBytes(
        'feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308',
      );
      final pt = _hexToBytes(
        'd9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72'
        '1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255',
      );
      final iv = _hexToBytes('cafebabefacedbaddecaf888');
      final res = aes256GcmEncrypt(key: key, iv: iv, plaintext: pt);
      expect(
        _bytesToHex(res.ciphertext),
        '522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa'
        '8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662898015ad',
      );
      expect(_bytesToHex(res.tag), 'b094dac5d93471bdec1a502270e3cc6c');
      expect(
        aes256GcmDecrypt(
          key: key,
          iv: iv,
          ciphertext: res.ciphertext,
          tag: res.tag,
        ),
        pt,
      );
    });

    test('Test Case 16: 60-byte plaintext, 20-byte AAD, 96-bit IV', () {
      final key = _hexToBytes(
        'feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308',
      );
      final pt = _hexToBytes(
        'd9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72'
        '1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39',
      );
      final aad = _hexToBytes('feedfacedeadbeeffeedfacedeadbeefabaddad2');
      final iv = _hexToBytes('cafebabefacedbaddecaf888');
      final res = aes256GcmEncrypt(key: key, iv: iv, plaintext: pt, aad: aad);
      expect(
        _bytesToHex(res.ciphertext),
        '522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa'
        '8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662',
      );
      expect(_bytesToHex(res.tag), '76fc6ece0f4e1768cddf8853bb2d551b');
      expect(
        aes256GcmDecrypt(
          key: key,
          iv: iv,
          ciphertext: res.ciphertext,
          tag: res.tag,
          aad: aad,
        ),
        pt,
      );
    });

    test('Test Case 17: 64-bit IV with AAD', () {
      final key = _hexToBytes(
        'feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308',
      );
      final pt = _hexToBytes(
        'd9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72'
        '1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39',
      );
      final aad = _hexToBytes('feedfacedeadbeeffeedfacedeadbeefabaddad2');
      final iv = _hexToBytes('cafebabefacedbad');
      final res = aes256GcmEncrypt(key: key, iv: iv, plaintext: pt, aad: aad);
      expect(
        _bytesToHex(res.ciphertext),
        'c3762df1ca787d32ae47c13bf19844cbaf1ae14d0b976afac52ff7d79bba9de0'
        'feb582d33934a4f0954cc2363bc73f7862ac430e64abe499f47c9b1f',
      );
      expect(_bytesToHex(res.tag), '3a337dbf46a792c45e454913fe2ea8f2');
    });

    test('Test Case 18: 480-bit IV with AAD', () {
      final key = _hexToBytes(
        'feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308',
      );
      final pt = _hexToBytes(
        'd9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72'
        '1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39',
      );
      final aad = _hexToBytes('feedfacedeadbeeffeedfacedeadbeefabaddad2');
      final iv = _hexToBytes(
        '9313225df88406e555909c5aff5269aa6a7a9538534f7da1e4c303d2a318a728'
        'c3c0c95156809539fcf0e2429a6b525416aedbf5a0de6a57a637b39b',
      );
      final res = aes256GcmEncrypt(key: key, iv: iv, plaintext: pt, aad: aad);
      expect(
        _bytesToHex(res.ciphertext),
        '5a8def2f0c9e53f1f75d7853659e2a20eeb2b22aafde6419a058ab4f6f746bf4'
        '0fc0c3b780f244452da3ebf1c5d82cdea2418997200ef82e44ae7e3f',
      );
      expect(_bytesToHex(res.tag), 'a44a8266ee1c8eb0c8b5d4cf5ae9f19a');
    });

    test('rejects tampered tag, ciphertext, or AAD', () {
      final key = _hexToBytes(
        'feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308',
      );
      final iv = _hexToBytes('cafebabefacedbaddecaf888');
      final pt = Uint8List.fromList(utf8.encode('top secret payload'));
      final aad = Uint8List.fromList(utf8.encode('header-v1'));
      final enc = aes256GcmEncrypt(key: key, iv: iv, plaintext: pt, aad: aad);

      final badTag = Uint8List.fromList(enc.tag)..[15] ^= 0x01;
      expect(
        () => aes256GcmDecrypt(
          key: key,
          iv: iv,
          ciphertext: enc.ciphertext,
          tag: badTag,
          aad: aad,
        ),
        throwsA(isA<CryptoException>()),
      );

      final badCt = Uint8List.fromList(enc.ciphertext)..[0] ^= 0x80;
      expect(
        () => aes256GcmDecrypt(
          key: key,
          iv: iv,
          ciphertext: badCt,
          tag: enc.tag,
          aad: aad,
        ),
        throwsA(isA<CryptoException>()),
      );

      final badAad = Uint8List.fromList(aad)..[0] ^= 0x01;
      expect(
        () => aes256GcmDecrypt(
          key: key,
          iv: iv,
          ciphertext: enc.ciphertext,
          tag: enc.tag,
          aad: badAad,
        ),
        throwsA(isA<CryptoException>()),
      );
    });
  });

  group('PBKDF2-HMAC-SHA256 vectors', () {
    test('matches standard PBKDF2-HMAC-SHA256 vectors', () {
      expect(
        _bytesToHex(
          pbkdf2HmacSha256(
            Uint8List.fromList(utf8.encode('password')),
            Uint8List.fromList(utf8.encode('salt')),
            iterations: 1,
            keyLength: 32,
          ),
        ),
        '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b',
      );
      expect(
        _bytesToHex(
          pbkdf2HmacSha256(
            Uint8List.fromList(utf8.encode('password')),
            Uint8List.fromList(utf8.encode('salt')),
            iterations: 2,
            keyLength: 32,
          ),
        ),
        'ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43',
      );
      expect(
        _bytesToHex(
          pbkdf2HmacSha256(
            Uint8List.fromList(utf8.encode('password')),
            Uint8List.fromList(utf8.encode('salt')),
            iterations: 4096,
            keyLength: 32,
          ),
        ),
        'c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a',
      );
      expect(
        _bytesToHex(
          pbkdf2HmacSha256(
            Uint8List.fromList(utf8.encode('passwordPASSWORDpassword')),
            Uint8List.fromList(
              utf8.encode('saltSALTsaltSALTsaltSALTsaltSALTsalt'),
            ),
            iterations: 4096,
            keyLength: 40,
          ),
        ),
        '348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1'
        'c635518c7dac47e9',
      );
    });
  });

  group('HKDF-SHA256, RFC 5869 Appendix A', () {
    Uint8List range(int from, int to) =>
        Uint8List.fromList([for (var i = from; i <= to; i++) i]);
    void check(
      Uint8List ikm,
      Uint8List salt,
      Uint8List info,
      String okm,
    ) => expect(
      _bytesToHex(
        hkdfSha256(ikm: ikm, salt: salt, info: info, length: okm.length ~/ 2),
      ),
      okm,
    );
    final ikm22 = Uint8List(22)..fillRange(0, 22, 0x0b);

    test('case 1: basic', () {
      check(
        ikm22,
        range(0x00, 0x0c),
        range(0xf0, 0xf9),
        '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf'
        '34007208d5b887185865',
      );
    });

    test('case 2: longer inputs and outputs', () {
      check(
        range(0x00, 0x4f),
        range(0x60, 0xaf),
        range(0xb0, 0xff),
        'b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c'
        '59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71'
        'cc30c58179ec3e87c14c01d5c1f3434f1d87',
      );
    });

    test('case 3: no salt and no info', () {
      check(
        ikm22,
        Uint8List(0),
        Uint8List(0),
        '8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d'
        '9d201395faa4b61a96c8',
      );
    });

    test('refuses a length HKDF cannot give', () {
      for (final length in [0, 255 * 32 + 1]) {
        expect(
          () => hkdfSha256(
            ikm: ikm22,
            salt: Uint8List(0),
            info: Uint8List(0),
            length: length,
          ),
          throwsArgumentError,
        );
      }
    });
  });

  group('VaultFormat', () {
    const passphrase = 'SUPER_SECRET_PASSPHRASE_999';
    final plaintext = Uint8List.fromList(utf8.encode('PRIVATE_KEY_MATERIAL'));
    Matcher refused(String text) => throwsA(
      isA<CryptoException>()
          .having((e) => e.message, 'message', contains(text))
          .having((e) => e.message, 'message', isNot(contains(passphrase))),
    );

    test('a file opens under the header of its vault and at its path', () {
      final format = VaultFormat(iterations: 500, random: Random(42));
      final (header, key) = format.createKey(passphrase);
      final opened = format.openKey(header, passphrase);
      for (final data in <Uint8List>[
        Uint8List(0),
        plaintext,
        Uint8List.fromList(List<int>.generate(4099, (i) => (i * 37) & 0xff)),
      ]) {
        final sealed = key.seal(data, 'apple/a.cer');
        expect(ascii.decode(sealed.sublist(0, 4)), 'XSHP');
        expect(VaultFormat.fileVersion(sealed), VaultFormat.version);
        // git takes a file without a NUL byte for text.
        expect(sealed.take(8), contains(0));
        expect(sealed.length, 54 + data.length);
        expect(opened.open(sealed, 'apple/a.cer'), data);
      }
      expect(header, contains(0));
      expect('$key', isNot(contains(passphrase)));
    });

    test('the default count is written into the header and read back', () {
      final format = VaultFormat();
      final (header, key) = format.createKey(passphrase);
      expect(header.sublist(5, 9), [0, 0x03, 0x34, 0x50]);
      final sealed = key.seal(plaintext, 'a');
      expect(
        VaultFormat().openKey(header, passphrase).open(sealed, 'a'),
        plaintext,
      );
    });

    test('two writes of one file share neither salt nor ciphertext', () {
      final (_, key) = VaultFormat(iterations: 1).createKey(passphrase);
      final first = key.seal(plaintext, 'a');
      final second = key.seal(plaintext, 'a');
      expect(first.sublist(6, 38), isNot(second.sublist(6, 38)));
      expect(first.sublist(38), isNot(second.sublist(38)));
    });

    test('a file altered or moved is refused, and the passphrase is not '
        'blamed', () {
      final (_, key) = VaultFormat(iterations: 1).createKey(passphrase);
      final sealed = key.seal(plaintext, 'apple/a.cer');
      expect(
        () => key.open(sealed, 'apple/b.cer'),
        refused('moved here from another path'),
      );
      for (final at in [6, 40, sealed.length - 1]) {
        final altered = Uint8List.fromList(sealed)..[at] ^= 0x01;
        expect(
          () => key.open(altered, 'apple/a.cer'),
          refused('passphrase is right'),
        );
      }
      expect(
        () => key.open(sealed.sublist(0, 40), 'apple/a.cer'),
        refused('not a whole file'),
      );
    });

    test('a wrong passphrase and an altered header are refused', () {
      final format = VaultFormat(iterations: 500, random: Random(7));
      final (header, _) = format.createKey(passphrase);
      expect(
        () => format.openKey(header, 'WRONG_PASSPHRASE_888'),
        refused('wrong passphrase'),
      );
      // The count, the salt and the MAC.
      for (final at in [8, 9, 40, 41, 72]) {
        final altered = Uint8List.fromList(header)..[at] ^= 0x01;
        expect(
          () => format.openKey(altered, passphrase),
          throwsA(isA<CryptoException>()),
          reason: 'byte $at',
        );
      }
    });

    test('a header of another format or size, or asking for too few or too '
        'many iterations, is refused before anything is derived', () {
      var derivations = 0;
      final format = VaultFormat(
        deriveMasterKey:
            (password, salt, {required iterations, required keyLength}) {
              derivations++;
              return Uint8List(keyLength);
            },
      );
      final (header, _) = format.createKey(passphrase);
      derivations = 0;
      Uint8List asking(int count) =>
          Uint8List.fromList(header)..buffer.asByteData().setUint32(5, count);
      for (final count in [0, 1, VaultFormat.defaultIterations - 1]) {
        expect(
          () => format.openKey(asking(count), passphrase),
          refused('$count PBKDF2 iterations'),
        );
      }
      for (final count in [VaultFormat.maxIterations + 1, 0xffffffff]) {
        expect(
          () => format.openKey(asking(count), passphrase),
          refused('$count PBKDF2 iterations'),
        );
      }
      for (final version in [1, 3]) {
        expect(
          () => format.openKey(
            Uint8List.fromList(header)..[4] = version,
            passphrase,
          ),
          refused('vault format $version'),
        );
      }
      for (final damaged in [
        Uint8List(0),
        header.sublist(0, 40),
        Uint8List.fromList([...header, 0]),
        Uint8List.fromList(header)..[0] = 0,
      ]) {
        expect(
          () => format.openKey(damaged, passphrase),
          refused('damaged'),
        );
      }
      expect(derivations, 0);
    });
  });

  group('RFC 6979 ECDSA P-256 SHA-256 official test vectors', () {
    final privateScalar = BigInt.parse(
      'C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721',
      radix: 16,
    );
    const expectedPubHex =
        '04'
        '60fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6'
        '7903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299';

    test(
      'computes exact RFC 6979 Appendix A.2.5 public key and signatures',
      () {
        final key = EcPrivateKey(privateScalar);
        expect(_bytesToHex(key.publicKeyUncompressed), expectedPubHex);
        expect(key.toString(), isNot(contains('c9afa9')));

        final sampleMsg = Uint8List.fromList(utf8.encode('sample'));
        final sampleSig = ecdsaP256SignDeterministic(privateScalar, sampleMsg);
        expect(
          _bytesToHex(sampleSig),
          'efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716'
          'f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8',
        );
        expect(
          ecdsaP256Verify(key.publicKeyUncompressed, sampleMsg, sampleSig),
          isTrue,
        );

        final testMsg = Uint8List.fromList(utf8.encode('test'));
        final testSig = ecdsaP256SignDeterministic(privateScalar, testMsg);
        expect(
          _bytesToHex(testSig),
          'f1abb023518351cd71d881567b1ea663ed3efcf6c5132b354f28d3b0b7d38367'
          '019f4113742a2b14bd25926b49c649155f267e60d3814b4c0cc84250e46f0083',
        );
        expect(
          ecdsaP256Verify(key.publicKeyUncompressed, testMsg, testSig),
          isTrue,
        );

        // DER <-> IEEE P1363 round-trip
        final derSig = ecdsaRawToDer(sampleSig);
        expect(ecdsaDerToRaw(derSig), sampleSig);

        // Tampered message / signature / off-curve public key fail verification
        final badSig = Uint8List.fromList(sampleSig)..[63] ^= 0x01;
        expect(
          ecdsaP256Verify(key.publicKeyUncompressed, sampleMsg, badSig),
          isFalse,
        );
        expect(
          ecdsaP256Verify(
            key.publicKeyUncompressed,
            Uint8List.fromList(utf8.encode('sample!')),
            sampleSig,
          ),
          isFalse,
        );
        final offCurvePub = Uint8List.fromList(key.publicKeyUncompressed)
          ..[64] ^= 0x01;
        expect(ecdsaP256Verify(offCurvePub, sampleMsg, sampleSig), isFalse);
      },
    );
  });

  group('rs256Verify key bounds', () {
    // Signatures of `openssl dgst -sha256 -sign` over this message, so each
    // one is genuine and only the key itself is left to refuse.
    final message = Uint8List.fromList(utf8.encode('rs256Verify bounds'));
    Uint8List bytesFromHex(String hex) => Uint8List.fromList([
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);

    test('refuses a genuine signature of a 2047-bit key', () {
      final modulus = BigInt.parse(
        '74b73ec8f4176f4921319c4254f8f84229d9b99d7110cfb8c61aee3ebddd966e'
        '5c7a6f8d7a88486bc1e7687a7fe7daff33602487335d490d8d3737d1f53b1e61'
        '7811fa02abe2940709e28dea69a0912f3606da3b8e5cef87469fefd667f351b8'
        '86ef51569a14d6966b75610210441fd21f4fac095d3b5815abd77484ffb5bcf7'
        '2ad12abbe6afb69d8c766c8d1b4af148d7885675e35d99bf240abad3f647d89b'
        '45a185040275dbb6529b44cbc4eb58680ab5a0574e0a5e95c077e3d77dea94e0'
        '62e546633489f07b2f29ada33c1bc5b638e1043bf533818b93c843d1990d5b33'
        '4d0ba39c604bfdffda4e75e12913b78689c7157aab9beacdfa906589498c4789',
        radix: 16,
      );
      final signature = bytesFromHex(
        '3aaf36c1b40901ddaa511629fcfc4c89c35ef3486c306ba740610c5f2fc93d3f'
        'f074de4b195e24f2e933a94ebc9e139c9db387a0714a6864d7d14dcc14a2ee04'
        'a9660653e9654c5969ca512709d24256c4e6980947717de5ec4e2bd3dfc9fa34'
        '5e1540dcb7b02634f933552288843ddc246588e332ec5042c17e21e738b86cf4'
        'aac757a7e53555c56b7e3d630f50f2d5e41652af874357e964961180500292f0'
        '4a0c1c2ca56f661fa1bc96e7ce4a58b07cd960c2bd2ab1f0c1cac1c74df1f865'
        '94749b3fe16644e710ae5f334e7508614efc159746697c4d522e22929bad1cd5'
        'c9b8829bfd7497a1b17a2e42db433c7745f2a1a2f8295c3b6eb67ad2270687d7',
      );

      expect(modulus.bitLength, 2047);
      expect(
        rs256Verify(
          modulus: modulus,
          publicExponent: BigInt.from(65537),
          message: message,
          signature: signature,
        ),
        isFalse,
      );
    });

    test('refuses an exponent not below the modulus, though the signature '
        'satisfies it', () {
      final modulus = BigInt.parse(
        'e1ad9fd7b3d3bfb04f3739820789b95518f05e38430764281cc13b416462362c'
        '4e565c8f76be35acde63209508fad66da34af761d813a3b94a9e87d595863da3'
        '544c3ea800a82d3f05b21af6ef6c6b59005d9d7b8b6d3d12e2f8dfd8db208eb9'
        'fe066e50ebcbe6dc99e13a9c516231e828804a7e8f4ae6ba4141347407c9b610'
        '9732d92026dd732987a659de554bf551e258b6645e880d2e5007335ae98b8367'
        'bbd718ae75a485d91a2e58222cdf2274eb379606a06b8605e6ab9f3d65dde2bf'
        'b91d540ebe5f71696d6f0038c964747d8492b933e4308c7e058895672efd45d1'
        '5519b0fc2cd0068d78e025cde0880df6c3d6368c22beed906bcefb876f405fd5',
        radix: 16,
      );
      final signature = bytesFromHex(
        '5224ad1807a7728733c49363cff30765f88f82db7513e3f5bbe45864b8e896d9'
        'a9075e72ace941ae80f104702f35b4c972b820b20b1cbaffb918ac5cd8207133'
        'f3529b0671b7c5ae7cf5158bd906bd956fab280bcd5f673431505fbca0dd5540'
        '664270b24e3795c83ffa1e98eda97ff0da78ef5b9eb6d56f2a772afc39036952'
        '2a746c2af15f02c3181b79014361d551a0e730da32c04c8a2cffa2be636d87fa'
        '059e0d748cc41a2825a0abd1faca40a956fa827add913c310e240dc40a73100f'
        'bc0dca3568253b118d1376b99c3e50633485471204a978a31ec4d35bbf76d7e5'
        '0638b839966881d869b0912714e0433c127514a40408b962c3e498f885261309',
      );
      // 65537 + 2(p-1)(q-1): odd, and it opens the signature as 65537 does.
      final largeExponent = BigInt.parse(
        '1c35b3faf67a77f609e6e73040f1372aa31e0bc70860ec85039827682c8c46c5'
        '89cacb91eed7c6b59bcc6412a11f5acdb4695eec3b0274772953d0fab2b0c7b4'
        '6a8987d5001505a7e0b6435edded8d6b200bb3af716da7a25c5f1bfb1b6411d7'
        '3fc0cdca1d797cdb933c27538a2c463d0510094fd1e95cd74828268e80f936c1'
        'd6bedae3ef17309110ca40c7569f95c0f8cd343bb1228028b89d7c40f762b554'
        'f358748f7b4896445fbd445e8ee9191e5154229aad583dc34a685e0578a4e289'
        '4bf5cce94193fd45b8ad376cedbb6b85cc7ed0f5922253120ca00f970e80bb06'
        '36031b88fb53053a7d3c7489df0896b3fe78e74bc6b3581785aaaf77b88341dc'
        '1',
        radix: 16,
      );

      bool verify(BigInt exponent) => rs256Verify(
        modulus: modulus,
        publicExponent: exponent,
        message: message,
        signature: signature,
      );
      expect(verify(BigInt.from(65537)), isTrue);
      expect(verify(largeExponent), isFalse);
    });
  });

  group('ASN.1 DER / PEM strictness & JWT building', () {
    test('rejects malformed DER encodings and mismatched JWT alg', () {
      // Indefinite length
      expect(
        () => parseDer(Uint8List.fromList(const [0x30, 0x80, 0x00, 0x00])),
        throwsA(isA<CryptoException>()),
      );
      // Non-minimal long-form length (< 128)
      expect(
        () => parseDer(Uint8List.fromList(const [0x02, 0x81, 0x01, 0x05])),
        throwsA(isA<CryptoException>()),
      );
      // Trailing bytes
      expect(
        () => parseDer(Uint8List.fromList(const [0x02, 0x01, 0x05, 0x00])),
        throwsA(isA<CryptoException>()),
      );
      // Non-minimal INTEGER leading zero
      expect(
        () => derElementToBigInt(
          parseDer(Uint8List.fromList(const [0x02, 0x02, 0x00, 0x05])),
        ),
        throwsA(isA<CryptoException>()),
      );
      // Missing PEM
      expect(
        () => decodePem('not a pem'),
        throwsA(isA<CryptoException>()),
      );

      final ecSigner = Es256JwtSigner(EcPrivateKey(BigInt.from(42)));
      expect(
        () => buildJwt(
          header: const {'alg': 'RS256'},
          payload: const {'sub': '123'},
          signer: ecSigner,
        ),
        throwsArgumentError,
      );

      final jwt = buildJwt(
        header: const {'kid': 'KEY123', 'typ': 'JWT'},
        payload: const {'iss': 'issuer', 'exp': 1700000000},
        signer: ecSigner,
      );
      final parts = jwt.split('.');
      expect(parts.length, 3);
      expect(jwt.contains('='), isFalse);
      final decodedHeader =
          jsonDecode(utf8.decode(base64UrlDecode(parts[0])))
              as Map<String, Object?>;
      expect(decodedHeader['alg'], 'ES256');
      expect(decodedHeader['kid'], 'KEY123');
      final rawSig = base64UrlDecode(parts[2]);
      expect(rawSig.length, 64);
      expect(
        ecdsaP256Verify(
          ecSigner.privateKey.publicKeyUncompressed,
          Uint8List.fromList(utf8.encode('${parts[0]}.${parts[1]}')),
          rawSig,
        ),
        isTrue,
      );

      // DER integer encoding edge cases (MSB sign-bit padding)
      for (final n in <BigInt>[
        BigInt.zero,
        BigInt.from(127),
        BigInt.from(128),
        BigInt.from(255),
        BigInt.from(256),
      ]) {
        final encoded = derEncodeInteger(n);
        expect(derElementToBigInt(parseDer(encoded)), n);
      }

      // Multi-byte OID first arc: 2.999.1 -> 2*40+999 = 1079 = 0x88 0x37
      final oidElem = parseDer(
        Uint8List.fromList(const [0x06, 0x03, 0x88, 0x37, 0x01]),
      );
      expect(derElementToOid(oidElem), '2.999.1');

      // ECDSA DER <-> raw round-trip with small (< 32-byte) r and s values
      final smallRaw = Uint8List(64);
      smallRaw[31] = 0x07;
      smallRaw[63] = 0x80;
      expect(ecdsaDerToRaw(ecdsaRawToDer(smallRaw)), smallRaw);

      // P-256 scalar range checks
      expect(() => EcPrivateKey(BigInt.zero), throwsA(isA<CryptoException>()));
      expect(
        () => EcPrivateKey(BigInt.from(-1)),
        throwsA(isA<CryptoException>()),
      );
      expect(
        () => EcPrivateKey(
          BigInt.parse(
            'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
            radix: 16,
          ),
        ),
        throwsA(isA<CryptoException>()),
      );

      // FastlaneMatchCipher base64Armor wraps at 64 chars with '\n' and
      // supports const FastlaneMatchCipher.legacyV1().
      final armored = FastlaneMatchCipher(
        iterations: 200,
        base64Armor: true,
        random: Random(11),
      );
      final pt = Uint8List.fromList(utf8.encode('match cert payload ' * 10));
      final b64Cipher = armored.encrypt(pt, 'pass');
      final armoredText = ascii.decode(b64Cipher);
      expect(armoredText, startsWith('U2FsdGVkX1'));
      expect(armoredText, endsWith('\n'));
      for (final line in armoredText.trimRight().split('\n')) {
        expect(line.length, lessThanOrEqualTo(64));
      }
      expect(armored.decrypt(b64Cipher, 'pass'), pt);
      expect(
        () => FastlaneMatchCipher(
          iterations: 200,
          acceptBase64: false,
        ).decrypt(b64Cipher, 'pass'),
        throwsA(isA<CryptoException>()),
      );

      const legacyV1 = FastlaneMatchCipher.legacyV1();
      expect(legacyV1.kdf, FastlaneMatchKdf.evpBytesToKeyMd5);
      expect(legacyV1.base64Armor, isTrue);
      final v1Enc = legacyV1.encrypt(pt, 'pass');
      expect(ascii.decode(v1Enc), startsWith('U2FsdGVkX1'));
      expect(legacyV1.decrypt(v1Enc, 'pass'), pt);

      // FastlaneMatchV2Cipher (AES-256-GCM + PBKDF2-HMAC-SHA256)
      final v2Cipher = FastlaneMatchV2Cipher(
        iterations: 500,
        random: Random(5),
      );
      for (final payload in <Uint8List>[
        Uint8List(0),
        Uint8List.fromList(utf8.encode('v2-short')),
        pt,
      ]) {
        final sealed = v2Cipher.encrypt(payload, 'v2-passphrase');
        // fastlane stores the whole payload as Base64, so the prefix is not
        // visible in the file text.
        expect(
          ascii.decode(sealed),
          startsWith('bWF0Y2hfZW5jcnlwdGVkX3YyX1'),
        );
        expect(FastlaneMatchV2Cipher.isV2Payload(sealed), isTrue);
        expect(v2Cipher.decrypt(sealed, 'v2-passphrase'), payload);
      }

      // Raw binary V2 and whole-payload Base64 V2 also round-trip.
      final v2RawCipher = FastlaneMatchV2Cipher(
        iterations: 500,
        base64Armor: false,
        random: Random(6),
      );
      final rawSealed = v2RawCipher.encrypt(pt, 'v2-passphrase');
      expect(FastlaneMatchV2Cipher.isV2Payload(rawSealed), isTrue);
      expect(v2RawCipher.decrypt(rawSealed, 'v2-passphrase'), pt);
      expect(v2Cipher.decrypt(rawSealed, 'v2-passphrase'), pt);

      final wholeB64 = Uint8List.fromList(
        ascii.encode(base64.encode(rawSealed)),
      );
      expect(FastlaneMatchV2Cipher.isV2Payload(wholeB64), isTrue);
      expect(v2Cipher.decrypt(wholeB64, 'v2-passphrase'), pt);
      expect(
        ascii.decode(rawSealed.sublist(0, 20)),
        FastlaneMatchV2Cipher.prefix,
      );

      // Tampering and wrong passphrase fail cleanly without leaking secrets.
      final v2Sample = v2Cipher.encrypt(pt, 'SUPER_V2_SECRET');
      try {
        v2Cipher.decrypt(v2Sample, 'WRONG_V2_SECRET');
        fail('expected CryptoException');
      } on CryptoException catch (e) {
        expect(e.message, isNot(contains('SUPER_V2_SECRET')));
        expect(e.message, isNot(contains('WRONG_V2_SECRET')));
      }
      final tamperedRaw = Uint8List.fromList(rawSealed)
        ..[rawSealed.length - 1] ^= 0x01;
      expect(
        () => v2RawCipher.decrypt(tamperedRaw, 'v2-passphrase'),
        throwsA(isA<CryptoException>()),
      );
      expect(
        () => v2Cipher.decrypt(
          Uint8List.fromList(utf8.encode('not-v2-payload')),
          'pass',
        ),
        throwsA(isA<CryptoException>()),
      );
      expect(
        () => FastlaneMatchV2Cipher(iterations: 0),
        throwsArgumentError,
      );

      // VaultFormat iteration constructor bounds
      for (final count in [0, -5, VaultFormat.maxIterations + 1]) {
        expect(() => VaultFormat(iterations: count), throwsArgumentError);
      }

      // rs256Verify returns false instead of throwing on invalid modulus/exp
      final dummySig = Uint8List(256);
      final dummyMsg = Uint8List.fromList(utf8.encode('hello'));
      expect(
        rs256Verify(
          modulus: -(BigInt.one << 2048),
          publicExponent: BigInt.from(65537),
          message: dummyMsg,
          signature: dummySig,
        ),
        isFalse,
      );
      expect(
        rs256Verify(
          modulus: BigInt.one << 2048,
          publicExponent: BigInt.from(65537),
          message: dummyMsg,
          signature: dummySig,
        ),
        isFalse,
      );
      expect(
        rs256Verify(
          modulus: (BigInt.one << 2048) + BigInt.one,
          publicExponent: BigInt.two,
          message: dummyMsg,
          signature: dummySig,
        ),
        isFalse,
      );

      // RsaPrivateKey rejects even, negative, partial CRT, or invalid CRT
      expect(
        () => RsaPrivateKey(
          modulus: BigInt.one << 2048,
          publicExponent: BigInt.from(65537),
          privateExponent: BigInt.from(5),
        ),
        throwsA(isA<CryptoException>()),
      );
      expect(
        () => RsaPrivateKey(
          modulus: -(BigInt.one << 2048) - BigInt.one,
          publicExponent: BigInt.from(65537),
          privateExponent: BigInt.from(5),
        ),
        throwsA(isA<CryptoException>()),
      );
      final oddMod = (BigInt.one << 2048) + BigInt.one;
      expect(
        () => RsaPrivateKey(
          modulus: (BigInt.one << 1024) + BigInt.one,
          publicExponent: BigInt.from(65537),
          privateExponent: BigInt.from(5),
        ),
        throwsA(isA<CryptoException>()),
      );
      expect(
        () => RsaPrivateKey(
          modulus: oddMod,
          publicExponent: oddMod + BigInt.from(2),
          privateExponent: BigInt.from(5),
        ),
        throwsA(isA<CryptoException>()),
      );
      expect(
        () => RsaPrivateKey(
          modulus: oddMod,
          publicExponent: BigInt.from(65537),
          privateExponent: BigInt.from(5),
          prime1: BigInt.from(3),
        ),
        throwsA(isA<CryptoException>()),
      );
      expect(
        () => RsaPrivateKey(
          modulus: oddMod,
          publicExponent: BigInt.from(65537),
          privateExponent: BigInt.from(5),
          prime1: BigInt.from(3),
          prime2: BigInt.from(5),
          exponent1: BigInt.from(1),
          exponent2: BigInt.from(1),
          coefficient: BigInt.from(2),
        ),
        throwsA(isA<CryptoException>()),
      );

      // PKCS#8 strict AlgorithmIdentifier validation (RSA non-empty NULL,
      // RSA extra param, EC extra param)
      final rsaOid = derEncodeTag(
        0x06,
        const <int>[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01],
      );
      final nonEmptyNull = derEncodeTag(0x05, const <int>[0x00]);
      final validNull = derEncodeTag(0x05, const <int>[]);
      final dummyOctets = derEncodeTag(0x04, const <int>[0x30, 0x00]);
      final rsaNonEmptyNullPkcs8 = derEncodeSequence(<Uint8List>[
        derEncodeInteger(BigInt.zero),
        derEncodeSequence(<Uint8List>[rsaOid, nonEmptyNull]),
        dummyOctets,
      ]);
      expect(
        () => RsaPrivateKey.fromPkcs8Der(rsaNonEmptyNullPkcs8),
        throwsA(isA<CryptoException>()),
      );
      final rsaExtraAlgParamPkcs8 = derEncodeSequence(<Uint8List>[
        derEncodeInteger(BigInt.zero),
        derEncodeSequence(<Uint8List>[rsaOid, validNull, validNull]),
        dummyOctets,
      ]);
      expect(
        () => RsaPrivateKey.fromPkcs8Der(rsaExtraAlgParamPkcs8),
        throwsA(isA<CryptoException>()),
      );

      final ecOid = derEncodeTag(
        0x06,
        const <int>[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01],
      );
      final p256Oid = derEncodeTag(
        0x06,
        const <int>[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07],
      );
      final ecExtraAlgParamPkcs8 = derEncodeSequence(<Uint8List>[
        derEncodeInteger(BigInt.zero),
        derEncodeSequence(<Uint8List>[ecOid, p256Oid, validNull]),
        dummyOctets,
      ]);
      expect(
        () => EcPrivateKey.fromPkcs8Der(ecExtraAlgParamPkcs8),
        throwsA(isA<CryptoException>()),
      );

      // Strict EC SEC1 / PEM curve & context-tag validation
      final scalarBytes = Uint8List(32)..[31] = 7;
      final sec1NoCurve = derEncodeSequence(<Uint8List>[
        derEncodeInteger(BigInt.one),
        derEncodeTag(0x04, scalarBytes),
      ]);
      final sec1NoCurvePem =
          '-----BEGIN EC PRIVATE KEY-----\n'
          '${base64.encode(sec1NoCurve)}\n'
          '-----END EC PRIVATE KEY-----\n';
      // SEC1 PEM without EC PARAMETERS and without [0] OID must be rejected!
      expect(
        () => EcPrivateKey.fromPem(sec1NoCurvePem),
        throwsA(isA<CryptoException>()),
      );
      // Non-OID EC PARAMETERS (SEQUENCE) must be rejected.
      final nonOidParamPem =
          '-----BEGIN EC PARAMETERS-----\n'
          '${base64.encode(derEncodeSequence(const []))}\n'
          '-----END EC PARAMETERS-----\n'
          '$sec1NoCurvePem';
      expect(
        () => EcPrivateKey.fromPem(nonOidParamPem),
        throwsA(isA<CryptoException>()),
      );
      // A curve spelled out in place of its name, in each place a key has one.
      final spelledOut = derEncodeSequence(<Uint8List>[
        derEncodeInteger(BigInt.one),
      ]);
      for (final read in <void Function()>[
        () => EcPrivateKey.fromPkcs8Der(
          derEncodeSequence(<Uint8List>[
            derEncodeInteger(BigInt.zero),
            derEncodeSequence(<Uint8List>[ecOid, spelledOut]),
            dummyOctets,
          ]),
        ),
        () => EcPrivateKey.fromSec1Der(
          derEncodeSequence(<Uint8List>[
            derEncodeInteger(BigInt.one),
            derEncodeTag(0x04, scalarBytes),
            derEncodeTag(0xa0, spelledOut),
          ]),
        ),
        () => EcPrivateKey.fromPem(
          '-----BEGIN EC PARAMETERS-----\n'
          '${base64.encode(spelledOut)}\n'
          '-----END EC PARAMETERS-----\n'
          '$sec1NoCurvePem',
        ),
      ]) {
        expect(
          read,
          throwsA(
            isA<CryptoException>().having(
              (e) => e.message,
              'message',
              'the EC key spells its curve out instead of naming P-256, which '
                  'the `.p8` Apple gives does not do: use that file as it was '
                  'downloaded',
            ),
          ),
        );
      }
      // Duplicate EC PARAMETERS blocks must be rejected.
      final dupParamPem =
          '-----BEGIN EC PARAMETERS-----\n'
          '${base64.encode(p256Oid)}\n'
          '-----END EC PARAMETERS-----\n'
          '-----BEGIN EC PARAMETERS-----\n'
          '${base64.encode(p256Oid)}\n'
          '-----END EC PARAMETERS-----\n'
          '$sec1NoCurvePem';
      expect(
        () => EcPrivateKey.fromPem(dupParamPem),
        throwsA(isA<CryptoException>()),
      );
      // Duplicate [0] curve OID tag in SEC1 DER must be rejected.
      final dupCurveTagSec1 = derEncodeSequence(<Uint8List>[
        derEncodeInteger(BigInt.one),
        derEncodeTag(0x04, scalarBytes),
        derEncodeTag(0xa0, p256Oid),
        derEncodeTag(0xa0, p256Oid),
      ]);
      expect(
        () => EcPrivateKey.fromSec1Der(dupCurveTagSec1),
        throwsA(isA<CryptoException>()),
      );
      // Unknown [2] context tag in SEC1 DER must be rejected.
      final unknownTagSec1 = derEncodeSequence(<Uint8List>[
        derEncodeInteger(BigInt.one),
        derEncodeTag(0x04, scalarBytes),
        derEncodeTag(0xa0, p256Oid),
        derEncodeTag(0xa2, const <int>[0x05, 0x00]),
      ]);
      expect(
        () => EcPrivateKey.fromSec1Der(unknownTagSec1),
        throwsA(isA<CryptoException>()),
      );
    });
  });

  group('PKCS#8 envelope', () {
    Uint8List tlv(int tag, List<int> content) => derEncodeTag(tag, content);
    Uint8List seq(List<Uint8List> items) => derEncodeSequence(items);

    // OID contents: rsaEncryption, id-ecPublicKey, prime256v1, secp384r1.
    final rsaOid = tlv(0x06, _hexToBytes('2a864886f70d010101'));
    final ecOid = tlv(0x06, _hexToBytes('2a8648ce3d0201'));
    final p256Oid = tlv(0x06, _hexToBytes('2a8648ce3d030107'));
    final p384Oid = tlv(0x06, _hexToBytes('2b81040022'));
    final nul = tlv(0x05, const []);
    final version = tlv(0x02, const [0]);
    // A key body that is empty, so that an accepted envelope is told apart by
    // the refusal of the key inside it.
    final body = tlv(0x04, const []);
    const pastEnvelope = 'Unexpected end of ASN.1 DER input';

    Matcher refuses(String message) => throwsA(
      isA<CryptoException>().having((e) => e.message, 'message', message),
    );

    final readers = <String, (void Function(Uint8List), Uint8List, String)>{
      'RSA': (
        RsaPrivateKey.fromPkcs8Der,
        seq([rsaOid, nul]),
        'Expected ASN.1 SEQUENCE for PKCS#8 key',
      ),
      'EC': (
        EcPrivateKey.fromPkcs8Der,
        seq([ecOid, p256Oid]),
        'Expected ASN.1 SEQUENCE for PKCS#8 EC key',
      ),
    };

    for (final MapEntry(key: name, value: (read, algorithm, notSequence))
        in readers.entries) {
      test('the $name reader refuses a malformed envelope', () {
        final whole = seq([version, algorithm, body]);
        final cases = <(String, Uint8List, String)>[
          ('no bytes', Uint8List(0), pastEnvelope),
          (
            'trailing bytes',
            Uint8List.fromList([...whole, 0]),
            'Trailing bytes after ASN.1 DER element',
          ),
          ('not a SEQUENCE', body, notSequence),
          (
            'a truncated field',
            tlv(0x30, const [0x02]),
            'Truncated ASN.1 DER length',
          ),
          (
            'two fields',
            seq([version, algorithm]),
            'Incomplete PKCS#8 PrivateKeyInfo',
          ),
          (
            'a version that is no INTEGER',
            seq([nul, algorithm, body]),
            'Expected ASN.1 DER INTEGER',
          ),
          (
            'an empty version',
            seq([tlv(0x02, const []), algorithm, body]),
            'Expected ASN.1 DER INTEGER',
          ),
          (
            'a negative version',
            seq([
              tlv(0x02, const [0x80]),
              algorithm,
              body,
            ]),
            'Unexpected negative ASN.1 DER INTEGER',
          ),
          (
            'a padded version',
            seq([
              tlv(0x02, const [0, 0]),
              algorithm,
              body,
            ]),
            'Non-minimal ASN.1 DER INTEGER padding',
          ),
          (
            'version 1',
            seq([
              tlv(0x02, const [1]),
              algorithm,
              body,
            ]),
            'Unsupported PKCS#8 version',
          ),
          (
            'an algorithm that is no SEQUENCE',
            seq([version, nul, body]),
            'Expected AlgorithmIdentifier SEQUENCE',
          ),
          (
            'a truncated algorithm field',
            seq([
              version,
              tlv(0x30, const [0x06]),
              body,
            ]),
            'Truncated ASN.1 DER length',
          ),
          (
            'a key body that is no OCTET STRING',
            seq([version, algorithm, nul]),
            'Expected OCTET STRING for PKCS#8 key body',
          ),
          ('an empty key body', whole, pastEnvelope),
        ];
        for (final (what, der, message) in cases) {
          expect(() => read(der), refuses(message), reason: what);
        }
      });
    }

    // The key body is wrong as well in each case: the algorithm is refused
    // first.
    test('the RSA reader refuses another AlgorithmIdentifier', () {
      const params = 'Unexpected RSA AlgorithmIdentifier params';
      final cases = <(List<Uint8List>, String)>[
        ([], 'Empty PKCS#8 AlgorithmIdentifier'),
        ([nul], 'Expected ASN.1 DER OBJECT IDENTIFIER'),
        ([ecOid, p256Oid], 'PKCS#8 key is not an RSA key'),
        ([rsaOid, nul, nul], params),
        ([rsaOid, body], params),
        (
          [
            rsaOid,
            tlv(0x05, const [0]),
          ],
          params,
        ),
      ];
      for (final (fields, message) in cases) {
        expect(
          () => RsaPrivateKey.fromPkcs8Der(seq([version, seq(fields), nul])),
          refuses(message),
        );
      }
      // The NULL parameter may be left out.
      expect(
        () => RsaPrivateKey.fromPkcs8Der(
          seq([
            version,
            seq([rsaOid]),
            body,
          ]),
        ),
        refuses(pastEnvelope),
      );
    });

    test('the EC reader refuses another AlgorithmIdentifier', () {
      const count = 'Invalid EC AlgorithmIdentifier';
      const notOid = 'Expected ASN.1 DER OBJECT IDENTIFIER';
      final cases = <(List<Uint8List>, String)>[
        ([], count),
        ([ecOid], count),
        ([ecOid, p256Oid, nul], count),
        ([nul, p256Oid], notOid),
        ([rsaOid, nul], 'PKCS#8 key is not an EC key'),
        ([ecOid, nul], notOid),
        (
          [ecOid, p384Oid],
          'Unsupported EC curve; only NIST P-256 (prime256v1) is supported',
        ),
      ];
      for (final (fields, message) in cases) {
        expect(
          () => EcPrivateKey.fromPkcs8Der(seq([version, seq(fields), nul])),
          refuses(message),
        );
      }
    });
  });

  group('generateSecurePassword', () {
    test(
      'generates URL-safe alphanumeric passwords free of metacharacters',
      () {
        final pw1 = generateSecurePassword();
        final pw2 = generateSecurePassword();
        expect(pw1.length, 32);
        expect(pw2.length, 32);
        expect(pw1, isNot(equals(pw2)));
        expect(RegExp(r'^[A-Za-z0-9]+$').hasMatch(pw1), isTrue);
        expect(generateSecurePassword(length: 64).length, 64);
        expect(() => generateSecurePassword(length: 0), throwsArgumentError);
      },
    );
  });

  group(
    'OpenSSL CLI cross-checks',
    () {
      late Directory tmp;

      setUp(() {
        tmp = Directory.systemTemp.createTempSync('xtask_ship_crypto_');
        addTearDown(() => tmp.deleteSync(recursive: true));
      });

      test('RS256 JWT signed in Dart verifies with openssl dgst (PKCS#8 & '
          'PKCS#1)', () {
        final pkcs8Path = p.join(tmp.path, 'rsa_pkcs8.pem');
        final pkcs1Path = p.join(tmp.path, 'rsa_pkcs1.pem');
        final pubPath = p.join(tmp.path, 'rsa_pub.pem');

        expect(
          Process.runSync('openssl', [
            'genpkey',
            '-algorithm',
            'RSA',
            '-pkeyopt',
            'rsa_keygen_bits:2048',
            '-out',
            pkcs8Path,
          ]).exitCode,
          0,
        );
        expect(
          Process.runSync('openssl', [
            'rsa',
            '-in',
            pkcs8Path,
            if (!libreSsl) '-traditional',
            '-out',
            pkcs1Path,
          ]).exitCode,
          0,
        );
        expect(
          File(pkcs1Path).readAsStringSync(),
          startsWith('-----BEGIN RSA PRIVATE KEY-----'),
        );
        expect(
          Process.runSync('openssl', [
            'pkey',
            '-in',
            pkcs8Path,
            '-pubout',
            '-out',
            pubPath,
          ]).exitCode,
          0,
        );

        for (final keyPath in <String>[pkcs8Path, pkcs1Path]) {
          final pem = File(keyPath).readAsStringSync();
          final signer = Rs256JwtSigner.fromPem(pem);
          expect(signer.privateKey.toString(), 'RsaPrivateKey(bits: 2048)');

          final jwt = buildJwt(
            header: const {'alg': 'RS256', 'typ': 'JWT'},
            payload: const {
              'iss': 'svc@project.iam.gserviceaccount.com',
              'scope': 'https://www.googleapis.com/auth/androidpublisher',
              'aud': 'https://oauth2.googleapis.com/token',
              'iat': 1700000000,
              'exp': 1700003600,
            },
            signer: signer,
          );
          final parts = jwt.split('.');
          final signingInput = '${parts[0]}.${parts[1]}';
          final sigBytes = base64UrlDecode(parts[2]);

          // Self-verify in Dart & compare CRT vs non-CRT path
          final nonCrtSigner = Rs256JwtSigner(
            RsaPrivateKey(
              modulus: signer.privateKey.modulus,
              publicExponent: signer.privateKey.publicExponent,
              privateExponent: signer.privateKey.privateExponent,
            ),
          );
          expect(
            nonCrtSigner.sign(Uint8List.fromList(utf8.encode(signingInput))),
            sigBytes,
          );
          expect(
            rs256Verify(
              modulus: signer.privateKey.modulus,
              publicExponent: signer.privateKey.publicExponent,
              message: Uint8List.fromList(utf8.encode(signingInput)),
              signature: sigBytes,
            ),
            isTrue,
          );

          // Cross-verify with OpenSSL
          final dataFile = File(p.join(tmp.path, 'rs256_data.txt'))
            ..writeAsStringSync(signingInput);
          final sigFile = File(p.join(tmp.path, 'rs256_sig.bin'))
            ..writeAsBytesSync(sigBytes);
          final verify = Process.runSync('openssl', [
            'dgst',
            '-sha256',
            '-verify',
            pubPath,
            '-signature',
            sigFile.path,
            dataFile.path,
          ]);
          expect(
            verify.exitCode,
            0,
            reason: '${verify.stdout} ${verify.stderr}',
          );
        }
      });

      test('ES256 JWT signed in Dart verifies with openssl dgst (PKCS#8 .p8 & '
          'SEC1)', () {
        final pkcs8Path = p.join(tmp.path, 'AuthKey.p8');
        final sec1Path = p.join(tmp.path, 'ec_sec1.pem');
        final pubPath = p.join(tmp.path, 'ec_pub.pem');

        // Apple's `.p8` names its curve; LibreSSL spells the parameters out
        // unless told to do the same.
        expect(
          Process.runSync('openssl', [
            'genpkey',
            '-algorithm',
            'EC',
            '-pkeyopt',
            'ec_paramgen_curve:prime256v1',
            '-pkeyopt',
            'ec_param_enc:named_curve',
            '-out',
            pkcs8Path,
          ]).exitCode,
          0,
        );
        expect(
          Process.runSync('openssl', [
            'ec',
            '-in',
            pkcs8Path,
            '-out',
            sec1Path,
          ]).exitCode,
          0,
        );
        expect(
          Process.runSync('openssl', [
            'pkey',
            '-in',
            pkcs8Path,
            '-pubout',
            '-out',
            pubPath,
          ]).exitCode,
          0,
        );

        String? firstJwt;
        for (final keyPath in <String>[pkcs8Path, sec1Path]) {
          final pem = File(keyPath).readAsStringSync();
          final signer = Es256JwtSigner.fromPem(pem);
          final jwt = buildJwt(
            header: const {'alg': 'ES256', 'kid': 'AB12CD34EF', 'typ': 'JWT'},
            payload: const {
              'iss': '69a6de70-0000-47e3-e053-5b8c7c11a4d1',
              'iat': 1700000000,
              'exp': 1700001200,
              'aud': 'appstoreconnect-v1',
            },
            signer: signer,
          );
          // RFC 6979 determinism: PKCS#8 and SEC1 produce identical JWT.
          firstJwt ??= jwt;
          expect(jwt, firstJwt);

          final parts = jwt.split('.');
          final signingInput = '${parts[0]}.${parts[1]}';
          final rawSig = base64UrlDecode(parts[2]);
          expect(rawSig.length, 64);

          final derSig = ecdsaRawToDer(rawSig);
          final dataFile = File(p.join(tmp.path, 'es256_data.txt'))
            ..writeAsStringSync(signingInput);
          final sigFile = File(p.join(tmp.path, 'es256_sig.der'))
            ..writeAsBytesSync(derSig);
          final verify = Process.runSync('openssl', [
            'dgst',
            '-sha256',
            '-verify',
            pubPath,
            '-signature',
            sigFile.path,
            dataFile.path,
          ]);
          expect(
            verify.exitCode,
            0,
            reason: '${verify.stdout} ${verify.stderr}',
          );
        }

        // Multi-block PEM from `openssl ecparam -name prime256v1 -genkey`
        final ecParamPath = p.join(tmp.path, 'ec_param_genkey.pem');
        final ecParamPub = p.join(tmp.path, 'ec_param_pub.pem');
        expect(
          Process.runSync('openssl', [
            'ecparam',
            '-name',
            'prime256v1',
            '-genkey',
            '-out',
            ecParamPath,
          ]).exitCode,
          0,
        );
        expect(
          Process.runSync('openssl', [
            'pkey',
            '-in',
            ecParamPath,
            '-pubout',
            '-out',
            ecParamPub,
          ]).exitCode,
          0,
        );
        final ecParamSigner = Es256JwtSigner.fromPem(
          File(ecParamPath).readAsStringSync(),
        );
        final ecParamMsg = Uint8List.fromList(utf8.encode('ecparam-test'));
        final ecParamSig = ecParamSigner.sign(ecParamMsg);
        expect(
          ecdsaP256Verify(
            ecParamSigner.privateKey.publicKeyUncompressed,
            ecParamMsg,
            ecParamSig,
          ),
          isTrue,
        );

        // Unsupported curve (P-384) must be rejected cleanly.
        final p384Path = p.join(tmp.path, 'p384.pem');
        expect(
          Process.runSync('openssl', [
            'genpkey',
            '-algorithm',
            'EC',
            '-pkeyopt',
            'ec_paramgen_curve:secp384r1',
            '-pkeyopt',
            'ec_param_enc:named_curve',
            '-out',
            p384Path,
          ]).exitCode,
          0,
        );
        expect(
          () => Es256JwtSigner.fromPem(File(p384Path).readAsStringSync()),
          throwsA(
            isA<CryptoException>().having(
              (e) => e.message,
              'message',
              contains('Unsupported EC curve'),
            ),
          ),
        );
      });

      test('FastlaneMatchCipher interoperates bidirectionally with openssl enc '
          '(-pbkdf2, base64, and legacy -md md5/sha256)', () {
        const passphrase = 'match-git-passphrase-2026';
        final plaintext = Uint8List.fromList(
          utf8.encode(
            '-----BEGIN CERTIFICATE-----\n'
            'DEMO_CERT_DATA\n'
            '-----END CERTIFICATE-----\n',
          ),
        );
        final plainFile = File(p.join(tmp.path, 'plain.bin'))
          ..writeAsBytesSync(plaintext);

        // 1. OpenSSL PBKDF2 -> Dart decrypt (raw binary)
        final osslPbkdf2File = File(p.join(tmp.path, 'ossl_pbkdf2.enc'));
        expect(
          Process.runSync('openssl', [
            'enc',
            '-aes-256-cbc',
            '-pbkdf2',
            '-pass',
            'pass:$passphrase',
            '-in',
            plainFile.path,
            '-out',
            osslPbkdf2File.path,
          ]).exitCode,
          0,
        );
        final matchCipher = FastlaneMatchCipher();
        expect(
          matchCipher.decrypt(osslPbkdf2File.readAsBytesSync(), passphrase),
          plaintext,
        );

        // 2. Dart encrypt -> OpenSSL PBKDF2 decrypt
        final dartEncFile = File(p.join(tmp.path, 'dart_pbkdf2.enc'))
          ..writeAsBytesSync(matchCipher.encrypt(plaintext, passphrase));
        final osslDecFile = File(p.join(tmp.path, 'ossl_dec.bin'));
        final decRes = Process.runSync('openssl', [
          'enc',
          '-d',
          '-aes-256-cbc',
          '-pbkdf2',
          '-pass',
          'pass:$passphrase',
          '-in',
          dartEncFile.path,
          '-out',
          osslDecFile.path,
        ]);
        expect(decRes.exitCode, 0, reason: '${decRes.stderr}');
        expect(osslDecFile.readAsBytesSync(), plaintext);

        // 3. OpenSSL PBKDF2 base64-armored (fastlane match layout) -> Dart
        final osslB64File = File(p.join(tmp.path, 'ossl_pbkdf2.b64'));
        expect(
          Process.runSync('openssl', [
            'enc',
            '-aes-256-cbc',
            '-pbkdf2',
            '-base64',
            '-pass',
            'pass:$passphrase',
            '-in',
            plainFile.path,
            '-out',
            osslB64File.path,
          ]).exitCode,
          0,
        );
        expect(
          matchCipher.decrypt(osslB64File.readAsBytesSync(), passphrase),
          plaintext,
        );

        // 3b. Dart base64Armor -> OpenSSL PBKDF2 -base64 decrypt (multi-line
        // >= 32 bytes payload so 64-col wrapping is verified by openssl).
        final longPlaintext = Uint8List.fromList(
          utf8.encode(
            '-----BEGIN CERTIFICATE-----\n'
            '${'MULTILINE_OPENSSL_BASE64_TEST_BLOCK_' * 5}\n'
            '-----END CERTIFICATE-----\n',
          ),
        );
        final dartB64File = File(p.join(tmp.path, 'dart_pbkdf2.b64'))
          ..writeAsBytesSync(
            FastlaneMatchCipher(
              base64Armor: true,
            ).encrypt(longPlaintext, passphrase),
          );
        final osslB64DecFile = File(p.join(tmp.path, 'ossl_b64_dec.bin'));
        final b64DecRes = Process.runSync('openssl', [
          'enc',
          '-d',
          '-aes-256-cbc',
          '-pbkdf2',
          '-base64',
          '-pass',
          'pass:$passphrase',
          '-in',
          dartB64File.path,
          '-out',
          osslB64DecFile.path,
        ]);
        expect(b64DecRes.exitCode, 0, reason: '${b64DecRes.stderr}');
        expect(osslB64DecFile.readAsBytesSync(), longPlaintext);

        // 3c. const FastlaneMatchCipher.legacyV1() -> OpenSSL -md md5 -base64
        final dartV1File = File(p.join(tmp.path, 'dart_legacy_v1.b64'))
          ..writeAsBytesSync(
            const FastlaneMatchCipher.legacyV1().encrypt(
              longPlaintext,
              passphrase,
            ),
          );
        final osslV1DecFile = File(p.join(tmp.path, 'ossl_v1_dec.bin'));
        final v1DecRes = Process.runSync('openssl', [
          'enc',
          '-d',
          '-aes-256-cbc',
          '-md',
          'md5',
          '-base64',
          '-pass',
          'pass:$passphrase',
          '-in',
          dartV1File.path,
          '-out',
          osslV1DecFile.path,
        ]);
        expect(v1DecRes.exitCode, 0, reason: '${v1DecRes.stderr}');
        expect(osslV1DecFile.readAsBytesSync(), longPlaintext);

        // 4. Legacy OpenSSL EVP_BytesToKey (-md md5 and -md sha256)
        final osslMd5File = File(p.join(tmp.path, 'ossl_md5.enc'));
        expect(
          Process.runSync('openssl', [
            'enc',
            '-aes-256-cbc',
            '-md',
            'md5',
            '-pass',
            'pass:$passphrase',
            '-in',
            plainFile.path,
            '-out',
            osslMd5File.path,
          ]).exitCode,
          0,
        );
        expect(
          FastlaneMatchCipher(
            kdf: FastlaneMatchKdf.evpBytesToKeyMd5,
          ).decrypt(osslMd5File.readAsBytesSync(), passphrase),
          plaintext,
        );

        final osslSha256File = File(p.join(tmp.path, 'ossl_sha256.enc'));
        expect(
          Process.runSync('openssl', [
            'enc',
            '-aes-256-cbc',
            '-md',
            'sha256',
            '-pass',
            'pass:$passphrase',
            '-in',
            plainFile.path,
            '-out',
            osslSha256File.path,
          ]).exitCode,
          0,
        );
        expect(
          FastlaneMatchCipher(
            kdf: FastlaneMatchKdf.evpBytesToKeySha256,
          ).decrypt(osslSha256File.readAsBytesSync(), passphrase),
          plaintext,
        );
      });
    },
    skip: openSslAvailable ? false : 'openssl CLI not installed',
  );

  test('RsaPrivateKey.fromPkcs1Der rejects corrupted non-zero CRT params', () {
    final p = (BigInt.one << 1024) + BigInt.from(643);
    final q = (BigInt.one << 1024) + BigInt.from(1081);
    final n = p * q;
    final e = BigInt.from(65537);
    final phi = (p - BigInt.one) * (q - BigInt.one);
    final d = e.modInverse(phi);
    final badDer = derEncodeSequence([
      derEncodeInteger(BigInt.zero),
      derEncodeInteger(n),
      derEncodeInteger(e),
      derEncodeInteger(d),
      derEncodeInteger(p),
      derEncodeInteger(q),
      derEncodeInteger(BigInt.one),
      derEncodeInteger(BigInt.one),
      derEncodeInteger(BigInt.from(2)),
    ]);
    expect(
      () => RsaPrivateKey.fromPkcs1Der(badDer),
      throwsA(isA<CryptoException>()),
    );
  });
}
