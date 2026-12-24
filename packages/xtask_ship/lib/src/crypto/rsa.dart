import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'common.dart';
import 'der.dart';

const _tagNull = 0x05;

const _oidRsaEncryption = '1.2.840.113549.1.1.1';

/// Parsed RSA private key parameters from PKCS#1 or PKCS#8 DER/PEM.
final class RsaPrivateKey {
  /// Creates an [RsaPrivateKey] with validated core parameters.
  RsaPrivateKey({
    required this.modulus,
    required this.publicExponent,
    required this.privateExponent,
    this.prime1,
    this.prime2,
    this.exponent1,
    this.exponent2,
    this.coefficient,
  }) {
    if (modulus <= BigInt.zero || modulus.isEven || modulus.bitLength < 2048) {
      throw const CryptoException(
        'RSA modulus must be an odd positive integer of at least 2048 bits',
      );
    }
    if (publicExponent < BigInt.from(3) ||
        publicExponent.isEven ||
        publicExponent >= modulus) {
      throw const CryptoException('Invalid RSA public exponent');
    }
    if (privateExponent <= BigInt.zero || privateExponent >= modulus) {
      throw const CryptoException('Invalid RSA private exponent');
    }
    final crtPresent =
        (prime1 != null ? 1 : 0) +
        (prime2 != null ? 1 : 0) +
        (exponent1 != null ? 1 : 0) +
        (exponent2 != null ? 1 : 0) +
        (coefficient != null ? 1 : 0);
    if (crtPresent != 0 && crtPresent != 5) {
      throw const CryptoException(
        'RSA CRT parameters must either all be provided or all be omitted',
      );
    }
    if (crtPresent == 5) {
      final p = prime1!;
      final q = prime2!;
      final dP = exponent1!;
      final dQ = exponent2!;
      final qInv = coefficient!;
      if (p <= BigInt.one ||
          q <= BigInt.one ||
          dP <= BigInt.zero ||
          dQ <= BigInt.zero ||
          qInv <= BigInt.zero ||
          p * q != modulus ||
          (qInv * q) % p != BigInt.one) {
        throw const CryptoException('Invalid RSA CRT parameters');
      }
    }
  }

  /// Parses an RSA private key from PKCS#1 (`RSA PRIVATE KEY`) or PKCS#8
  /// (`PRIVATE KEY`) PEM text.
  factory RsaPrivateKey.fromPem(String pem) {
    final block = decodePem(
      pem,
      allowedLabels: const {'PRIVATE KEY', 'RSA PRIVATE KEY'},
    );
    if (block.label == 'RSA PRIVATE KEY') {
      return RsaPrivateKey.fromPkcs1Der(block.bytes);
    }
    return RsaPrivateKey.fromPkcs8Der(block.bytes);
  }

  /// Parses a PKCS#1 `RSAPrivateKey` DER structure.
  factory RsaPrivateKey.fromPkcs1Der(Uint8List der) {
    final root = parseDer(der);
    if (root.tag != internalTagSequence) {
      throw const CryptoException('Expected ASN.1 SEQUENCE for PKCS#1 RSA key');
    }
    final fields = parseDerSequence(root.value);
    if (fields.length < 9) {
      throw const CryptoException('Incomplete PKCS#1 RSA private key');
    }
    final version = derElementToBigInt(fields[0]);
    if (version != BigInt.zero && version != BigInt.one) {
      throw const CryptoException('Unsupported PKCS#1 RSA key version');
    }
    final n = derElementToBigInt(fields[1]);
    final e = derElementToBigInt(fields[2]);
    final d = derElementToBigInt(fields[3]);
    final p = derElementToBigInt(fields[4]);
    final q = derElementToBigInt(fields[5]);
    final dP = derElementToBigInt(fields[6]);
    final dQ = derElementToBigInt(fields[7]);
    final qInv = derElementToBigInt(fields[8]);

    final anyCrtNonZero =
        p != BigInt.zero ||
        q != BigInt.zero ||
        dP != BigInt.zero ||
        dQ != BigInt.zero ||
        qInv != BigInt.zero;
    final hasValidCrt =
        p > BigInt.one &&
        q > BigInt.one &&
        p * q == n &&
        dP > BigInt.zero &&
        dQ > BigInt.zero &&
        qInv > BigInt.zero &&
        (qInv * q) % p == BigInt.one;
    if (anyCrtNonZero && !hasValidCrt) {
      throw const CryptoException('Invalid RSA CRT parameters in PKCS#1 key');
    }

    return RsaPrivateKey(
      modulus: n,
      publicExponent: e,
      privateExponent: d,
      prime1: hasValidCrt ? p : null,
      prime2: hasValidCrt ? q : null,
      exponent1: hasValidCrt ? dP : null,
      exponent2: hasValidCrt ? dQ : null,
      coefficient: hasValidCrt ? qInv : null,
    );
  }

  /// Parses a PKCS#8 `PrivateKeyInfo` DER structure containing an RSA key.
  factory RsaPrivateKey.fromPkcs8Der(Uint8List der) {
    final root = parseDer(der);
    if (root.tag != internalTagSequence) {
      throw const CryptoException('Expected ASN.1 SEQUENCE for PKCS#8 key');
    }
    final fields = parseDerSequence(root.value);
    if (fields.length < 3) {
      throw const CryptoException('Incomplete PKCS#8 PrivateKeyInfo');
    }
    final version = derElementToBigInt(fields[0]);
    if (version != BigInt.zero) {
      throw const CryptoException('Unsupported PKCS#8 version');
    }
    if (fields[1].tag != internalTagSequence) {
      throw const CryptoException('Expected AlgorithmIdentifier SEQUENCE');
    }
    final algFields = parseDerSequence(fields[1].value);
    if (algFields.isEmpty) {
      throw const CryptoException('Empty PKCS#8 AlgorithmIdentifier');
    }
    final oid = derElementToOid(algFields[0]);
    if (oid != _oidRsaEncryption) {
      throw const CryptoException('PKCS#8 key is not an RSA key');
    }
    if (algFields.length > 2) {
      throw const CryptoException('Unexpected RSA AlgorithmIdentifier params');
    }
    if (algFields.length == 2 &&
        (algFields[1].tag != _tagNull || algFields[1].value.isNotEmpty)) {
      throw const CryptoException('Unexpected RSA AlgorithmIdentifier params');
    }
    if (fields[2].tag != internalTagOctetString) {
      throw const CryptoException('Expected OCTET STRING for PKCS#8 key body');
    }
    return RsaPrivateKey.fromPkcs1Der(fields[2].value);
  }

  /// RSA modulus `n`.
  final BigInt modulus;

  /// RSA public exponent `e`.
  final BigInt publicExponent;

  /// RSA private exponent `d`.
  final BigInt privateExponent;

  /// Optional CRT first prime `p`.
  final BigInt? prime1;

  /// Optional CRT second prime `q`.
  final BigInt? prime2;

  /// Optional CRT exponent `d mod (p - 1)`.
  final BigInt? exponent1;

  /// Optional CRT exponent `d mod (q - 1)`.
  final BigInt? exponent2;

  /// Optional CRT coefficient `q^-1 mod p`.
  final BigInt? coefficient;

  /// Byte length `k` of the RSA modulus `n`.
  int get modulusByteLength => (modulus.bitLength + 7) ~/ 8;

  bool get internalHasCrt =>
      prime1 != null &&
      prime2 != null &&
      exponent1 != null &&
      exponent2 != null &&
      coefficient != null;

  @override
  String toString() => 'RsaPrivateKey(bits: ${modulus.bitLength})';
}

/// DigestInfo prefix for SHA-256 per RFC 8017 Section 9.2.
const _sha256DigestInfoPrefix = <int>[
  0x30,
  0x31,
  0x30,
  0x0d,
  0x06,
  0x09,
  0x60,
  0x86,
  0x48,
  0x01,
  0x65,
  0x03,
  0x04,
  0x02,
  0x01,
  0x05,
  0x00,
  0x04,
  0x20,
];

Uint8List internalEmsaPkcs1V15Sha256(Uint8List message, int emLen) {
  final digest = crypto.sha256.convert(message).bytes;
  final tLen = _sha256DigestInfoPrefix.length + digest.length;
  if (emLen < tLen + 11) {
    throw const CryptoException('RSA modulus too short for RS256 padding');
  }
  final em = Uint8List(emLen);
  em[0] = 0x00;
  em[1] = 0x01;
  final psEnd = emLen - tLen - 1;
  for (var i = 2; i < psEnd; i++) {
    em[i] = 0xff;
  }
  em[psEnd] = 0x00;
  em
    ..setRange(
      psEnd + 1,
      psEnd + 1 + _sha256DigestInfoPrefix.length,
      _sha256DigestInfoPrefix,
    )
    ..setRange(psEnd + 1 + _sha256DigestInfoPrefix.length, emLen, digest);
  return em;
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
  if (signature.length != k || k < _sha256DigestInfoPrefix.length + 32 + 11) {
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
