/// The service account and the bearer tokens of the Google Play API.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;

import '../secret.dart';
import 'client.dart';

/// OAuth 2.0 scope required for the Google Play Developer Publishing API.
const googlePlayPublisherScope =
    'https://www.googleapis.com/auth/androidpublisher';

/// OAuth 2.0 grant type for RFC 7523 service account JWT bearer assertions.
const googleJwtBearerGrantType = 'urn:ietf:params:oauth:grant-type:jwt-bearer';

final whitespacePattern = RegExp(r'\s');

final class CachedAccessToken {
  const CachedAccessToken({
    required this.token,
    required this.issuedAtSeconds,
    required this.expiresAtSeconds,
  });

  final String token;
  final int issuedAtSeconds;
  final int expiresAtSeconds;
}

final class ParsedServiceAccount {
  const ParsedServiceAccount({
    required this.clientEmail,
    required this.privateKeyPem,
    required this.tokenUri,
    required this.cacheKey,
    this.privateKeyId,
  });

  final String clientEmail;
  final String privateKeyPem;
  final Uri tokenUri;
  final String cacheKey;
  final String? privateKeyId;
}

ParsedServiceAccount parseServiceAccountJson(
  String rawJson, {
  required Set<String> allowedTokenHosts,
}) {
  final Object? decoded;
  try {
    decoded = jsonDecode(rawJson);
  } on FormatException {
    throw const SecretException(
      'Google Play service account credentials must be valid JSON',
    );
  }
  if (decoded is! Map<String, Object?>) {
    throw const SecretException(
      'Google Play service account credentials must be a JSON object',
    );
  }
  if (decoded['type'] case final String type when type != 'service_account') {
    throw SecretException(
      'expected Google service account JSON (`type: service_account`), got '
      '`$type`',
    );
  }

  final rawEmail = decoded['client_email'];
  if (rawEmail is! String ||
      rawEmail.trim().isEmpty ||
      rawEmail.contains('\n') ||
      rawEmail.contains('\r')) {
    throw const SecretException(
      'Google Play service account JSON is missing a valid `client_email`',
    );
  }
  final clientEmail = rawEmail.trim();

  final rawKey = decoded['private_key'];
  if (rawKey is! String || rawKey.trim().isEmpty) {
    throw const SecretException(
      'Google Play service account JSON is missing a valid `private_key`',
    );
  }

  final Uri tokenUri;
  final rawTokenUri = decoded['token_uri'];
  if (rawTokenUri == null) {
    tokenUri = GooglePlayClient.defaultTokenUri;
  } else if (rawTokenUri is String && rawTokenUri.trim().isNotEmpty) {
    final trimmedUri = rawTokenUri.trim();
    if (trimmedUri.contains('\r') ||
        trimmedUri.contains('\n') ||
        trimmedUri.contains('\x00')) {
      throw const SecretException(
        'Google Play service account `token_uri` must be a valid HTTPS URI',
      );
    }
    final parsed = Uri.tryParse(trimmedUri);
    if (parsed == null ||
        !parsed.isAbsolute ||
        parsed.scheme != 'https' ||
        parsed.host.isEmpty ||
        parsed.userInfo.isNotEmpty ||
        parsed.hasFragment) {
      throw const SecretException(
        'Google Play service account `token_uri` must be an absolute HTTPS '
        'URI without embedded credentials or fragments',
      );
    }
    tokenUri = parsed;
  } else {
    throw const SecretException(
      'Google Play service account `token_uri` must be a valid HTTPS URI',
    );
  }
  if (!allowedTokenHosts.contains(tokenUri.host.toLowerCase())) {
    throw SecretException(
      'Google Play service account `token_uri` host `${tokenUri.host}` is not '
      'in `allowedTokenHosts`',
    );
  }

  String? privateKeyId;
  if (decoded['private_key_id'] case final String rawKid) {
    final trimmed = rawKid.trim();
    if (trimmed.isNotEmpty &&
        !trimmed.contains('\n') &&
        !trimmed.contains('\r')) {
      privateKeyId = trimmed;
    }
  }

  final keyDigest = crypto.sha256
      .convert(utf8.encode('$clientEmail\x00$tokenUri\x00$rawKey'))
      .toString();

  return ParsedServiceAccount(
    clientEmail: clientEmail,
    privateKeyPem: rawKey,
    tokenUri: tokenUri,
    cacheKey: keyDigest,
    privateKeyId: privateKeyId,
  );
}

bool isValidBearerToken(String token) =>
    token.isNotEmpty &&
    !token.contains('\r') &&
    !token.contains('\n') &&
    !token.contains('\x00') &&
    !whitespacePattern.hasMatch(token);
