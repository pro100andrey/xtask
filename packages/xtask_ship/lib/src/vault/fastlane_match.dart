/// How a decrypted fastlane `match` payload is recognised.
library;

import 'dart:convert';
import 'dart:typed_data';

final _pemHeaderPattern = RegExp('-----BEGIN [A-Z0-9 ]+-----');

final _xmlElementPattern = RegExp(
  r'^<[A-Za-z_][A-Za-z0-9_.:-]*[\s>/].*</[A-Za-z_][A-Za-z0-9_.:-]*>$',
  dotAll: true,
);

bool looksLikeValidFastlanePayload(Uint8List bytes) {
  if (bytes.isEmpty) {
    return false;
  }
  if (_looksLikeAsn1Sequence(bytes)) {
    return true;
  }
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    return false;
  }
  final trimmed = text.startsWith('\uFEFF')
      ? text.substring(1).trim()
      : text.trim();
  if (trimmed.isEmpty || _hasDisallowedTextControl(trimmed)) {
    return false;
  }
  if (_pemHeaderPattern.hasMatch(trimmed) && trimmed.contains('-----END ')) {
    return true;
  }
  if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
      (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
    try {
      jsonDecode(trimmed);
      return true;
    } on FormatException {
      return false;
    }
  }
  if ((trimmed.startsWith('<?xml') ||
          trimmed.startsWith('<!DOCTYPE plist') ||
          trimmed.startsWith('<plist') ||
          _xmlElementPattern.hasMatch(trimmed)) &&
      trimmed.endsWith('>')) {
    return true;
  }
  return false;
}

bool _looksLikeAsn1Sequence(Uint8List bytes) {
  // DER/BER X.509 certificate (.cer), PKCS#12 (.p12), DER private key, or
  // CMS/PKCS#7 provisioning profile (.mobileprovision / .provisionprofile).
  if (bytes.length < 4 || bytes[0] != 0x30) {
    return false;
  }
  final lenOctet = bytes[1];
  if (lenOctet == 0x80) {
    // Indefinite-length BER SEQUENCE terminated by EOC (0x00 0x00).
    final innerTag = bytes[2];
    final validInner = innerTag == 0x02 || innerTag == 0x06 || innerTag == 0x30;
    return validInner &&
        bytes[bytes.length - 2] == 0x00 &&
        bytes[bytes.length - 1] == 0x00;
  }
  if ((lenOctet & 0x80) == 0) {
    return 2 + lenOctet == bytes.length;
  }
  final lenBytes = lenOctet & 0x7f;
  if (lenBytes < 1 || lenBytes > 4 || 2 + lenBytes > bytes.length) {
    return false;
  }
  if (bytes[2] == 0x00) {
    return false;
  }
  var contentLen = 0;
  for (var i = 0; i < lenBytes; i++) {
    contentLen = (contentLen << 8) | bytes[2 + i];
  }
  return 2 + lenBytes + contentLen == bytes.length;
}

bool _hasDisallowedTextControl(String text) {
  for (final codeUnit in text.codeUnits) {
    if (codeUnit < 0x20 &&
        codeUnit != 0x09 &&
        codeUnit != 0x0A &&
        codeUnit != 0x0D) {
      return true;
    }
  }
  return false;
}
