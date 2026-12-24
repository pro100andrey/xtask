import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'aes.dart';
import 'common.dart';
import 'kdf.dart';
import 'vault_cipher.dart';

/// Key derivation mode used by [FastlaneMatchCipher] for OpenSSL `Salted__`.
enum FastlaneMatchKdf {
  /// OpenSSL `enc -aes-256-cbc -pbkdf2` (PBKDF2-HMAC-SHA256, default 10,000).
  pbkdf2Sha256,

  /// Legacy OpenSSL `EVP_BytesToKey` with MD5 (older `fastlane match` repos).
  evpBytesToKeyMd5,

  /// Legacy OpenSSL `EVP_BytesToKey` with SHA-256.
  evpBytesToKeySha256,
}

Uint8List _evpBytesToKey(
  crypto.Hash hash,
  Uint8List password,
  Uint8List salt,
  int totalLength,
) {
  final out = BytesBuilder(copy: false);
  var prev = const <int>[];
  while (out.length < totalLength) {
    final input = BytesBuilder(copy: false)
      ..add(prev)
      ..add(password)
      ..add(salt);
    prev = hash.convert(input.takeBytes()).bytes;
    out.add(prev);
  }
  return Uint8List.sublistView(out.takeBytes(), 0, totalLength);
}

/// OpenSSL `Salted__` AES-256-CBC cipher compatible with `fastlane match`
/// Encryption V1 repositories and `openssl enc -aes-256-cbc -pbkdf2`.
///
/// Prefer [VaultFormat] or [FastlaneMatchV2Cipher] for new vaults because
/// AES-CBC without a MAC does not provide ciphertext integrity protection.
final class FastlaneMatchCipher implements VaultCipher {
  /// Creates a [FastlaneMatchCipher].
  FastlaneMatchCipher({
    this.kdf = FastlaneMatchKdf.pbkdf2Sha256,
    this.iterations = defaultIterations,
    this.base64Armor = false,
    this.acceptBase64 = true,
    Random? random,
  }) : _random = random ?? Random.secure() {
    if (iterations < 1) {
      throw ArgumentError.value(iterations, 'iterations', 'must be at least 1');
    }
  }

  /// Legacy `fastlane match` Encryption V1 preset (`EVP_BytesToKey` with MD5
  /// and 64-column Base64 armor).
  const FastlaneMatchCipher.legacyV1({this.acceptBase64 = true})
    : kdf = FastlaneMatchKdf.evpBytesToKeyMd5,
      iterations = defaultIterations,
      base64Armor = true,
      _random = null;

  /// Default PBKDF2 iteration count matching `openssl enc -pbkdf2`.
  static const defaultIterations = 10000;

  /// OpenSSL `Salted__` 8-byte ASCII magic header.
  static const saltedHeader = <int>[
    0x53,
    0x61,
    0x6c,
    0x74,
    0x65,
    0x64,
    0x5f,
    0x5f,
  ];

  /// Key derivation algorithm used to derive the 32-byte key and 16-byte IV.
  final FastlaneMatchKdf kdf;

  /// Iteration count used when [kdf] is [FastlaneMatchKdf.pbkdf2Sha256].
  final int iterations;

  /// Whether [encrypt] base64-encodes (64-char line-wrapped) the `Salted__`
  /// binary output.
  final bool base64Armor;

  /// Whether [decrypt] also accepts base64-encoded `Salted__` payloads.
  final bool acceptBase64;

  final Random? _random;

  static bool _hasSaltedHeader(Uint8List data) {
    if (data.length < 16) {
      return false;
    }
    for (var i = 0; i < 8; i++) {
      if (data[i] != saltedHeader[i]) {
        return false;
      }
    }
    return true;
  }

  (Uint8List, Uint8List) _deriveKeyAndIv(String passphrase, Uint8List salt) {
    final passwordBytes = Uint8List.fromList(utf8.encode(passphrase));
    final derived = switch (kdf) {
      FastlaneMatchKdf.pbkdf2Sha256 => pbkdf2HmacSha256(
        passwordBytes,
        salt,
        iterations: iterations,
        keyLength: 48,
      ),
      FastlaneMatchKdf.evpBytesToKeyMd5 => _evpBytesToKey(
        crypto.md5,
        passwordBytes,
        salt,
        48,
      ),
      FastlaneMatchKdf.evpBytesToKeySha256 => _evpBytesToKey(
        crypto.sha256,
        passwordBytes,
        salt,
        48,
      ),
    };
    return (
      Uint8List.sublistView(derived, 0, 32),
      Uint8List.sublistView(derived, 32, 48),
    );
  }

  @override
  Uint8List encrypt(Uint8List plaintext, String passphrase) {
    final salt = internalRandomBytes(_random ?? Random.secure(), 8);
    final (key, iv) = _deriveKeyAndIv(passphrase, salt);
    final encrypted = aes256CbcEncrypt(key: key, iv: iv, plaintext: plaintext);
    final totalLen = 16 + encrypted.length;
    final raw = Uint8List(totalLen)
      ..setRange(0, 8, saltedHeader)
      ..setRange(8, 16, salt)
      ..setRange(16, totalLen, encrypted);
    if (!base64Armor) {
      return raw;
    }
    return Uint8List.fromList(
      ascii.encode(_wrapBase64Lines(base64.encode(raw))),
    );
  }

  @override
  Uint8List decrypt(Uint8List ciphertext, String passphrase) {
    var payload = ciphertext;
    if (!_hasSaltedHeader(payload)) {
      if (!acceptBase64) {
        throw const CryptoException(
          'Expected OpenSSL Salted__ header in encrypted payload',
        );
      }
      try {
        final text = ascii.decode(payload).replaceAll(RegExp(r'\s+'), '');
        payload = Uint8List.fromList(base64.decode(text));
      } on FormatException {
        throw const CryptoException(
          'Expected OpenSSL Salted__ header in encrypted payload',
        );
      }
      if (!_hasSaltedHeader(payload)) {
        throw const CryptoException(
          'Expected OpenSSL Salted__ header in encrypted payload',
        );
      }
    }
    final salt = Uint8List.sublistView(payload, 8, 16);
    final body = Uint8List.sublistView(payload, 16);
    final (key, iv) = _deriveKeyAndIv(passphrase, salt);
    return aes256CbcDecrypt(key: key, iv: iv, ciphertext: body);
  }
}

/// Authenticated AES-256-GCM cipher for Fastlane `match` Encryption V2.
///
/// Byte-compatible with fastlane's `MatchDataEncryption` and `EncryptionV2`:
/// - Raw payload: `match_encrypted_v2__ || salt(8) || tag(16) || ciphertext`.
/// - Key material: one PBKDF2-HMAC-SHA256 run (`iterations`, default `10000`)
///   yields 68 bytes: AES-256 key (32), IV (12) and AAD (24). The IV is
///   derived, never stored.
///
/// When [base64Armor] is `true` (the default), [encrypt] Base64-encodes the
/// whole raw payload in 60-character lines with a trailing newline, as Ruby's
/// `Base64.encode64` does. When `false`, [encrypt] emits the raw bytes.
///
/// When [acceptBase64] is `true`, [decrypt] also accepts the Base64 form; raw
/// bytes are always accepted.
final class FastlaneMatchV2Cipher implements VaultCipher {
  /// Creates a [FastlaneMatchV2Cipher].
  FastlaneMatchV2Cipher({
    this.iterations = defaultIterations,
    this.base64Armor = true,
    this.acceptBase64 = true,
    Random? random,
  }) : _random = random ?? Random.secure() {
    if (iterations < 1) {
      throw ArgumentError.value(iterations, 'iterations', 'must be at least 1');
    }
  }

  /// ASCII version prefix identifying Fastlane `match` V2 payloads.
  static const prefix = 'match_encrypted_v2__';

  /// Raw ASCII bytes of [prefix] (20 bytes).
  static const prefixBytes = <int>[
    0x6d, // m
    0x61, // a
    0x74, // t
    0x63, // c
    0x68, // h
    0x5f, // _
    0x65, // e
    0x6e, // n
    0x63, // c
    0x72, // r
    0x79, // y
    0x70, // p
    0x74, // t
    0x65, // e
    0x64, // d
    0x5f, // _
    0x76, // v
    0x32, // 2
    0x5f, // _
    0x5f, // _
  ];

  /// Default PBKDF2-HMAC-SHA256 iteration count.
  static const defaultIterations = 10000;

  /// Salt length in bytes.
  static const saltLength = 8;

  /// AES-256-GCM IV length in bytes (derived from the passphrase, not stored).
  static const ivLength = 12;

  /// AES-256-GCM authentication tag length in bytes.
  static const tagLength = 16;

  static const _aadLength = 24;

  static const int _headerLength = 20 + saltLength + tagLength;

  /// PBKDF2-HMAC-SHA256 iteration count.
  final int iterations;

  /// Whether [encrypt] Base64-encodes the whole payload like fastlane.
  final bool base64Armor;

  /// Whether [decrypt] accepts Base64-armored V2 payloads.
  final bool acceptBase64;

  final Random? _random;

  /// Returns `true` if [data] starts with [prefix] or Base64-decodes to bytes
  /// starting with [prefix].
  static bool isV2Payload(Uint8List data) {
    if (_hasV2Prefix(data)) {
      return true;
    }
    final decoded = _tryDecodeBase64Payload(data);
    return decoded != null && _hasV2Prefix(decoded);
  }

  static bool _hasV2Prefix(Uint8List data) {
    if (data.length < prefixBytes.length) {
      return false;
    }
    for (var i = 0; i < prefixBytes.length; i++) {
      if (data[i] != prefixBytes[i]) {
        return false;
      }
    }
    return true;
  }

  static Uint8List? _tryDecodeBase64Payload(Uint8List data) {
    try {
      final text = ascii.decode(data).replaceAll(RegExp(r'\s+'), '');
      if (text.isEmpty) {
        return null;
      }
      return Uint8List.fromList(base64.decode(text));
    } on FormatException {
      return null;
    }
  }

  (Uint8List, Uint8List, Uint8List) _deriveKeyIvAad(
    String passphrase,
    Uint8List salt,
  ) {
    final material = pbkdf2HmacSha256(
      Uint8List.fromList(utf8.encode(passphrase)),
      salt,
      iterations: iterations,
      keyLength: 32 + ivLength + _aadLength,
    );
    return (
      Uint8List.sublistView(material, 0, 32),
      Uint8List.sublistView(material, 32, 32 + ivLength),
      Uint8List.sublistView(material, 32 + ivLength),
    );
  }

  @override
  Uint8List encrypt(Uint8List plaintext, String passphrase) {
    final salt = internalRandomBytes(_random ?? Random.secure(), saltLength);
    final (key, iv, aad) = _deriveKeyIvAad(passphrase, salt);
    final result = aes256GcmEncrypt(
      key: key,
      iv: iv,
      plaintext: plaintext,
      aad: aad,
    );
    final raw = Uint8List(_headerLength + result.ciphertext.length)
      ..setRange(0, 20, prefixBytes)
      ..setRange(20, 20 + saltLength, salt)
      ..setRange(20 + saltLength, _headerLength, result.tag)
      ..setRange(
        _headerLength,
        _headerLength + result.ciphertext.length,
        result.ciphertext,
      );
    if (!base64Armor) {
      return raw;
    }
    return Uint8List.fromList(
      ascii.encode(_wrapBase64Lines(base64.encode(raw), lineLength: 60)),
    );
  }

  @override
  Uint8List decrypt(Uint8List ciphertext, String passphrase) {
    var raw = ciphertext;
    if (!_hasV2Prefix(raw) && acceptBase64) {
      final decoded = _tryDecodeBase64Payload(raw);
      if (decoded != null) {
        raw = decoded;
      }
    }
    if (!_hasV2Prefix(raw)) {
      throw const CryptoException(
        'Expected Fastlane Match V2 header in encrypted payload',
      );
    }
    if (raw.length < _headerLength) {
      throw const CryptoException(
        'Fastlane Match V2 encrypted payload is truncated',
      );
    }
    final salt = Uint8List.sublistView(raw, 20, 20 + saltLength);
    final tag = Uint8List.sublistView(raw, 20 + saltLength, _headerLength);
    final body = Uint8List.sublistView(raw, _headerLength);
    final (key, iv, aad) = _deriveKeyIvAad(passphrase, salt);
    return aes256GcmDecrypt(
      key: key,
      iv: iv,
      ciphertext: body,
      tag: tag,
      aad: aad,
    );
  }
}

String _wrapBase64Lines(String encoded, {int lineLength = 64}) {
  if (encoded.isEmpty) {
    return '';
  }
  final buf = StringBuffer();
  for (var i = 0; i < encoded.length; i += lineLength) {
    final end = min(i + lineLength, encoded.length);
    buf
      ..write(encoded.substring(i, end))
      ..write('\n');
  }
  return buf.toString();
}
