import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'common.dart';
import 'der.dart';
import 'kdf.dart';

const _tagBitString = 0x03;
const _tagContext0Constructed = 0xa0;
const _tagContext1Constructed = 0xa1;
const _oidEcPublicKey = '1.2.840.10045.2.1';
const _oidPrime256v1 = '1.2.840.10045.3.1.7';

final BigInt _p256P = BigInt.parse(
  'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
  radix: 16,
);
final BigInt _p256A = _p256P - BigInt.from(3);
final BigInt _p256B = BigInt.parse(
  '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
  radix: 16,
);
final BigInt _p256Gx = BigInt.parse(
  '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296',
  radix: 16,
);
final BigInt _p256Gy = BigInt.parse(
  '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
  radix: 16,
);
final BigInt _p256N = BigInt.parse(
  'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
  radix: 16,
);
final _bigIntFour = BigInt.from(4);
final _bigIntEight = BigInt.from(8);

final class _P256Jacobian {
  const _P256Jacobian(this.x, this.y, this.z);

  static final infinity = _P256Jacobian(
    BigInt.zero,
    BigInt.one,
    BigInt.zero,
  );

  static final generator = _P256Jacobian(
    _p256Gx,
    _p256Gy,
    BigInt.one,
  );

  final BigInt x;
  final BigInt y;
  final BigInt z;

  bool get isInfinity => z == BigInt.zero;

  (BigInt, BigInt) toAffine() {
    if (isInfinity) {
      throw const CryptoException('Point at infinity has no affine form');
    }
    final zInv = z.modInverse(_p256P);
    final zInv2 = (zInv * zInv) % _p256P;
    final zInv3 = (zInv2 * zInv) % _p256P;
    return ((x * zInv2) % _p256P, (y * zInv3) % _p256P);
  }
}

bool _isOnP256Curve(BigInt x, BigInt y) {
  if (x.isNegative || x >= _p256P || y.isNegative || y >= _p256P) {
    return false;
  }
  final lhs = (y * y) % _p256P;
  final rhs = (x * x * x + _p256A * x + _p256B) % _p256P;
  return lhs == rhs;
}

_P256Jacobian _p256Double(_P256Jacobian pt) {
  if (pt.isInfinity || pt.y == BigInt.zero) {
    return _P256Jacobian.infinity;
  }
  final p = _p256P;
  final delta = (pt.z * pt.z) % p;
  final gamma = (pt.y * pt.y) % p;
  final beta = (pt.x * gamma) % p;
  final alpha =
      (internalBigIntThree * ((pt.x - delta) % p) * ((pt.x + delta) % p)) % p;
  final x3 = (alpha * alpha - _bigIntEight * beta) % p;
  final yPlusZ = (pt.y + pt.z) % p;
  final z3 = (yPlusZ * yPlusZ - gamma - delta) % p;
  final y3 =
      (alpha * (_bigIntFour * beta - x3) - _bigIntEight * gamma * gamma) % p;
  return _P256Jacobian(x3, y3, z3);
}

_P256Jacobian _p256Add(_P256Jacobian p1, _P256Jacobian p2) {
  if (p1.isInfinity) {
    return p2;
  }
  if (p2.isInfinity) {
    return p1;
  }
  final p = _p256P;
  final z1z1 = (p1.z * p1.z) % p;
  final z2z2 = (p2.z * p2.z) % p;
  final u1 = (p1.x * z2z2) % p;
  final u2 = (p2.x * z1z1) % p;
  final s1 = (p1.y * p2.z * z2z2) % p;
  final s2 = (p2.y * p1.z * z1z1) % p;

  if (u1 == u2) {
    if (s1 == s2) {
      return _p256Double(p1);
    }
    return _P256Jacobian.infinity;
  }

  final h = (u2 - u1) % p;
  final r = (s2 - s1) % p;
  final h2 = (h * h) % p;
  final h3 = (h * h2) % p;
  final u1h2 = (u1 * h2) % p;
  final x3 = (r * r - h3 - BigInt.two * u1h2) % p;
  final y3 = (r * (u1h2 - x3) - s1 * h3) % p;
  final z3 = (p1.z * p2.z * h) % p;
  return _P256Jacobian(x3, y3, z3);
}

_P256Jacobian _p256Multiply(_P256Jacobian base, BigInt scalar) {
  final k = scalar % _p256N;
  if (k == BigInt.zero || base.isInfinity) {
    return _P256Jacobian.infinity;
  }
  var r0 = _P256Jacobian.infinity;
  var r1 = base;
  for (var bit = 255; bit >= 0; bit--) {
    if (((k >> bit) & BigInt.one) == BigInt.one) {
      r0 = _p256Add(r0, r1);
      r1 = _p256Double(r1);
    } else {
      r1 = _p256Add(r0, r1);
      r0 = _p256Double(r0);
    }
  }
  return r0;
}

Uint8List _p256PublicKeyFromScalar(BigInt privateScalar) {
  final pt = _p256Multiply(_P256Jacobian.generator, privateScalar);
  final (x, y) = pt.toAffine();
  final out = Uint8List(65);
  out[0] = 0x04;
  out
    ..setRange(1, 33, internalBigIntToBytes(x, 32))
    ..setRange(33, 65, internalBigIntToBytes(y, 32));
  return out;
}

/// Parsed NIST P-256 (`secp256r1`) EC private key from PKCS#8 or SEC1 DER/PEM.
final class EcPrivateKey {
  /// Creates an [EcPrivateKey] from [privateScalar] (`1 <= d < n`).
  EcPrivateKey(this.privateScalar)
    : publicKeyUncompressed = _validateAndComputeP256PublicKey(privateScalar);

  /// Parses a NIST P-256 private key from PKCS#8 (`PRIVATE KEY`, Apple `.p8`)
  /// or SEC1 (`EC PRIVATE KEY`) PEM text.
  factory EcPrivateKey.fromPem(String pem) {
    final blocks = decodePemBlocks(pem);
    if (blocks.isEmpty) {
      throw const CryptoException('No valid PEM block found');
    }
    String? externalCurveOid;
    for (final block in blocks) {
      if (block.label == 'EC PARAMETERS') {
        if (externalCurveOid != null) {
          throw const CryptoException('Duplicate EC PARAMETERS PEM block');
        }
        final paramElem = parseDer(block.bytes);
        if (paramElem.tag != internalTagOid) {
          throw const CryptoException(
            'Unsupported EC PARAMETERS format; expected named curve OID',
          );
        }
        final oid = derElementToOid(paramElem);
        if (oid != _oidPrime256v1) {
          throw const CryptoException(
            'Unsupported EC curve; only NIST P-256 (prime256v1) is supported',
          );
        }
        externalCurveOid = oid;
      }
    }
    for (final block in blocks) {
      if (block.label == 'PRIVATE KEY') {
        return EcPrivateKey.fromPkcs8Der(block.bytes);
      }
      if (block.label == 'EC PRIVATE KEY') {
        return EcPrivateKey.fromSec1Der(
          block.bytes,
          requireCurveOid: externalCurveOid == null,
        );
      }
    }
    throw const CryptoException(
      'Expected PEM block (EC PRIVATE KEY, PRIVATE KEY)',
    );
  }

  /// Parses an RFC 5915 SEC1 `ECPrivateKey` DER structure for P-256.
  factory EcPrivateKey.fromSec1Der(
    Uint8List der, {
    bool requireCurveOid = false,
  }) {
    final root = parseDer(der);
    if (root.tag != internalTagSequence) {
      throw const CryptoException('Expected ASN.1 SEQUENCE for SEC1 EC key');
    }
    final fields = parseDerSequence(root.value);
    if (fields.length < 2) {
      throw const CryptoException('Incomplete SEC1 EC private key');
    }
    final version = derElementToBigInt(fields[0]);
    if (version != BigInt.one) {
      throw const CryptoException('Unsupported SEC1 EC private key version');
    }
    if (fields[1].tag != internalTagOctetString ||
        fields[1].value.isEmpty ||
        fields[1].value.length > 32) {
      throw const CryptoException('Invalid SEC1 P-256 private key scalar');
    }
    final scalar = internalBytesToBigInt(fields[1].value);

    var sawCurveOid = false;
    var sawPublicKey = false;
    Uint8List? embeddedPublicKey;

    for (var i = 2; i < fields.length; i++) {
      final field = fields[i];
      if (field.tag == _tagContext0Constructed) {
        if (sawCurveOid) {
          throw const CryptoException('Duplicate EC curve OID in SEC1 key');
        }
        if (sawPublicKey) {
          throw const CryptoException('Out-of-order SEC1 ECPrivateKey fields');
        }
        final inner = parseDer(field.value);
        final curveOid = derElementToOid(inner);
        if (curveOid != _oidPrime256v1) {
          throw const CryptoException(
            'Unsupported EC curve; only NIST P-256 (prime256v1) is supported',
          );
        }
        sawCurveOid = true;
      } else if (field.tag == _tagContext1Constructed) {
        if (sawPublicKey) {
          throw const CryptoException('Duplicate public key in SEC1 key');
        }
        final inner = parseDer(field.value);
        if (inner.tag != _tagBitString || inner.value.length < 2) {
          throw const CryptoException('Invalid SEC1 public key BIT STRING');
        }
        if (inner.value[0] != 0x00) {
          throw const CryptoException('Invalid BIT STRING unused bits');
        }
        embeddedPublicKey = Uint8List.sublistView(inner.value, 1);
        sawPublicKey = true;
      } else {
        throw CryptoException(
          'Unexpected ASN.1 tag 0x${field.tag.toRadixString(16)} in SEC1 '
          'ECPrivateKey',
        );
      }
    }

    if (requireCurveOid && !sawCurveOid) {
      throw const CryptoException('Missing EC curve OID in SEC1 private key');
    }

    final key = EcPrivateKey(scalar);
    if (embeddedPublicKey != null) {
      if (embeddedPublicKey.length == 65 && embeddedPublicKey[0] == 0x04) {
        if (!constantTimeEquals(embeddedPublicKey, key.publicKeyUncompressed)) {
          throw const CryptoException(
            'Embedded SEC1 public key does not match private scalar',
          );
        }
      } else {
        throw const CryptoException('Unsupported SEC1 public key point format');
      }
    }
    return key;
  }

  /// Parses an RFC 5958 PKCS#8 `PrivateKeyInfo` DER structure for P-256.
  factory EcPrivateKey.fromPkcs8Der(Uint8List der) {
    final root = parseDer(der);
    if (root.tag != internalTagSequence) {
      throw const CryptoException('Expected ASN.1 SEQUENCE for PKCS#8 EC key');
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
    if (algFields.length != 2) {
      throw const CryptoException('Invalid EC AlgorithmIdentifier');
    }
    final keyOid = derElementToOid(algFields[0]);
    if (keyOid != _oidEcPublicKey) {
      throw const CryptoException('PKCS#8 key is not an EC key');
    }
    final curveOid = derElementToOid(algFields[1]);
    if (curveOid != _oidPrime256v1) {
      throw const CryptoException(
        'Unsupported EC curve; only NIST P-256 (prime256v1) is supported',
      );
    }
    if (fields[2].tag != internalTagOctetString) {
      throw const CryptoException('Expected OCTET STRING for PKCS#8 key body');
    }
    return EcPrivateKey.fromSec1Der(fields[2].value);
  }

  /// Secret scalar `d` (`1 <= d < n`).
  final BigInt privateScalar;

  /// Uncompressed SEC1 public key (`0x04 || x(32) || y(32)`).
  final Uint8List publicKeyUncompressed;

  static Uint8List _validateAndComputeP256PublicKey(BigInt d) {
    if (d <= BigInt.zero || d >= _p256N) {
      throw const CryptoException('P-256 private scalar out of range [1, n-1]');
    }
    return _p256PublicKeyFromScalar(d);
  }

  @override
  String toString() => 'EcPrivateKey(curve: prime256v1)';
}

Uint8List _concatBytes(List<List<int>> chunks) {
  var total = 0;
  for (final chunk in chunks) {
    total += chunk.length;
  }
  final out = Uint8List(total);
  var offset = 0;
  for (final chunk in chunks) {
    out.setRange(offset, offset + chunk.length, chunk);
    offset += chunk.length;
  }
  return out;
}

/// Signs [message] using ECDSA over NIST P-256 with SHA-256 and RFC 6979
/// deterministic nonce generation, returning 64-byte IEEE P1363 `(r || s)`.
Uint8List ecdsaP256SignDeterministic(BigInt privateScalar, Uint8List message) {
  if (privateScalar <= BigInt.zero || privateScalar >= _p256N) {
    throw const CryptoException('P-256 private scalar out of range [1, n-1]');
  }
  final h1 = Uint8List.fromList(crypto.sha256.convert(message).bytes);
  final z1 = internalBytesToBigInt(h1);
  final z2 = z1 >= _p256N ? z1 - _p256N : z1;

  final xOctets = internalBigIntToBytes(privateScalar, 32);
  final hOctets = internalBigIntToBytes(z2, 32);

  // RFC 6979 Section 3.2 steps b..g
  var v = Uint8List(32)..fillRange(0, 32, 0x01);
  var kKey = Uint8List(32);

  kKey = internalHmacSha256(
    kKey,
    _concatBytes(<List<int>>[
      v,
      const <int>[0x00],
      xOctets,
      hOctets,
    ]),
  );
  v = internalHmacSha256(kKey, v);
  kKey = internalHmacSha256(
    kKey,
    _concatBytes(<List<int>>[
      v,
      const <int>[0x01],
      xOctets,
      hOctets,
    ]),
  );
  v = internalHmacSha256(kKey, v);

  // Step h: generate candidate nonces until a valid (r, s) is found.
  while (true) {
    v = internalHmacSha256(kKey, v);
    final k = internalBytesToBigInt(v);
    if (k >= BigInt.one && k < _p256N) {
      final point = _p256Multiply(_P256Jacobian.generator, k);
      if (!point.isInfinity) {
        final (rx, _) = point.toAffine();
        final r = rx % _p256N;
        if (r != BigInt.zero) {
          final kInv = k.modInverse(_p256N);
          final s = (kInv * (z1 + r * privateScalar)) % _p256N;
          if (s != BigInt.zero) {
            final out = Uint8List(64)
              ..setRange(0, 32, internalBigIntToBytes(r, 32))
              ..setRange(32, 64, internalBigIntToBytes(s, 32));
            return out;
          }
        }
      }
    }
    kKey = internalHmacSha256(
      kKey,
      _concatBytes(<List<int>>[
        v,
        const <int>[0x00],
      ]),
    );
    v = internalHmacSha256(kKey, v);
  }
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
  if (!_isOnP256Curve(qx, qy)) {
    return false;
  }
  final r = internalBytesToBigInt(Uint8List.sublistView(rawSignature64, 0, 32));
  final s = internalBytesToBigInt(
    Uint8List.sublistView(rawSignature64, 32, 64),
  );
  if (r < BigInt.one || r >= _p256N || s < BigInt.one || s >= _p256N) {
    return false;
  }
  final e = internalBytesToBigInt(crypto.sha256.convert(message).bytes);
  final w = s.modInverse(_p256N);
  final u1 = (e * w) % _p256N;
  final u2 = (r * w) % _p256N;

  final p1 = _p256Multiply(_P256Jacobian.generator, u1);
  final p2 = _p256Multiply(_P256Jacobian(qx, qy, BigInt.one), u2);
  final sum = _p256Add(p1, p2);
  if (sum.isInfinity) {
    return false;
  }
  final (x, _) = sum.toAffine();
  return (x % _p256N) == r;
}
