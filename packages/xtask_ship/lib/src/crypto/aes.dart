import 'dart:math';
import 'dart:typed_data';

import 'common.dart';

// ---------------------------------------------------------------------------
// FIPS-197 AES-256 Block Cipher
// ---------------------------------------------------------------------------

const _aesSbox = <int>[
  0x63,
  0x7c,
  0x77,
  0x7b,
  0xf2,
  0x6b,
  0x6f,
  0xc5,
  0x30,
  0x01,
  0x67,
  0x2b,
  0xfe,
  0xd7,
  0xab,
  0x76,
  0xca,
  0x82,
  0xc9,
  0x7d,
  0xfa,
  0x59,
  0x47,
  0xf0,
  0xad,
  0xd4,
  0xa2,
  0xaf,
  0x9c,
  0xa4,
  0x72,
  0xc0,
  0xb7,
  0xfd,
  0x93,
  0x26,
  0x36,
  0x3f,
  0xf7,
  0xcc,
  0x34,
  0xa5,
  0xe5,
  0xf1,
  0x71,
  0xd8,
  0x31,
  0x15,
  0x04,
  0xc7,
  0x23,
  0xc3,
  0x18,
  0x96,
  0x05,
  0x9a,
  0x07,
  0x12,
  0x80,
  0xe2,
  0xeb,
  0x27,
  0xb2,
  0x75,
  0x09,
  0x83,
  0x2c,
  0x1a,
  0x1b,
  0x6e,
  0x5a,
  0xa0,
  0x52,
  0x3b,
  0xd6,
  0xb3,
  0x29,
  0xe3,
  0x2f,
  0x84,
  0x53,
  0xd1,
  0x00,
  0xed,
  0x20,
  0xfc,
  0xb1,
  0x5b,
  0x6a,
  0xcb,
  0xbe,
  0x39,
  0x4a,
  0x4c,
  0x58,
  0xcf,
  0xd0,
  0xef,
  0xaa,
  0xfb,
  0x43,
  0x4d,
  0x33,
  0x85,
  0x45,
  0xf9,
  0x02,
  0x7f,
  0x50,
  0x3c,
  0x9f,
  0xa8,
  0x51,
  0xa3,
  0x40,
  0x8f,
  0x92,
  0x9d,
  0x38,
  0xf5,
  0xbc,
  0xb6,
  0xda,
  0x21,
  0x10,
  0xff,
  0xf3,
  0xd2,
  0xcd,
  0x0c,
  0x13,
  0xec,
  0x5f,
  0x97,
  0x44,
  0x17,
  0xc4,
  0xa7,
  0x7e,
  0x3d,
  0x64,
  0x5d,
  0x19,
  0x73,
  0x60,
  0x81,
  0x4f,
  0xdc,
  0x22,
  0x2a,
  0x90,
  0x88,
  0x46,
  0xee,
  0xb8,
  0x14,
  0xde,
  0x5e,
  0x0b,
  0xdb,
  0xe0,
  0x32,
  0x3a,
  0x0a,
  0x49,
  0x06,
  0x24,
  0x5c,
  0xc2,
  0xd3,
  0xac,
  0x62,
  0x91,
  0x95,
  0xe4,
  0x79,
  0xe7,
  0xc8,
  0x37,
  0x6d,
  0x8d,
  0xd5,
  0x4e,
  0xa9,
  0x6c,
  0x56,
  0xf4,
  0xea,
  0x65,
  0x7a,
  0xae,
  0x08,
  0xba,
  0x78,
  0x25,
  0x2e,
  0x1c,
  0xa6,
  0xb4,
  0xc6,
  0xe8,
  0xdd,
  0x74,
  0x1f,
  0x4b,
  0xbd,
  0x8b,
  0x8a,
  0x70,
  0x3e,
  0xb5,
  0x66,
  0x48,
  0x03,
  0xf6,
  0x0e,
  0x61,
  0x35,
  0x57,
  0xb9,
  0x86,
  0xc1,
  0x1d,
  0x9e,
  0xe1,
  0xf8,
  0x98,
  0x11,
  0x69,
  0xd9,
  0x8e,
  0x94,
  0x9b,
  0x1e,
  0x87,
  0xe9,
  0xce,
  0x55,
  0x28,
  0xdf,
  0x8c,
  0xa1,
  0x89,
  0x0d,
  0xbf,
  0xe6,
  0x42,
  0x68,
  0x41,
  0x99,
  0x2d,
  0x0f,
  0xb0,
  0x54,
  0xbb,
  0x16,
];

final Uint8List _aesInvSbox = _buildAesInvSbox();

Uint8List _buildAesInvSbox() {
  final inv = Uint8List(256);
  for (var i = 0; i < 256; i++) {
    inv[_aesSbox[i]] = i;
  }
  return inv;
}

const _aesRcon = <int>[0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40];

int _xtime(int b) => ((b << 1) ^ ((b & 0x80) != 0 ? 0x1b : 0)) & 0xff;

int _gfMul(int a, int b) {
  var p = 0;
  var x = a;
  var y = b;
  for (var i = 0; i < 8; i++) {
    if ((y & 1) != 0) {
      p ^= x;
    }
    x = _xtime(x);
    y >>>= 1;
  }
  return p;
}

final class _Aes256Engine {
  _Aes256Engine(Uint8List key) : _roundKeys = _expandKey(key);

  // 15 round keys * 16 bytes = 240 bytes.
  final Uint8List _roundKeys;

  static Uint8List _expandKey(Uint8List key) {
    if (key.length != 32) {
      throw const CryptoException('AES-256 key must be exactly 32 bytes');
    }
    final w = Uint32List(60);
    for (var i = 0; i < 8; i++) {
      final j = i * 4;
      w[i] =
          (key[j] << 24) | (key[j + 1] << 16) | (key[j + 2] << 8) | key[j + 3];
    }
    for (var i = 8; i < 60; i++) {
      var temp = w[i - 1];
      if (i % 8 == 0) {
        temp = ((temp << 8) | (temp >>> 24)) & 0xffffffff;
        temp =
            (_aesSbox[(temp >>> 24) & 0xff] << 24) |
            (_aesSbox[(temp >>> 16) & 0xff] << 16) |
            (_aesSbox[(temp >>> 8) & 0xff] << 8) |
            _aesSbox[temp & 0xff];
        temp ^= _aesRcon[(i ~/ 8) - 1] << 24;
      } else if (i % 8 == 4) {
        temp =
            (_aesSbox[(temp >>> 24) & 0xff] << 24) |
            (_aesSbox[(temp >>> 16) & 0xff] << 16) |
            (_aesSbox[(temp >>> 8) & 0xff] << 8) |
            _aesSbox[temp & 0xff];
      }
      w[i] = (w[i - 8] ^ temp) & 0xffffffff;
    }
    final rk = Uint8List(240);
    for (var i = 0; i < 60; i++) {
      final word = w[i];
      final j = i * 4;
      rk[j] = (word >>> 24) & 0xff;
      rk[j + 1] = (word >>> 16) & 0xff;
      rk[j + 2] = (word >>> 8) & 0xff;
      rk[j + 3] = word & 0xff;
    }
    return rk;
  }

  void encryptBlockInto(
    Uint8List input,
    int inOffset,
    Uint8List output,
    int outOffset,
  ) {
    final s = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      s[i] = input[inOffset + i] ^ _roundKeys[i];
    }

    for (var round = 1; round <= 14; round++) {
      // SubBytes
      for (var i = 0; i < 16; i++) {
        s[i] = _aesSbox[s[i]];
      }
      // ShiftRows (column-major state)
      var t = s[1];
      s[1] = s[5];
      s[5] = s[9];
      s[9] = s[13];
      s[13] = t;

      t = s[2];
      s[2] = s[10];
      s[10] = t;
      t = s[6];
      s[6] = s[14];
      s[14] = t;

      t = s[15];
      s[15] = s[11];
      s[11] = s[7];
      s[7] = s[3];
      s[3] = t;

      // MixColumns (omitted on final round 14)
      if (round < 14) {
        for (var col = 0; col < 16; col += 4) {
          final a0 = s[col];
          final a1 = s[col + 1];
          final a2 = s[col + 2];
          final a3 = s[col + 3];
          final xorAll = a0 ^ a1 ^ a2 ^ a3;
          s[col] = a0 ^ xorAll ^ _xtime(a0 ^ a1);
          s[col + 1] = a1 ^ xorAll ^ _xtime(a1 ^ a2);
          s[col + 2] = a2 ^ xorAll ^ _xtime(a2 ^ a3);
          s[col + 3] = a3 ^ xorAll ^ _xtime(a3 ^ a0);
        }
      }

      // AddRoundKey
      final rkOffset = round * 16;
      for (var i = 0; i < 16; i++) {
        s[i] ^= _roundKeys[rkOffset + i];
      }
    }

    output.setRange(outOffset, outOffset + 16, s);
  }

  void decryptBlockInto(
    Uint8List input,
    int inOffset,
    Uint8List output,
    int outOffset,
  ) {
    final s = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      s[i] = input[inOffset + i] ^ _roundKeys[14 * 16 + i];
    }

    for (var round = 13; round >= 0; round--) {
      // InvShiftRows
      var t = s[13];
      s[13] = s[9];
      s[9] = s[5];
      s[5] = s[1];
      s[1] = t;

      t = s[2];
      s[2] = s[10];
      s[10] = t;
      t = s[6];
      s[6] = s[14];
      s[14] = t;

      t = s[3];
      s[3] = s[7];
      s[7] = s[11];
      s[11] = s[15];
      s[15] = t;

      // InvSubBytes
      for (var i = 0; i < 16; i++) {
        s[i] = _aesInvSbox[s[i]];
      }

      // AddRoundKey
      final rkOffset = round * 16;
      for (var i = 0; i < 16; i++) {
        s[i] ^= _roundKeys[rkOffset + i];
      }

      // InvMixColumns (omitted on final round 0)
      if (round > 0) {
        for (var col = 0; col < 16; col += 4) {
          final a0 = s[col];
          final a1 = s[col + 1];
          final a2 = s[col + 2];
          final a3 = s[col + 3];
          s[col] =
              _gfMul(0x0e, a0) ^
              _gfMul(0x0b, a1) ^
              _gfMul(0x0d, a2) ^
              _gfMul(0x09, a3);
          s[col + 1] =
              _gfMul(0x09, a0) ^
              _gfMul(0x0e, a1) ^
              _gfMul(0x0b, a2) ^
              _gfMul(0x0d, a3);
          s[col + 2] =
              _gfMul(0x0d, a0) ^
              _gfMul(0x09, a1) ^
              _gfMul(0x0e, a2) ^
              _gfMul(0x0b, a3);
          s[col + 3] =
              _gfMul(0x0b, a0) ^
              _gfMul(0x0d, a1) ^
              _gfMul(0x09, a2) ^
              _gfMul(0x0e, a3);
        }
      }
    }

    output.setRange(outOffset, outOffset + 16, s);
  }
}

/// Encrypts a single 16-byte [block] under a 32-byte AES-256 [key].
Uint8List aes256EncryptBlock(Uint8List key, Uint8List block) {
  if (block.length != 16) {
    throw const CryptoException('AES block must be exactly 16 bytes');
  }
  final out = Uint8List(16);
  _Aes256Engine(key).encryptBlockInto(block, 0, out, 0);
  return out;
}

/// Decrypts a single 16-byte [block] under a 32-byte AES-256 [key].
Uint8List aes256DecryptBlock(Uint8List key, Uint8List block) {
  if (block.length != 16) {
    throw const CryptoException('AES block must be exactly 16 bytes');
  }
  final out = Uint8List(16);
  _Aes256Engine(key).decryptBlockInto(block, 0, out, 0);
  return out;
}

// ---------------------------------------------------------------------------
// NIST SP 800-38D AES-256-GCM
// ---------------------------------------------------------------------------

/// Output of raw AES-256-GCM encryption.
final class AesGcmOutput {
  /// Creates an AES-GCM output containing [ciphertext] and 16-byte [tag].
  const AesGcmOutput({required this.ciphertext, required this.tag});

  /// Encrypted payload bytes (same length as plaintext).
  final Uint8List ciphertext;

  /// 128-bit (16-byte) GMAC authentication tag.
  final Uint8List tag;
}

void _writeUint64BitLenBe(Uint8List bytes, int offset, int byteLength) {
  final bitLength = byteLength * 8;
  final high = bitLength ~/ 0x100000000;
  final low = bitLength & 0xffffffff;
  internalWriteUint32Be(bytes, offset, high);
  internalWriteUint32Be(bytes, offset + 4, low);
}

void _gf128MulInPlace(Uint8List x, Uint8List h) {
  var v0 = internalReadUint32Be(h, 0);
  var v1 = internalReadUint32Be(h, 4);
  var v2 = internalReadUint32Be(h, 8);
  var v3 = internalReadUint32Be(h, 12);

  var z0 = 0;
  var z1 = 0;
  var z2 = 0;
  var z3 = 0;

  for (var byteIdx = 0; byteIdx < 16; byteIdx++) {
    final byte = x[byteIdx];
    for (var bit = 7; bit >= 0; bit--) {
      if (((byte >>> bit) & 1) != 0) {
        z0 ^= v0;
        z1 ^= v1;
        z2 ^= v2;
        z3 ^= v3;
      }
      final lsb = v3 & 1;
      v3 = (v3 >>> 1) | ((v2 & 1) << 31);
      v2 = (v2 >>> 1) | ((v1 & 1) << 31);
      v1 = (v1 >>> 1) | ((v0 & 1) << 31);
      v0 = v0 >>> 1;
      if (lsb != 0) {
        v0 ^= 0xe1000000;
      }
    }
  }

  internalWriteUint32Be(x, 0, z0);
  internalWriteUint32Be(x, 4, z1);
  internalWriteUint32Be(x, 8, z2);
  internalWriteUint32Be(x, 12, z3);
}

void _ghashUpdate(Uint8List acc, Uint8List h, Uint8List data) {
  var offset = 0;
  while (offset + 16 <= data.length) {
    for (var i = 0; i < 16; i++) {
      acc[i] ^= data[offset + i];
    }
    _gf128MulInPlace(acc, h);
    offset += 16;
  }
  final rem = data.length - offset;
  if (rem > 0) {
    for (var i = 0; i < rem; i++) {
      acc[i] ^= data[offset + i];
    }
    _gf128MulInPlace(acc, h);
  }
}

Uint8List _gcmComputeJ0(Uint8List h, Uint8List iv) {
  if (iv.isEmpty) {
    throw const CryptoException('AES-256-GCM IV must not be empty');
  }
  if (iv.length == 12) {
    final j0 = Uint8List(16)..setRange(0, 12, iv);
    j0[15] = 1;
    return j0;
  }
  final acc = Uint8List(16);
  _ghashUpdate(acc, h, iv);
  final lenBlock = Uint8List(16);
  _writeUint64BitLenBe(lenBlock, 8, iv.length);
  _ghashUpdate(acc, h, lenBlock);
  return acc;
}

void _gcmInc32(Uint8List counterBlock) {
  final next = (internalReadUint32Be(counterBlock, 12) + 1) & 0xffffffff;
  internalWriteUint32Be(counterBlock, 12, next);
}

Uint8List _gcmCrypt(
  _Aes256Engine aes,
  Uint8List j0,
  Uint8List input,
) {
  final output = Uint8List(input.length);
  final counter = Uint8List.fromList(j0);
  final keystream = Uint8List(16);
  var offset = 0;
  while (offset < input.length) {
    _gcmInc32(counter);
    aes.encryptBlockInto(counter, 0, keystream, 0);
    final take = min(16, input.length - offset);
    for (var i = 0; i < take; i++) {
      output[offset + i] = input[offset + i] ^ keystream[i];
    }
    offset += take;
  }
  return output;
}

Uint8List _gcmTag(
  _Aes256Engine aes,
  Uint8List h,
  Uint8List j0,
  Uint8List aad,
  Uint8List ciphertext,
) {
  final s = Uint8List(16);
  if (aad.isNotEmpty) {
    _ghashUpdate(s, h, aad);
  }
  if (ciphertext.isNotEmpty) {
    _ghashUpdate(s, h, ciphertext);
  }
  final lenBlock = Uint8List(16);
  _writeUint64BitLenBe(lenBlock, 0, aad.length);
  _writeUint64BitLenBe(lenBlock, 8, ciphertext.length);
  _ghashUpdate(s, h, lenBlock);

  final j0Mask = Uint8List(16);
  aes.encryptBlockInto(j0, 0, j0Mask, 0);
  for (var i = 0; i < 16; i++) {
    s[i] ^= j0Mask[i];
  }
  return s;
}

/// Encrypts [plaintext] using NIST SP 800-38D AES-256-GCM.
AesGcmOutput aes256GcmEncrypt({
  required Uint8List key,
  required Uint8List iv,
  required Uint8List plaintext,
  Uint8List? aad,
}) {
  final aes = _Aes256Engine(key);
  final h = Uint8List(16);
  aes.encryptBlockInto(Uint8List(16), 0, h, 0);
  final j0 = _gcmComputeJ0(h, iv);
  final ciphertext = _gcmCrypt(aes, j0, plaintext);
  final tag = _gcmTag(aes, h, j0, aad ?? Uint8List(0), ciphertext);
  return AesGcmOutput(ciphertext: ciphertext, tag: tag);
}

/// Decrypts and authenticates [ciphertext] using NIST SP 800-38D AES-256-GCM.
///
/// Verifies the 16-byte [tag] in constant time before releasing plaintext.
Uint8List aes256GcmDecrypt({
  required Uint8List key,
  required Uint8List iv,
  required Uint8List ciphertext,
  required Uint8List tag,
  Uint8List? aad,
}) {
  if (tag.length != 16) {
    throw const CryptoException('AES-256-GCM tag must be exactly 16 bytes');
  }
  final aes = _Aes256Engine(key);
  final h = Uint8List(16);
  aes.encryptBlockInto(Uint8List(16), 0, h, 0);
  final j0 = _gcmComputeJ0(h, iv);
  final expectedTag = _gcmTag(aes, h, j0, aad ?? Uint8List(0), ciphertext);
  if (!constantTimeEquals(tag, expectedTag)) {
    throw const CryptoException('AES-256-GCM authentication failed');
  }
  return _gcmCrypt(aes, j0, ciphertext);
}

// ---------------------------------------------------------------------------
// AES-256-CBC + PKCS#7
// ---------------------------------------------------------------------------

/// Encrypts [plaintext] with AES-256-CBC and PKCS#7 padding.
Uint8List aes256CbcEncrypt({
  required Uint8List key,
  required Uint8List iv,
  required Uint8List plaintext,
}) {
  if (iv.length != 16) {
    throw const CryptoException('AES-256-CBC IV must be exactly 16 bytes');
  }
  final aes = _Aes256Engine(key);
  final padLen = 16 - (plaintext.length % 16);
  final paddedLen = plaintext.length + padLen;
  final out = Uint8List(paddedLen);
  final block = Uint8List(16);
  var prev = iv;

  for (var offset = 0; offset < paddedLen; offset += 16) {
    for (var i = 0; i < 16; i++) {
      final idx = offset + i;
      final plainByte = idx < plaintext.length ? plaintext[idx] : padLen;
      block[i] = plainByte ^ prev[i];
    }
    aes.encryptBlockInto(block, 0, out, offset);
    prev = Uint8List.sublistView(out, offset, offset + 16);
  }
  return out;
}

/// Decrypts AES-256-CBC [ciphertext] and validates PKCS#7 padding.
Uint8List aes256CbcDecrypt({
  required Uint8List key,
  required Uint8List iv,
  required Uint8List ciphertext,
}) {
  if (iv.length != 16) {
    throw const CryptoException('AES-256-CBC IV must be exactly 16 bytes');
  }
  if (ciphertext.isEmpty || ciphertext.length % 16 != 0) {
    throw const CryptoException(
      'AES-256-CBC ciphertext length must be a positive multiple of 16',
    );
  }
  final aes = _Aes256Engine(key);
  final plain = Uint8List(ciphertext.length);
  final decrypted = Uint8List(16);
  var prev = iv;

  for (var offset = 0; offset < ciphertext.length; offset += 16) {
    aes.decryptBlockInto(ciphertext, offset, decrypted, 0);
    for (var i = 0; i < 16; i++) {
      plain[offset + i] = decrypted[i] ^ prev[i];
    }
    prev = Uint8List.sublistView(ciphertext, offset, offset + 16);
  }

  // Constant-time PKCS#7 padding verification across the final block.
  final padLen = plain[plain.length - 1];
  var bad = (padLen == 0 || padLen > 16) ? 1 : 0;
  final checkLen = padLen > 16 ? 16 : padLen;
  for (var i = 0; i < 16; i++) {
    final byte = plain[plain.length - 1 - i];
    final mask = i < checkLen ? 0xff : 0x00;
    bad |= (byte ^ padLen) & mask;
  }
  if (bad != 0) {
    throw const CryptoException('Invalid AES-256-CBC padding or passphrase');
  }
  return plain.sublist(0, plain.length - padLen);
}
