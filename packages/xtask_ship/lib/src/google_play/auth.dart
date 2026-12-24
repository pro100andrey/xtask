/// The service account and the bearer tokens of the Google Play API.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:xtask/xtask.dart';

import '../common/http_transport.dart';
import '../common/oauth_token.dart';
import '../common/platform.dart';
import '../common/redaction.dart';
import '../common/secret.dart';
import '../crypto/common.dart';
import '../crypto/jwt.dart';
import 'client.dart';
import 'config.dart';
import 'errors.dart';

/// OAuth 2.0 scope required for the Google Play Developer Publishing API.
const googlePlayPublisherScope =
    'https://www.googleapis.com/auth/androidpublisher';

/// OAuth 2.0 grant type for RFC 7523 service account JWT bearer assertions.
const googleJwtBearerGrantType = 'urn:ietf:params:oauth:grant-type:jwt-bearer';

final whitespacePattern = RegExp(r'\s');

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

/// The bearer tokens of the targets: one read from the secret, or one that a
/// service account key is exchanged for and that is kept while it lasts.
final class PlayAccess {
  /// Creates a [PlayAccess] with nothing exchanged yet.
  PlayAccess({
    required this.transport,
    required this.signerFactory,
    required this.now,
    required this.allowedTokenHosts,
    required this.maxAttempts,
    required this.sleep,
  });

  /// As [GooglePlayClient.transport].
  final ShipHttpTransport transport;

  /// Signs the assertion with the key of a service account.
  final JwtSigner Function(String pem) signerFactory;

  /// The clock of the token lifetime.
  final DateTime Function() now;

  /// As [GooglePlayClient.allowedTokenHosts].
  final Set<String> allowedTokenHosts;

  /// As [GooglePlayClient.maxAttempts].
  final int maxAttempts;

  /// As [GooglePlayClient.sleep].
  final Future<void> Function(Duration delay)? sleep;

  /// The token of each service account, by [ParsedServiceAccount.cacheKey].
  final _tokens = <String, OAuthTokenHolder>{};

  /// The token for [auth], as [GooglePlayClient.resolveAccessToken] says.
  Future<String> resolve(
    VerbContext context,
    GooglePlayAuth auth, {
    ShipHost? host,
  }) async {
    final token = await tokenGetter(context, auth, host ?? ShipHost.current());
    return token();
  }

  /// Reads the secret of [auth] now; what answers the token of each request
  /// exchanges a service account key only when a request asks.
  Future<Future<String> Function()> tokenGetter(
    VerbContext context,
    GooglePlayAuth auth,
    ShipHost host,
  ) async {
    switch (auth) {
      case OAuthTokenPlayAuth():
        final token = await _resolveDirectOAuthToken(context, auth, host);
        return () => Future<String>.value(token);
      case ServiceAccountPlayAuth():
        final creds = await _resolveServiceAccount(context, auth, host);
        return () => _exchangeOrGetCachedToken(context, creds, host);
    }
  }

  Future<String> _resolveDirectOAuthToken(
    VerbContext context,
    OAuthTokenPlayAuth auth,
    ShipHost host,
  ) async {
    final raw = await resolveSecretString(
      context,
      auth.accessToken,
      host: host,
    );
    final token = raw.trim();
    if (!isValidBearerToken(token)) {
      throw const SecretException(
        'Google Play OAuth access token must be a non-empty single token '
        'without whitespace',
      );
    }
    emitCiMask(context, token, host: host);
    return token;
  }

  /// Reads the service account and registers its private key with the masking
  /// of the CI, which knows the secret as the JSON it is stored as and none of
  /// the lines of the key decoded from it.
  Future<ParsedServiceAccount> _resolveServiceAccount(
    VerbContext context,
    ServiceAccountPlayAuth auth,
    ShipHost host,
  ) async {
    final rawJson = await resolveSecretString(
      context,
      auth.serviceAccountJson,
      host: host,
    );
    final creds = parseServiceAccountJson(
      rawJson,
      allowedTokenHosts: allowedTokenHosts,
    );
    emitCiMask(context, creds.privateKeyPem, host: host);
    return creds;
  }

  Future<String> _exchangeOrGetCachedToken(
    VerbContext context,
    ParsedServiceAccount creds,
    ShipHost host,
  ) => _tokens
      .putIfAbsent(
        creds.cacheKey,
        () => OAuthTokenHolder(
          now: now,
          leeway: const Duration(
            seconds: GooglePlayClient.refreshLeewaySeconds,
          ),
        ),
      )
      .get((askedAt) => _exchange(context, creds, host, askedAt));

  Future<({String token, Duration lifetime})> _exchange(
    VerbContext context,
    ParsedServiceAccount creds,
    ShipHost host,
    DateTime askedAt,
  ) async {
    final nowSeconds = askedAt.millisecondsSinceEpoch ~/ 1000;

    final JwtSigner signer;
    try {
      signer = signerFactory(creds.privateKeyPem);
    } on CryptoException catch (error) {
      throw SecretException(
        'invalid Google Play service account private key: ${error.message}',
      );
    }
    if (signer.algorithm != 'RS256') {
      throw ArgumentError.value(
        signer.algorithm,
        'signerFactory',
        'Google Play service account OAuth2 requires an RS256 JwtSigner',
      );
    }

    final expSeconds = nowSeconds + GooglePlayClient.assertionLifetimeSeconds;
    final assertion = buildJwt(
      header: <String, Object?>{
        'alg': 'RS256',
        'typ': 'JWT',
        'kid': ?creds.privateKeyId,
      },
      payload: <String, Object?>{
        'iss': creds.clientEmail,
        'scope': googlePlayPublisherScope,
        'aud': creds.tokenUri.toString(),
        'iat': nowSeconds,
        'exp': expSeconds,
      },
      signer: signer,
    );

    final response = await postOAuthForm(
      context,
      transport,
      creds.tokenUri,
      {'grant_type': googleJwtBearerGrantType, 'assertion': assertion},
      maxAttempts: maxAttempts,
      sleep: sleep,
      now: now,
    );

    if (!response.isSuccess) {
      final detail = parseOAuthError(response);
      final sanitized = redactSecrets(
        detail == null
            ? 'Google OAuth2 token exchange failed with HTTP '
                  '${response.statusCode}'
            : 'Google OAuth2 token exchange failed (HTTP '
                  '${response.statusCode}): $detail',
        [assertion, creds.privateKeyPem],
      );
      throw ShipHttpException(sanitized, statusCode: response.statusCode);
    }

    final payload = decodeJsonObject(response, contextLabel: 'OAuth2 token');
    final accessToken = payload['access_token'];
    if (accessToken is! String || !isValidBearerToken(accessToken)) {
      throw ShipHttpException(
        'Google OAuth2 token response contains an invalid or missing '
        '`access_token`',
        statusCode: response.statusCode,
      );
    }
    emitCiMask(context, accessToken, host: host);
    return (
      token: accessToken,
      lifetime: oauthTokenLifetime(payload['expires_in']),
    );
  }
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
