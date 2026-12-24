/// What the crypto tests check the package's signatures and vectors with, and
/// the package itself has no use for.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:xtask_ship/src/crypto/aes.dart';
import 'package:xtask_ship/src/crypto/common.dart';
import 'package:xtask_ship/src/crypto/der.dart';
import 'package:xtask_ship/src/crypto/p256.dart';
import 'package:xtask_ship/src/crypto/rsa.dart';

/// Decodes an RFC 4648 base64url [input] with or without `=` padding.
Uint8List base64UrlDecode(String input) {
  try {
    return Uint8List.fromList(base64Url.decode(base64Url.normalize(input)));
  } on FormatException {
    throw const CryptoException('Invalid base64url encoding');
  }
}

/// Verifies an RSASSA-PKCS1-v1_5 SHA-256 [signature] over [message].
bool rs256Verify({
  required BigInt modulus,
  required BigInt publicExponent,
  required Uint8List message,
  required Uint8List signature,
}) {
  if (modulus <= BigInt.zero ||
      modulus.isEven ||
      modulus.bitLength < 2048 ||
      publicExponent < internalBigIntThree ||
      publicExponent.isEven ||
      publicExponent >= modulus) {
    return false;
  }
  final k = (modulus.bitLength + 7) ~/ 8;
  if (signature.length != k) {
    return false;
  }
  final s = internalBytesToBigInt(signature);
  if (s >= modulus) {
    return false;
  }
  final m = s.modPow(publicExponent, modulus);
  final decoded = internalBigIntToBytes(m, k);
  final expected = internalEmsaPkcs1V15Sha256(message, k);
  return constantTimeEquals(decoded, expected);
}

/// Verifies a 64-byte IEEE P1363 `(r || s)` ECDSA P-256 SHA-256 signature.
bool ecdsaP256Verify(
  Uint8List publicKeyUncompressed,
  Uint8List message,
  Uint8List rawSignature64,
) {
  if (publicKeyUncompressed.length != 65 ||
      publicKeyUncompressed[0] != 0x04 ||
      rawSignature64.length != 64) {
    return false;
  }
  final qx = internalBytesToBigInt(
    Uint8List.sublistView(publicKeyUncompressed, 1, 33),
  );
  final qy = internalBytesToBigInt(
    Uint8List.sublistView(publicKeyUncompressed, 33, 65),
  );
  if (!isOnP256Curve(qx, qy)) {
    return false;
  }
  final r = internalBytesToBigInt(Uint8List.sublistView(rawSignature64, 0, 32));
  final s = internalBytesToBigInt(
    Uint8List.sublistView(rawSignature64, 32, 64),
  );
  if (r < BigInt.one || r >= p256N || s < BigInt.one || s >= p256N) {
    return false;
  }
  final e = internalBytesToBigInt(crypto.sha256.convert(message).bytes);
  final w = s.modInverse(p256N);
  final u1 = (e * w) % p256N;
  final u2 = (r * w) % p256N;

  final p1 = p256Multiply(P256Jacobian.generator, u1);
  final p2 = p256Multiply(P256Jacobian(qx, qy, BigInt.one), u2);
  final sum = p256Add(p1, p2);
  if (sum.isInfinity) {
    return false;
  }
  final (x, _) = sum.toAffine();
  return (x % p256N) == r;
}

/// Converts a 64-byte IEEE P1363 `(r || s)` ECDSA signature to ASN.1 DER.
Uint8List ecdsaRawToDer(Uint8List rawSignature64) {
  if (rawSignature64.length != 64) {
    throw const CryptoException(
      'IEEE P1363 P-256 signature must be exactly 64 bytes',
    );
  }
  final r = internalBytesToBigInt(Uint8List.sublistView(rawSignature64, 0, 32));
  final s = internalBytesToBigInt(
    Uint8List.sublistView(rawSignature64, 32, 64),
  );
  if (r <= BigInt.zero || s <= BigInt.zero) {
    throw const CryptoException('ECDSA signature components must be positive');
  }
  return derEncodeSequence(<Uint8List>[
    derEncodeInteger(r),
    derEncodeInteger(s),
  ]);
}

/// Converts an ASN.1 DER ECDSA signature to IEEE P1363 `(r || s)` format.
Uint8List ecdsaDerToRaw(Uint8List derSignature, {int coordinateLength = 32}) {
  if (coordinateLength < 1) {
    throw ArgumentError.value(
      coordinateLength,
      'coordinateLength',
      'must be at least 1',
    );
  }
  final seq = parseDer(derSignature);
  if (seq.tag != internalTagSequence) {
    throw const CryptoException('Expected ASN.1 SEQUENCE for ECDSA signature');
  }
  final parts = parseDerSequence(seq.value);
  if (parts.length != 2) {
    throw const CryptoException(
      'ECDSA DER signature must contain exactly 2 integers',
    );
  }
  final r = derElementToBigInt(parts[0]);
  final s = derElementToBigInt(parts[1]);
  if (r <= BigInt.zero || s <= BigInt.zero) {
    throw const CryptoException('ECDSA signature components must be positive');
  }
  final rBytes = internalBigIntToBytes(r, coordinateLength);
  final sBytes = internalBigIntToBytes(s, coordinateLength);
  final out = Uint8List(coordinateLength * 2)
    ..setRange(0, coordinateLength, rBytes)
    ..setRange(coordinateLength, coordinateLength * 2, sBytes);
  return out;
}

/// Encrypts a single 16-byte [block] under a 32-byte AES-256 [key].
Uint8List aes256EncryptBlock(Uint8List key, Uint8List block) {
  if (block.length != 16) {
    throw const CryptoException('AES block must be exactly 16 bytes');
  }
  final out = Uint8List(16);
  Aes256Engine(key).encryptBlockInto(block, 0, out, 0);
  return out;
}
