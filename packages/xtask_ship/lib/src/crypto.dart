/// Pure-Dart cryptography, ASN.1/PEM parsing, JWT signing, and vault ciphers.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// Exception thrown when cryptographic parsing, signing, or decryption fails.
///
/// Error messages never contain secret keys, passphrases, or plaintext data.
final class CryptoException implements Exception {
  /// Creates a [CryptoException] with a non-sensitive diagnostic [message].
  const CryptoException(this.message);

  /// Human-readable description of the cryptographic failure.
  final String message;

  @override
  String toString() => 'CryptoException: $message';
}

/// Compares two byte sequences in constant time for equal-length inputs.
bool constantTimeEquals(Uint8List a, Uint8List b) {
  if (a.length != b.length) {
    return false;
  }
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Encodes [bytes] using RFC 4648 base64url without `=` padding.
String base64UrlNoPaddingEncode(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

/// Decodes an RFC 4648 base64url [input] with or without `=` padding.
Uint8List base64UrlDecode(String input) {
  try {
    return Uint8List.fromList(base64Url.decode(base64Url.normalize(input)));
  } on FormatException {
    throw const CryptoException('Invalid base64url encoding');
  }
}

BigInt _bytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final byte in bytes) {
    result = (result << 8) | BigInt.from(byte & 0xff);
  }
  return result;
}

Uint8List _bigIntToBytes(BigInt value, int length) {
  if (value.isNegative) {
    throw const CryptoException('Negative integer cannot be unsigned-encoded');
  }
  if (value.bitLength > length * 8) {
    throw const CryptoException('Integer overflows target fixed byte length');
  }
  final out = Uint8List(length);
  var current = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (current & _bigInt0xff).toInt();
    current = current >> 8;
  }
  return out;
}

final _bigInt0xff = BigInt.from(0xff);

// ---------------------------------------------------------------------------
// PEM & ASN.1 DER
// ---------------------------------------------------------------------------

/// A decoded PEM-armored binary block.
final class PemBlock {
  /// Creates a PEM block with its header [label] and decoded DER [bytes].
  const PemBlock({required this.label, required this.bytes});

  /// PEM header label (e.g. `PRIVATE KEY`, `RSA PRIVATE KEY`, `CERTIFICATE`).
  final String label;

  /// Decoded binary payload of the PEM block.
  final Uint8List bytes;
}

final _pemBlockPattern = RegExp(
  r'-----BEGIN ([A-Z0-9 ]+)-----[ \t]*\r?\n([\s\S]*?)-----END \1-----',
);

/// Decodes all PEM blocks present in [pem].
List<PemBlock> decodePemBlocks(String pem) {
  final blocks = <PemBlock>[];
  for (final match in _pemBlockPattern.allMatches(pem)) {
    final label = match.group(1)!;
    final body = match.group(2)!.replaceAll(RegExp(r'\s+'), '');
    if (body.isEmpty) {
      throw CryptoException('PEM block "$label" is empty');
    }
    try {
      final decoded = base64.decode(body);
      blocks.add(PemBlock(label: label, bytes: Uint8List.fromList(decoded)));
    } on FormatException {
      throw CryptoException('PEM block "$label" contains invalid base64');
    }
  }
  return blocks;
}

/// Decodes the first PEM block matching [allowedLabels] (or any block if null).
PemBlock decodePem(String pem, {Set<String>? allowedLabels}) {
  final blocks = decodePemBlocks(pem);
  if (blocks.isEmpty) {
    throw const CryptoException('No valid PEM block found');
  }
  if (allowedLabels == null) {
    return blocks.first;
  }
  for (final block in blocks) {
    if (allowedLabels.contains(block.label)) {
      return block;
    }
  }
  final expected = (allowedLabels.toList()..sort()).join(', ');
  throw CryptoException('Expected PEM block ($expected)');
}

/// A parsed ASN.1 DER element.
final class Asn1Element {
  /// Creates a parsed ASN.1 DER element.
  const Asn1Element({
    required this.tag,
    required this.value,
    required this.totalLength,
  });

  /// ASN.1 identifier octet.
  final int tag;

  /// Content octets of the element.
  final Uint8List value;

  /// Total encoded byte length (tag + length + value).
  final int totalLength;

  /// Whether the constructed bit (0x20) is set on [tag].
  bool get isConstructed => (tag & 0x20) != 0;
}

const _tagInteger = 0x02;
const _tagBitString = 0x03;
const _tagOctetString = 0x04;
const _tagNull = 0x05;
const _tagOid = 0x06;
const _tagSequence = 0x30;
const _tagContext0Constructed = 0xa0;
const _tagContext1Constructed = 0xa1;

const _oidRsaEncryption = '1.2.840.113549.1.1.1';
const _oidEcPublicKey = '1.2.840.10045.2.1';
const _oidPrime256v1 = '1.2.840.10045.3.1.7';

Asn1Element _parseDerAt(Uint8List bytes, int offset, int end) {
  if (offset >= end) {
    throw const CryptoException('Unexpected end of ASN.1 DER input');
  }
  final tag = bytes[offset];
  if ((tag & 0x1f) == 0x1f) {
    throw const CryptoException('High-tag-number ASN.1 tags are not supported');
  }
  var pos = offset + 1;
  if (pos >= end) {
    throw const CryptoException('Truncated ASN.1 DER length');
  }
  final firstLen = bytes[pos++];
  int length;
  if ((firstLen & 0x80) == 0) {
    length = firstLen;
  } else {
    final lenBytes = firstLen & 0x7f;
    if (lenBytes == 0) {
      throw const CryptoException('Indefinite ASN.1 length is not valid DER');
    }
    if (lenBytes > 4 || pos + lenBytes > end) {
      throw const CryptoException('Invalid ASN.1 DER length field');
    }
    if (bytes[pos] == 0x00) {
      throw const CryptoException('Non-canonical ASN.1 DER length');
    }
    length = 0;
    for (var i = 0; i < lenBytes; i++) {
      length = (length << 8) | bytes[pos++];
    }
    if (length < 128) {
      throw const CryptoException('Non-minimal ASN.1 DER long-form length');
    }
  }
  if (pos + length > end) {
    throw const CryptoException('ASN.1 DER element exceeds buffer bounds');
  }
  final value = Uint8List.sublistView(bytes, pos, pos + length);
  return Asn1Element(
    tag: tag,
    value: value,
    totalLength: (pos + length) - offset,
  );
}

/// Parses a single ASN.1 DER element that spans all of [bytes].
Asn1Element parseDer(Uint8List bytes) {
  final element = _parseDerAt(bytes, 0, bytes.length);
  if (element.totalLength != bytes.length) {
    throw const CryptoException('Trailing bytes after ASN.1 DER element');
  }
  return element;
}

/// Parses all child ASN.1 DER elements contained in sequence [content].
List<Asn1Element> parseDerSequence(Uint8List content) {
  final elements = <Asn1Element>[];
  var pos = 0;
  while (pos < content.length) {
    final elem = _parseDerAt(content, pos, content.length);
    elements.add(elem);
    pos += elem.totalLength;
  }
  return elements;
}

/// Decodes an ASN.1 DER INTEGER [element] as a [BigInt].
BigInt derElementToBigInt(
  Asn1Element element, {
  bool requireNonNegative = true,
}) {
  if (element.tag != _tagInteger || element.value.isEmpty) {
    throw const CryptoException('Expected ASN.1 DER INTEGER');
  }
  final v = element.value;
  if (v.length > 1) {
    if (v[0] == 0x00 && (v[1] & 0x80) == 0) {
      throw const CryptoException('Non-minimal ASN.1 DER INTEGER padding');
    }
    if (v[0] == 0xff && (v[1] & 0x80) != 0) {
      throw const CryptoException('Non-minimal negative ASN.1 DER INTEGER');
    }
  }
  final isNegative = (v[0] & 0x80) != 0;
  if (isNegative) {
    if (requireNonNegative) {
      throw const CryptoException('Unexpected negative ASN.1 DER INTEGER');
    }
    final unsigned = _bytesToBigInt(v);
    final modulus = BigInt.one << (v.length * 8);
    return unsigned - modulus;
  }
  return _bytesToBigInt(v);
}

/// Decodes an ASN.1 DER OBJECT IDENTIFIER [element] to dotted notation.
String derElementToOid(Asn1Element element) {
  if (element.tag != _tagOid || element.value.isEmpty) {
    throw const CryptoException('Expected ASN.1 DER OBJECT IDENTIFIER');
  }
  final v = element.value;
  final subIds = <BigInt>[];
  var pos = 0;
  while (pos < v.length) {
    if (v[pos] == 0x80) {
      throw const CryptoException('Non-minimal ASN.1 OID arc encoding');
    }
    var arc = BigInt.zero;
    var finished = false;
    while (pos < v.length) {
      final b = v[pos++];
      arc = (arc << 7) | BigInt.from(b & 0x7f);
      if ((b & 0x80) == 0) {
        finished = true;
        break;
      }
    }
    if (!finished) {
      throw const CryptoException('Truncated ASN.1 OID arc');
    }
    subIds.add(arc);
  }
  final firstSubId = subIds[0];
  final forty = BigInt.from(40);
  final eighty = BigInt.from(80);
  final arcs = <BigInt>[];
  if (firstSubId < forty) {
    arcs
      ..add(BigInt.zero)
      ..add(firstSubId);
  } else if (firstSubId < eighty) {
    arcs
      ..add(BigInt.one)
      ..add(firstSubId - forty);
  } else {
    arcs
      ..add(BigInt.two)
      ..add(firstSubId - eighty);
  }
  for (var i = 1; i < subIds.length; i++) {
    arcs.add(subIds[i]);
  }
  return arcs.map((a) => a.toString()).join('.');
}

/// Encodes a non-negative [length] using minimal ASN.1 DER length octets.
Uint8List derEncodeLength(int length) {
  if (length < 0) {
    throw ArgumentError.value(length, 'length', 'must be non-negative');
  }
  if (length < 128) {
    return Uint8List.fromList(<int>[length]);
  }
  final bytes = <int>[];
  var remaining = length;
  while (remaining > 0) {
    bytes.add(remaining & 0xff);
    remaining >>= 8;
  }
  final out = Uint8List(1 + bytes.length);
  out[0] = 0x80 | bytes.length;
  for (var i = 0; i < bytes.length; i++) {
    out[1 + i] = bytes[bytes.length - 1 - i];
  }
  return out;
}

/// Wraps [content] in an ASN.1 DER TLV with identifier [tag].
Uint8List derEncodeTag(int tag, List<int> content) {
  final lenBytes = derEncodeLength(content.length);
  final out = Uint8List(1 + lenBytes.length + content.length);
  out[0] = tag & 0xff;
  out.setRange(1, 1 + lenBytes.length, lenBytes);
  out.setRange(1 + lenBytes.length, out.length, content);
  return out;
}

/// Encodes a non-negative [BigInt] as a minimal ASN.1 DER INTEGER.
Uint8List derEncodeInteger(BigInt value) {
  if (value.isNegative) {
    throw ArgumentError.value(value, 'value', 'must be non-negative');
  }
  if (value == BigInt.zero) {
    return derEncodeTag(_tagInteger, const <int>[0x00]);
  }
  final byteCount = (value.bitLength + 7) ~/ 8;
  final raw = _bigIntToBytes(value, byteCount);
  if ((raw[0] & 0x80) != 0) {
    final padded = Uint8List(raw.length + 1);
    padded[0] = 0x00;
    padded.setRange(1, padded.length, raw);
    return derEncodeTag(_tagInteger, padded);
  }
  return derEncodeTag(_tagInteger, raw);
}

/// Encodes [items] as an ASN.1 DER SEQUENCE.
Uint8List derEncodeSequence(List<Uint8List> items) {
  var total = 0;
  for (final item in items) {
    total += item.length;
  }
  final body = Uint8List(total);
  var offset = 0;
  for (final item in items) {
    body.setRange(offset, offset + item.length, item);
    offset += item.length;
  }
  return derEncodeTag(_tagSequence, body);
}

/// Converts a 64-byte IEEE P1363 `(r || s)` ECDSA signature to ASN.1 DER.
Uint8List ecdsaRawToDer(Uint8List rawSignature64) {
  if (rawSignature64.length != 64) {
    throw const CryptoException(
      'IEEE P1363 P-256 signature must be exactly 64 bytes',
    );
  }
  final r = _bytesToBigInt(Uint8List.sublistView(rawSignature64, 0, 32));
  final s = _bytesToBigInt(Uint8List.sublistView(rawSignature64, 32, 64));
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
  if (seq.tag != _tagSequence) {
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
  final rBytes = _bigIntToBytes(r, coordinateLength);
  final sBytes = _bigIntToBytes(s, coordinateLength);
  final out = Uint8List(coordinateLength * 2)
    ..setRange(0, coordinateLength, rBytes)
    ..setRange(coordinateLength, coordinateLength * 2, sBytes);
  return out;
}

// ---------------------------------------------------------------------------
// RSA Private Key & RS256
// ---------------------------------------------------------------------------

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
    if (root.tag != _tagSequence) {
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
    if (root.tag != _tagSequence) {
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
    if (fields[1].tag != _tagSequence) {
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
    if (fields[2].tag != _tagOctetString) {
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

  bool get _hasCrt =>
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

Uint8List _emsaPkcs1V15Sha256(Uint8List message, int emLen) {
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
      publicExponent < _bigIntThree ||
      publicExponent.isEven ||
      publicExponent >= modulus) {
    return false;
  }
  final k = (modulus.bitLength + 7) ~/ 8;
  if (signature.length != k || k < _sha256DigestInfoPrefix.length + 32 + 11) {
    return false;
  }
  final s = _bytesToBigInt(signature);
  if (s >= modulus) {
    return false;
  }
  final m = s.modPow(publicExponent, modulus);
  final decoded = _bigIntToBytes(m, k);
  final expected = _emsaPkcs1V15Sha256(message, k);
  return constantTimeEquals(decoded, expected);
}

// ---------------------------------------------------------------------------
// NIST P-256 (secp256r1) & RFC 6979 ECDSA
// ---------------------------------------------------------------------------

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

final _bigIntThree = BigInt.from(3);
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
      (_bigIntThree * ((pt.x - delta) % p) * ((pt.x + delta) % p)) % p;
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
    ..setRange(1, 33, _bigIntToBytes(x, 32))
    ..setRange(33, 65, _bigIntToBytes(y, 32));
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
        if (paramElem.tag != _tagOid) {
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
    if (root.tag != _tagSequence) {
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
    if (fields[1].tag != _tagOctetString ||
        fields[1].value.isEmpty ||
        fields[1].value.length > 32) {
      throw const CryptoException('Invalid SEC1 P-256 private key scalar');
    }
    final scalar = _bytesToBigInt(fields[1].value);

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
    if (root.tag != _tagSequence) {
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
    if (fields[1].tag != _tagSequence) {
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
    if (fields[2].tag != _tagOctetString) {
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

Uint8List _hmacSha256(Uint8List key, List<int> data) =>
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
  final prk = _hmacSha256(salt, ikm);
  final out = Uint8List(length);
  var block = Uint8List(0);
  for (var i = 1, offset = 0; offset < length; i++, offset += hashLen) {
    block = _hmacSha256(prk, [...block, ...info, i]);
    out.setRange(offset, min(offset + hashLen, length), block);
  }
  return out;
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
  final z1 = _bytesToBigInt(h1);
  final z2 = z1 >= _p256N ? z1 - _p256N : z1;

  final xOctets = _bigIntToBytes(privateScalar, 32);
  final hOctets = _bigIntToBytes(z2, 32);

  // RFC 6979 Section 3.2 steps b..g
  var v = Uint8List(32)..fillRange(0, 32, 0x01);
  var kKey = Uint8List(32);

  kKey = _hmacSha256(
    kKey,
    _concatBytes(<List<int>>[
      v,
      const <int>[0x00],
      xOctets,
      hOctets,
    ]),
  );
  v = _hmacSha256(kKey, v);
  kKey = _hmacSha256(
    kKey,
    _concatBytes(<List<int>>[
      v,
      const <int>[0x01],
      xOctets,
      hOctets,
    ]),
  );
  v = _hmacSha256(kKey, v);

  // Step h: generate candidate nonces until a valid (r, s) is found.
  while (true) {
    v = _hmacSha256(kKey, v);
    final k = _bytesToBigInt(v);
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
              ..setRange(0, 32, _bigIntToBytes(r, 32))
              ..setRange(32, 64, _bigIntToBytes(s, 32));
            return out;
          }
        }
      }
    }
    kKey = _hmacSha256(
      kKey,
      _concatBytes(<List<int>>[
        v,
        const <int>[0x00],
      ]),
    );
    v = _hmacSha256(kKey, v);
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
  final qx = _bytesToBigInt(
    Uint8List.sublistView(publicKeyUncompressed, 1, 33),
  );
  final qy = _bytesToBigInt(
    Uint8List.sublistView(publicKeyUncompressed, 33, 65),
  );
  if (!_isOnP256Curve(qx, qy)) {
    return false;
  }
  final r = _bytesToBigInt(Uint8List.sublistView(rawSignature64, 0, 32));
  final s = _bytesToBigInt(Uint8List.sublistView(rawSignature64, 32, 64));
  if (r < BigInt.one || r >= _p256N || s < BigInt.one || s >= _p256N) {
    return false;
  }
  final e = _bytesToBigInt(crypto.sha256.convert(message).bytes);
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

// ---------------------------------------------------------------------------
// JWT Signing Seam & Implementations
// ---------------------------------------------------------------------------

/// Injectable signing seam for JSON Web Tokens (JWS compact serialization).
abstract interface class JwtSigner {
  /// JWA `alg` header identifier (e.g. `RS256`, `ES256`).
  String get algorithm;

  /// Signs the ASCII signing input bytes (`base64url(header).base64url(body)`).
  Uint8List sign(Uint8List data);
}

/// Builds a compact JWS (`header.payload.signature`) signed by [signer].
///
/// If [header] omits `'alg'`, `signer.algorithm` is added automatically.
/// Throws [ArgumentError] if [header] specifies a conflicting `'alg'`.
String buildJwt({
  required Map<String, Object?> header,
  required Map<String, Object?> payload,
  required JwtSigner signer,
}) {
  final effectiveHeader = Map<String, Object?>.of(header);
  if (effectiveHeader.containsKey('alg')) {
    if (effectiveHeader['alg'] != signer.algorithm) {
      throw ArgumentError(
        'JWT header alg "${effectiveHeader['alg']}" does not match signer '
        'algorithm "${signer.algorithm}"',
      );
    }
  } else {
    effectiveHeader['alg'] = signer.algorithm;
  }
  final encodedHeader = base64UrlNoPaddingEncode(
    utf8.encode(jsonEncode(effectiveHeader)),
  );
  final encodedPayload = base64UrlNoPaddingEncode(
    utf8.encode(jsonEncode(payload)),
  );
  final signingInput = '$encodedHeader.$encodedPayload';
  final signature = signer.sign(Uint8List.fromList(utf8.encode(signingInput)));
  return '$signingInput.${base64UrlNoPaddingEncode(signature)}';
}

/// Pure-Dart RSASSA-PKCS1-v1_5 SHA-256 (`RS256`) JWT signer.
final class Rs256JwtSigner implements JwtSigner {
  /// Creates an `RS256` signer backed by [privateKey].
  Rs256JwtSigner(this.privateKey);

  /// Parses an RSA private key from PKCS#1 or PKCS#8 [pem].
  factory Rs256JwtSigner.fromPem(String pem) =>
      Rs256JwtSigner(RsaPrivateKey.fromPem(pem));

  /// Underlying RSA private key.
  final RsaPrivateKey privateKey;

  @override
  String get algorithm => 'RS256';

  @override
  Uint8List sign(Uint8List data) {
    final k = privateKey.modulusByteLength;
    final em = _emsaPkcs1V15Sha256(data, k);
    final m = _bytesToBigInt(em);

    BigInt s;
    if (privateKey._hasCrt) {
      final p = privateKey.prime1!;
      final q = privateKey.prime2!;
      final dP = privateKey.exponent1!;
      final dQ = privateKey.exponent2!;
      final qInv = privateKey.coefficient!;

      final s1 = (m % p).modPow(dP, p);
      final s2 = (m % q).modPow(dQ, q);
      final h = (qInv * ((s1 - s2) % p)) % p;
      s = s2 + h * q;

      // Fault-check CRT output against bounds and public exponent.
      if (s.isNegative ||
          s >= privateKey.modulus ||
          s.modPow(privateKey.publicExponent, privateKey.modulus) != m) {
        s = m.modPow(privateKey.privateExponent, privateKey.modulus);
      }
    } else {
      s = m.modPow(privateKey.privateExponent, privateKey.modulus);
    }
    return _bigIntToBytes(s, k);
  }
}

/// Pure-Dart ECDSA P-256 SHA-256 (`ES256`) JWT signer with RFC 6979 nonces.
final class Es256JwtSigner implements JwtSigner {
  /// Creates an `ES256` signer backed by [privateKey].
  Es256JwtSigner(this.privateKey);

  /// Parses a NIST P-256 private key from PKCS#8 (`.p8`) or SEC1 [pem].
  factory Es256JwtSigner.fromPem(String pem) =>
      Es256JwtSigner(EcPrivateKey.fromPem(pem));

  /// Underlying NIST P-256 private key.
  final EcPrivateKey privateKey;

  @override
  String get algorithm => 'ES256';

  @override
  Uint8List sign(Uint8List data) =>
      ecdsaP256SignDeterministic(privateKey.privateScalar, data);
}

// ---------------------------------------------------------------------------
// PBKDF2-HMAC-SHA256
// ---------------------------------------------------------------------------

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

int _readUint32Be(Uint8List bytes, int offset) =>
    ((bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3]) &
    0xffffffff;

void _writeUint32Be(Uint8List bytes, int offset, int value) {
  bytes[offset] = (value >>> 24) & 0xff;
  bytes[offset + 1] = (value >>> 16) & 0xff;
  bytes[offset + 2] = (value >>> 8) & 0xff;
  bytes[offset + 3] = value & 0xff;
}

void _writeUint64BitLenBe(Uint8List bytes, int offset, int byteLength) {
  final bitLength = byteLength * 8;
  final high = bitLength ~/ 0x100000000;
  final low = bitLength & 0xffffffff;
  _writeUint32Be(bytes, offset, high);
  _writeUint32Be(bytes, offset + 4, low);
}

void _gf128MulInPlace(Uint8List x, Uint8List h) {
  var v0 = _readUint32Be(h, 0);
  var v1 = _readUint32Be(h, 4);
  var v2 = _readUint32Be(h, 8);
  var v3 = _readUint32Be(h, 12);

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

  _writeUint32Be(x, 0, z0);
  _writeUint32Be(x, 4, z1);
  _writeUint32Be(x, 8, z2);
  _writeUint32Be(x, 12, z3);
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
  final next = (_readUint32Be(counterBlock, 12) + 1) & 0xffffffff;
  _writeUint32Be(counterBlock, 12, next);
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

// ---------------------------------------------------------------------------
// VaultCipher Seam, Aes256GcmCipher, FastlaneMatchCipher
// ---------------------------------------------------------------------------

/// Injectable symmetric encryption seam for signing/certificate vaults.
abstract interface class VaultCipher {
  /// Encrypts [plaintext] under [passphrase].
  Uint8List encrypt(Uint8List plaintext, String passphrase);

  /// Decrypts [ciphertext] under [passphrase].
  Uint8List decrypt(Uint8List ciphertext, String passphrase);
}

Uint8List _randomBytes(Random random, int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = random.nextInt(256);
  }
  return out;
}

/// The PBKDF2 a [VaultFormat] derives its master key with.
typedef Pbkdf2 =
    Uint8List Function(
      Uint8List password,
      Uint8List salt, {
      required int iterations,
      required int keyLength,
    });

/// The encrypted format of a certificate vault, version 2.
///
/// The vault has one header, [headerPath]:
/// `'XSHH'(4) || version(1) || iterations(4 BE) || salt(32) || hmac(32)`.
/// PBKDF2-HMAC-SHA256 of the passphrase with that salt is the master key, run
/// once however many files there are. The HMAC, under a key HKDF makes from
/// the master key, covers everything before it, so only somebody who knows the
/// passphrase can write a header that is accepted.
///
/// Every other file is
/// `'XSHP'(4) || version(1) || 0x00 || salt(32) || ciphertext || tag(16)`:
/// AES-256-GCM under a key and nonce that HKDF makes from the master key and
/// the salt of this one file, with the bytes before the ciphertext and the
/// path of the file as additional data.
final class VaultFormat {
  /// Creates a [VaultFormat] that gives a new vault [iterations] of PBKDF2.
  ///
  /// An existing vault is read with the count its header names, from
  /// [minIterations] to [maxIterations]. `deriveMasterKey` replaces PBKDF2,
  /// to watch how often it runs.
  VaultFormat({
    this.iterations = defaultIterations,
    Random? random,
    this._deriveMasterKey = pbkdf2HmacSha256,
  }) : _random = random ?? Random.secure() {
    if (iterations < 1 || iterations > maxIterations) {
      throw ArgumentError.value(
        iterations,
        'iterations',
        'must be between 1 and $maxIterations',
      );
    }
  }

  /// Default PBKDF2-HMAC-SHA256 iteration count (OWASP 2023+ recommendation).
  static const defaultIterations = 210000;

  /// The most PBKDF2 iterations a header may ask for.
  static const maxIterations = 10000000;

  /// The format version of the header and of every file.
  static const version = 2;

  /// Vault-relative path of the header.
  static const headerPath = 'xtask_vault.header';

  /// The first bytes of an encrypted file (`XSHP`).
  static const fileMagic = <int>[0x58, 0x53, 0x48, 0x50];

  /// The first bytes of the header (`XSHH`).
  static const headerMagic = <int>[0x58, 0x53, 0x48, 0x48];

  static const _saltLength = 32;
  static const _macLength = 32;
  static const int _macOffset = 4 + 1 + 4 + _saltLength;
  static const int _headerLength = _macOffset + _macLength;

  /// PBKDF2-HMAC-SHA256 iterations of a vault this format creates.
  final int iterations;
  final Random _random;
  final Pbkdf2 _deriveMasterKey;

  /// The fewest PBKDF2 iterations a header may name: [defaultIterations], or
  /// [iterations] where the caller chose fewer.
  int get minIterations => min(iterations, defaultIterations);

  /// The format version an encrypted file says it has, or `null` if [data] is
  /// not such a file.
  static int? fileVersion(Uint8List data) {
    if (data.length <= fileMagic.length || !_startsWith(data, fileMagic)) {
      return null;
    }
    return data[fileMagic.length];
  }

  /// The header of a new vault under [passphrase], and the key that goes with
  /// it.
  (Uint8List, VaultKey) createKey(String passphrase) {
    final salt = _randomBytes(_random, _saltLength);
    final header = Uint8List(_headerLength)..setRange(0, 4, headerMagic);
    header[4] = version;
    _writeUint32Be(header, 5, iterations);
    header.setRange(9, _macOffset, salt);
    final master = _master(passphrase, salt, iterations);
    header.setRange(_macOffset, _headerLength, _headerMac(master, header));
    return (header, VaultKey._(master, _random));
  }

  /// The key of the vault whose header is [header].
  ///
  /// Throws [CryptoException] for a header that is damaged, of another format
  /// or outside the accepted iteration counts — all before deriving anything —
  /// and for a passphrase the header was not written with.
  VaultKey openKey(Uint8List header, String passphrase) {
    const restore = "restore `$headerPath` from the vault's git history";
    if (header.length <= 4 || !_startsWith(header, headerMagic)) {
      throw const CryptoException(
        'the certificate vault header is damaged: $restore',
      );
    }
    if (header[4] != version) {
      throw CryptoException(
        'the certificate vault header names vault format ${header[4]}, and '
        'this version of xtask_ship reads format $version: update xtask_ship, '
        'or $restore',
      );
    }
    if (header.length != _headerLength) {
      throw const CryptoException(
        'the certificate vault header is damaged: $restore',
      );
    }
    final count = _readUint32Be(header, 5);
    if (count < minIterations || count > maxIterations) {
      throw CryptoException(
        'the certificate vault header asks for $count PBKDF2 iterations, and '
        '$minIterations to $maxIterations are accepted: $restore',
      );
    }
    final salt = Uint8List.sublistView(header, 9, _macOffset);
    final master = _master(passphrase, salt, count);
    if (!constantTimeEquals(
      _headerMac(master, header),
      Uint8List.sublistView(header, _macOffset),
    )) {
      // A wrong passphrase and an altered salt or count cannot be told apart:
      // either one gives another key.
      throw const CryptoException(
        'wrong passphrase for the certificate vault: check the passphrase '
        'secret. If it is right, the vault header was altered: $restore',
      );
    }
    return VaultKey._(master, _random);
  }

  Uint8List _master(String passphrase, Uint8List salt, int count) =>
      _deriveMasterKey(
        Uint8List.fromList(utf8.encode(passphrase)),
        salt,
        iterations: count,
        keyLength: 32,
      );

  static Uint8List _headerMac(Uint8List master, Uint8List header) {
    final macKey = hkdfSha256(
      ikm: master,
      salt: Uint8List(0),
      info: ascii.encode('xtask-ship vault v2 header'),
      length: 32,
    );
    return _hmacSha256(macKey, Uint8List.sublistView(header, 0, _macOffset));
  }

  static bool _startsWith(Uint8List data, List<int> magic) {
    for (var i = 0; i < magic.length; i++) {
      if (data[i] != magic[i]) {
        return false;
      }
    }
    return true;
  }
}

/// The master key of one vault, made by [VaultFormat].
final class VaultKey {
  VaultKey._(this._master, this._random);

  static const _saltOffset = 6;
  static const int _headerLength = _saltOffset + VaultFormat._saltLength;
  static const _tagLength = 16;

  final Uint8List _master;
  final Random _random;

  /// Encrypts [plaintext] as the file at [path], the vault-relative path with
  /// `/` separators on every platform.
  Uint8List seal(Uint8List plaintext, String path) {
    final salt = _randomBytes(_random, VaultFormat._saltLength);
    // The byte after the version stays zero: it keeps git from taking a file
    // for text and rewriting its line endings.
    final header = Uint8List(_headerLength)
      ..setRange(0, 4, VaultFormat.fileMagic)
      ..setRange(_saltOffset, _headerLength, salt);
    header[4] = VaultFormat.version;
    final (key, nonce) = _fileKey(salt);
    final result = aes256GcmEncrypt(
      key: key,
      iv: nonce,
      plaintext: plaintext,
      aad: _aad(header, path),
    );
    return Uint8List.fromList([...header, ...result.ciphertext, ...result.tag]);
  }

  /// Decrypts [sealed], the file at [path].
  Uint8List open(Uint8List sealed, String path) {
    if (VaultFormat.fileVersion(sealed) != VaultFormat.version ||
        sealed.length < _headerLength + _tagLength) {
      throw const CryptoException(
        'it is not a whole file of this vault format: restore it from the '
        "vault's git history",
      );
    }
    final header = Uint8List.sublistView(sealed, 0, _headerLength);
    final (key, nonce) = _fileKey(
      Uint8List.sublistView(header, _saltOffset),
    );
    final bodyEnd = sealed.length - _tagLength;
    try {
      return aes256GcmDecrypt(
        key: key,
        iv: nonce,
        ciphertext: Uint8List.sublistView(sealed, _headerLength, bodyEnd),
        tag: Uint8List.sublistView(sealed, bodyEnd),
        aad: _aad(header, path),
      );
    } on CryptoException {
      // The header was accepted, so the passphrase is not what is wrong.
      throw const CryptoException(
        'it was altered, damaged or moved here from another path (the '
        "passphrase is right): restore it from the vault's git history",
      );
    }
  }

  /// The AES key and GCM nonce of the file sealed with [salt].
  ///
  /// The nonce cannot repeat under a key: [seal] draws 256 new random bits of
  /// salt every time, so each key and nonce encrypt one message only.
  (Uint8List, Uint8List) _fileKey(Uint8List salt) {
    final material = hkdfSha256(
      ikm: _master,
      salt: salt,
      info: ascii.encode('xtask-ship vault v2 file'),
      length: 44,
    );
    return (
      Uint8List.sublistView(material, 0, 32),
      Uint8List.sublistView(material, 32),
    );
  }

  static Uint8List _aad(Uint8List header, String path) =>
      Uint8List.fromList([...header, ...utf8.encode(path)]);

  @override
  String toString() => 'VaultKey(<redacted>)';
}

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
    final salt = _randomBytes(_random ?? Random.secure(), 8);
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
    final salt = _randomBytes(_random ?? Random.secure(), saltLength);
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

// ---------------------------------------------------------------------------
// Secure Password Generation
// ---------------------------------------------------------------------------

const _passwordAlphabet =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';

/// Generates a cryptographically secure alphanumeric password of [length].
///
/// The alphabet contains only ASCII letters and digits so generated passwords
/// are URL-safe and free of POSIX shell or Windows batch metacharacters
/// (`& | % ^ $ ! " ' \ /`).
String generateSecurePassword({int length = 32, Random? random}) {
  if (length < 1) {
    throw ArgumentError.value(length, 'length', 'must be at least 1');
  }
  final rng = random ?? Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < length; i++) {
    buf.write(_passwordAlphabet[rng.nextInt(_passwordAlphabet.length)]);
  }
  return buf.toString();
}
