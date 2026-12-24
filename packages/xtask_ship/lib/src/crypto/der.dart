import 'dart:convert';
import 'dart:typed_data';

import 'common.dart';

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
const internalTagOctetString = 0x04;
const internalTagOid = 0x06;
const internalTagSequence = 0x30;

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
    final unsigned = internalBytesToBigInt(v);
    final modulus = BigInt.one << (v.length * 8);
    return unsigned - modulus;
  }
  return internalBytesToBigInt(v);
}

/// Decodes an ASN.1 DER OBJECT IDENTIFIER [element] to dotted notation.
String derElementToOid(Asn1Element element) {
  if (element.tag != internalTagOid || element.value.isEmpty) {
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
  final raw = internalBigIntToBytes(value, byteCount);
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
  return derEncodeTag(internalTagSequence, body);
}

/// The key inside a PKCS#8 `PrivateKeyInfo`: the content of its OCTET STRING.
///
/// [checkAlgorithm] is given the fields of the AlgorithmIdentifier and throws
/// for one that is not the caller's, before the key body is looked at.
/// [notSequence] is the message for a [der] that is not a SEQUENCE.
Uint8List internalPkcs8KeyBody(
  Uint8List der, {
  required String notSequence,
  required void Function(List<Asn1Element> algFields) checkAlgorithm,
}) {
  final root = parseDer(der);
  if (root.tag != internalTagSequence) {
    throw CryptoException(notSequence);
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
  checkAlgorithm(parseDerSequence(fields[1].value));
  if (fields[2].tag != internalTagOctetString) {
    throw const CryptoException('Expected OCTET STRING for PKCS#8 key body');
  }
  return fields[2].value;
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
