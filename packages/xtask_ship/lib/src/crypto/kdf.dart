import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

Uint8List internalHmacSha256(Uint8List key, List<int> data) =>
    Uint8List.fromList(crypto.Hmac(crypto.sha256, key).convert(data).bytes);

/// Derives [length] bytes using RFC 5869 HKDF with HMAC-SHA256.
Uint8List hkdfSha256({
  required Uint8List ikm,
  required Uint8List salt,
  required Uint8List info,
  required int length,
}) {
  const hashLen = 32;
  if (length < 1 || length > 255 * hashLen) {
    throw ArgumentError.value(length, 'length', 'must be from 1 to 8160');
  }
  // An empty salt is HashLen zeros to RFC 5869, and HMAC pads either to the
  // same key.
  final prk = internalHmacSha256(salt, ikm);
  final out = Uint8List(length);
  var block = Uint8List(0);
  for (var i = 1, offset = 0; offset < length; i++, offset += hashLen) {
    block = internalHmacSha256(prk, [...block, ...info, i]);
    out.setRange(offset, min(offset + hashLen, length), block);
  }
  return out;
}

/// Derives a key of [keyLength] bytes using RFC 8018 PBKDF2-HMAC-SHA256.
Uint8List pbkdf2HmacSha256(
  Uint8List password,
  Uint8List salt, {
  required int iterations,
  required int keyLength,
}) {
  if (iterations < 1) {
    throw ArgumentError.value(iterations, 'iterations', 'must be at least 1');
  }
  if (keyLength < 1) {
    throw ArgumentError.value(keyLength, 'keyLength', 'must be at least 1');
  }

  const hashLen = 32;
  final blockCount = (keyLength + hashLen - 1) ~/ hashLen;
  final out = Uint8List(keyLength);
  final hmac = crypto.Hmac(crypto.sha256, password);

  final saltBlock = Uint8List(salt.length + 4)..setRange(0, salt.length, salt);

  var outOffset = 0;
  for (var blockIndex = 1; blockIndex <= blockCount; blockIndex++) {
    saltBlock[salt.length] = (blockIndex >>> 24) & 0xff;
    saltBlock[salt.length + 1] = (blockIndex >>> 16) & 0xff;
    saltBlock[salt.length + 2] = (blockIndex >>> 8) & 0xff;
    saltBlock[salt.length + 3] = blockIndex & 0xff;

    var u = hmac.convert(saltBlock).bytes;
    final t = Uint8List.fromList(u);
    for (var i = 1; i < iterations; i++) {
      u = hmac.convert(u).bytes;
      for (var j = 0; j < hashLen; j++) {
        t[j] ^= u[j];
      }
    }

    final take = min(hashLen, keyLength - outOffset);
    out.setRange(outOffset, outOffset + take, t);
    outOffset += take;
  }
  return out;
}
