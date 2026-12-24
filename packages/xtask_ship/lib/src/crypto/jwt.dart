import 'dart:convert';
import 'dart:typed_data';

import 'common.dart';
import 'p256.dart';
import 'rsa.dart';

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
    final em = internalEmsaPkcs1V15Sha256(data, k);
    final m = internalBytesToBigInt(em);

    BigInt s;
    if (privateKey.internalHasCrt) {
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
    return internalBigIntToBytes(s, k);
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
