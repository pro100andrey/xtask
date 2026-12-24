/// App Store Connect API key resolution, `.p8` scratch materialization, ES256
/// JWT minting/caching, and authenticated REST client over [ShipHttpTransport].
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/http_transport.dart';
import '../common/platform.dart';
import '../common/redaction.dart';
import '../common/secret.dart';
import '../crypto/common.dart';
import '../crypto/jwt.dart';

final _safeKeyId = RegExp(r'^[A-Za-z0-9_-]+$');
final _versionedApiPath = RegExp(r'^/v[0-9]+(/|$|\?)');

/// Credential specification for an App Store Connect API key.
final class AscApiKey {
  /// Creates an [AscApiKey] from explicit [SecretSource]s.
  const AscApiKey({
    required SecretSource keyId,
    required SecretSource issuerId,
    required SecretSource privateKey,
  }) : _sources = (keyId: keyId, issuerId: issuerId, privateKey: privateKey),
       _envSpec = null;

  /// Reads App Store Connect API credentials from environment variables.
  ///
  /// Defaults to `ASC_KEY_ID`, `ASC_ISSUER_ID`, and base64-encoded
  /// `ASC_KEY_P8_BASE64`.
  const AscApiKey.env({
    String keyId = 'ASC_KEY_ID',
    String issuerId = 'ASC_ISSUER_ID',
    String privateKey = 'ASC_KEY_P8_BASE64',
    SecretEncoding privateKeyEncoding = SecretEncoding.base64,
  }) : _sources = null,
       _envSpec = (
         keyId: keyId,
         issuerId: issuerId,
         privateKey: privateKey,
         encoding: privateKeyEncoding,
       );

  final ({SecretSource keyId, SecretSource issuerId, SecretSource privateKey})?
  _sources;
  final ({
    String keyId,
    String issuerId,
    String privateKey,
    SecretEncoding encoding,
  })?
  _envSpec;

  /// Source of the App Store Connect API Key ID (10-character identifier).
  SecretSource get keyId => _sources?.keyId ?? EnvSecret(_envSpec!.keyId);

  /// Source of the App Store Connect Issuer ID (UUID).
  SecretSource get issuerId =>
      _sources?.issuerId ?? EnvSecret(_envSpec!.issuerId);

  /// Source of the PKCS#8 ES256 private key (`.p8` PEM text).
  SecretSource get privateKey =>
      _sources?.privateKey ??
      EnvSecret(_envSpec!.privateKey, encoding: _envSpec.encoding);
}

/// Resolved App Store Connect API key material.
final class ResolvedAscApiKey {
  /// Creates a [ResolvedAscApiKey].
  const ResolvedAscApiKey({
    required this.keyId,
    required this.issuerId,
    required this.privateKeyPem,
  });

  /// App Store Connect Key ID (`kid` JWT header claim).
  final String keyId;

  /// App Store Connect Issuer ID (`iss` JWT payload claim).
  final String issuerId;

  /// PKCS#8 PEM contents of the `.p8` ES256 private key.
  final String privateKeyPem;

  /// Materializes the private key into `AuthKey_<keyId>.p8` inside [scratchDir]
  /// with mode `0600` on POSIX hosts via [materializeSecretFile].
  ///
  /// Validates that [keyId] is a flat safe identifier (`[A-Za-z0-9_-]+`) so it
  /// cannot escape [scratchDir].
  Future<File> materializeP8(
    VerbContext context,
    Directory scratchDir, {
    ShipHost? host,
  }) => Future.sync(() {
    final safeId = _validateKeyId(keyId);
    return materializeSecretFile(
      context,
      InlineSecret(privateKeyPem),
      scratchDir,
      'AuthKey_$safeId.p8',
      host: host,
    );
  });

  /// Never exposes [privateKeyPem].
  @override
  String toString() =>
      'ResolvedAscApiKey(keyId: $keyId, issuerId: $issuerId, '
      'privateKeyPem: <redacted>)';
}

/// Resolves [key] into a [ResolvedAscApiKey], validating that `keyId`,
/// `issuerId`, and `privateKeyPem` are non-empty and safe.
Future<ResolvedAscApiKey> resolveAscApiKey(
  VerbContext context,
  AscApiKey key, {
  ShipHost? host,
}) async {
  final rawKeyId = await resolveSecretString(context, key.keyId, host: host);
  final safeKeyId = _validateKeyId(rawKeyId);

  final rawIssuerId = await resolveSecretString(
    context,
    key.issuerId,
    host: host,
  );
  final safeIssuerId = _validateIssuerId(rawIssuerId);

  final rawPem = await resolveSecretString(context, key.privateKey, host: host);
  if (rawPem.trim().isEmpty) {
    throw const SecretException(
      'App Store Connect `.p8` private key is empty',
    );
  }

  return ResolvedAscApiKey(
    keyId: safeKeyId,
    issuerId: safeIssuerId,
    privateKeyPem: rawPem,
  );
}

/// Resolves [key], registers its private key with the masking of the CI, and
/// runs [body] with a client for it. A transport opened here, when [transport]
/// is not given, is closed when [body] is done.
Future<T> withAscClient<T>(
  VerbContext context,
  AscApiKey key,
  Future<T> Function(AscApiClient client) body, {
  required ShipHost host,
  ShipHttpTransport? transport,
  JwtSigner? signer,
  Uri? baseUri,
  DateTime Function()? now,
  Future<void> Function(Duration delay)? sleep,
}) async {
  final resolved = await resolveAscApiKey(context, key, host: host);
  emitCiMask(context, resolved.privateKeyPem, host: host);
  final ownedHttp = transport == null ? DartIoShipHttpClient() : null;
  try {
    return await body(
      AscApiClient(
        key: resolved,
        transport: transport ?? ownedHttp!.send,
        signer: signer,
        baseUri: baseUri,
        now: now,
        sleep: sleep,
      ),
    );
  } finally {
    ownedHttp?.close();
  }
}

/// Authenticated App Store Connect REST API v1 client with ES256 JWT caching
/// and transient retry support over [ShipHttpTransport].
final class AscApiClient {
  /// Creates an [AscApiClient] authenticated with [key].
  ///
  /// Defaults [signer] to `Es256JwtSigner.fromPem(key.privateKeyPem)` and
  /// [baseUri] to [defaultBaseUri].
  AscApiClient({
    required this.key,
    required this.transport,
    JwtSigner? signer,
    Uri? baseUri,
    DateTime Function()? now,
    this.maxAttempts = 4,
    this.sleep,
  }) : _signer = _resolveSigner(key, signer),
       baseUri = _normalizeBaseUri(baseUri ?? defaultBaseUri),
       _now = now ?? DateTime.now,
       _keyId = _validateKeyId(key.keyId),
       _issuerId = _validateIssuerId(key.issuerId) {
    if (maxAttempts < 1) {
      throw ArgumentError.value(maxAttempts, 'maxAttempts', 'must be >= 1');
    }
  }

  /// Default App Store Connect API v1 base URI.
  static final Uri defaultBaseUri = Uri.parse(
    'https://api.appstoreconnect.apple.com/v1',
  );

  /// JWT lifetime in seconds (18 minutes — leaves safe clock-skew headroom
  /// under Apple's 20-minute maximum).
  static const tokenLifetimeSeconds = 1080;

  /// Minimum remaining lifetime in seconds before a cached JWT is refreshed.
  static const refreshLeewaySeconds = 60;

  /// Resolved API key credentials used to mint JWTs.
  final ResolvedAscApiKey key;

  /// Underlying HTTP transport seam.
  final ShipHttpTransport transport;

  /// Base API URI (normalized to end with `/`).
  final Uri baseUri;

  /// Maximum retry attempts passed to [sendWithRetry].
  final int maxAttempts;

  /// Optional sleep hook forwarded to [sendWithRetry] for deterministic tests.
  final Future<void> Function(Duration delay)? sleep;

  final JwtSigner _signer;
  final DateTime Function() _now;
  final String _keyId;
  final String _issuerId;

  String? _cachedToken;
  int? _cachedTokenIat;
  int? _cachedTokenExp;

  /// Returns a valid ES256 bearer JWT, minting a new one if none is cached,
  /// fewer than [refreshLeewaySeconds] remain, or the clock moved backward.
  String bearerToken() {
    final nowSeconds = _now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final cached = _cachedToken;
    final iat = _cachedTokenIat;
    final exp = _cachedTokenExp;
    if (cached != null &&
        iat != null &&
        exp != null &&
        nowSeconds >= iat &&
        exp - nowSeconds >= refreshLeewaySeconds) {
      return cached;
    }
    final nextExp = nowSeconds + tokenLifetimeSeconds;
    final token = buildJwt(
      header: {'alg': 'ES256', 'kid': _keyId, 'typ': 'JWT'},
      payload: {
        'iss': _issuerId,
        'iat': nowSeconds,
        'exp': nextExp,
        'aud': 'appstoreconnect-v1',
      },
      signer: _signer,
    );
    _cachedToken = token;
    _cachedTokenIat = nowSeconds;
    _cachedTokenExp = nextExp;
    return token;
  }

  /// Performs an authenticated `GET` request and returns the decoded JSON
  /// object.
  Future<Map<String, Object?>> getJson(
    VerbContext context,
    String path, {
    Map<String, String>? query,
  }) => _sendJson(context, method: 'GET', path: path, query: query);

  /// [getJson] for a resource that may not be there: `null` on a 404. Any other
  /// failure throws.
  Future<Map<String, Object?>?> getOptional(
    VerbContext context,
    String path,
  ) async {
    try {
      return await getJson(context, path);
    } on ShipHttpException catch (error) {
      if (error.statusCode == 404) {
        return null;
      }
      rethrow;
    }
  }

  /// Performs an authenticated paginated `GET` request following `links.next`
  /// up to [maxPages] pages with same-origin enforcement and cycle detection,
  /// returning the concatenated `data` resource objects.
  Future<List<Map<String, Object?>>> getPaginated(
    VerbContext context,
    String path, {
    Map<String, String>? query,
    int maxPages = 100,
  }) async {
    if (maxPages < 1) {
      throw ArgumentError.value(maxPages, 'maxPages', 'must be >= 1');
    }
    final items = <Map<String, Object?>>[];
    final firstUri = _resolveUri(path, query);
    final seenUrls = <String>{firstUri.toString()};
    String? nextPath = firstUri.toString();
    var page = 0;

    while (nextPath != null) {
      if (context.isInterrupted) {
        throw const ShipHttpException(
          'App Store Connect pagination cancelled (interrupted)',
        );
      }
      page++;
      if (page > maxPages) {
        throw ShipHttpException(
          'App Store Connect pagination exceeded $maxPages pages for `$path`',
        );
      }
      final body = await getJson(context, nextPath);
      final rawData = body['data'];
      if (rawData is! List<Object?>) {
        throw ShipHttpException(
          'App Store Connect API returned unexpected list payload for `$path`',
        );
      }
      for (final raw in rawData) {
        if (raw is! Map<String, Object?>) {
          throw ShipHttpException(
            'App Store Connect API returned malformed list item for `$path`',
          );
        }
        items.add(raw);
      }
      final links = body['links'];
      final rawNext = links is Map<String, Object?> ? links['next'] : null;
      if (rawNext is! String || rawNext.trim().isEmpty) {
        break;
      }
      final resolvedNext = _resolveUri(rawNext, null);
      final nextUrl = resolvedNext.toString();
      if (!seenUrls.add(nextUrl)) {
        throw ShipHttpException(
          'App Store Connect pagination cycle detected at '
          '${resolvedNext.path}',
        );
      }
      nextPath = nextUrl;
    }

    return items;
  }

  /// Performs an authenticated `POST` request with a JSON [body] and returns
  /// the decoded JSON object.
  Future<Map<String, Object?>> postJson(
    VerbContext context,
    String path,
    Map<String, Object?> body,
  ) => _sendJson(context, method: 'POST', path: path, body: body);

  /// Performs an authenticated `PATCH` request with a JSON [body] and returns
  /// the decoded JSON object.
  Future<Map<String, Object?>> patchJson(
    VerbContext context,
    String path,
    Map<String, Object?> body,
  ) => _sendJson(context, method: 'PATCH', path: path, body: body);

  /// Performs an authenticated `PATCH` whose success is the status alone, for
  /// a change that cannot be repeated: an unreadable body must not turn it into
  /// a failure.
  Future<void> patch(
    VerbContext context,
    String path,
    Map<String, Object?> body,
  ) async {
    await _send(context, method: 'PATCH', path: path, body: body);
  }

  /// Performs an authenticated `DELETE` request.
  Future<void> delete(VerbContext context, String path) async {
    await _send(context, method: 'DELETE', path: path);
  }

  /// [delete] for a resource that may be gone already: a 404 is a success.
  Future<void> deleteIfPresent(VerbContext context, String path) async {
    try {
      await delete(context, path);
    } on ShipHttpException catch (error) {
      if (error.statusCode != 404) {
        rethrow;
      }
    }
  }

  Future<Map<String, Object?>> _sendJson(
    VerbContext context, {
    required String method,
    required String path,
    Map<String, String>? query,
    Map<String, Object?>? body,
  }) async {
    final response = await _send(
      context,
      method: method,
      path: path,
      query: query,
      body: body,
    );
    if (response.bodyBytes.isEmpty) {
      return const <String, Object?>{};
    }
    try {
      return response.jsonMap();
    } on FormatException {
      throw ShipHttpException(
        'App Store Connect API returned invalid JSON (HTTP '
        '${response.statusCode})',
        statusCode: response.statusCode,
      );
    }
  }

  Future<ShipHttpResponse> _send(
    VerbContext context, {
    required String method,
    required String path,
    Map<String, String>? query,
    Map<String, Object?>? body,
  }) async {
    final uri = _resolveUri(path, query);
    final encodedBody = body == null
        ? null
        : Uint8List.fromList(utf8.encode(jsonEncode(body)));
    String? lastToken;

    final response = await sendWithRetry(
      context,
      transport,
      () {
        final token = bearerToken();
        lastToken = token;
        return ShipHttpRequest(
          method: method,
          uri: uri,
          headers: {
            'Authorization': 'Bearer $token',
            'Accept': 'application/json',
            if (encodedBody != null) 'Content-Type': 'application/json',
          },
          bodyBytes: encodedBody,
        );
      },
      maxAttempts: maxAttempts,
      sleep: sleep,
      now: _now,
    );

    if (response.statusCode == 401) {
      _cachedToken = null;
      _cachedTokenIat = null;
      _cachedTokenExp = null;
    }

    if (!response.isSuccess) {
      throw _buildErrorException(
        method: method,
        uri: uri,
        response: response,
        activeToken: lastToken,
      );
    }
    return response;
  }

  Uri _resolveUri(String path, Map<String, String>? query) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(path, 'path', 'must not be empty');
    }
    if (trimmed.startsWith('//')) {
      throw ShipException(
        'refusing protocol-relative App Store Connect path `$trimmed`',
        exitCode: ExitCode.invalidFile,
      );
    }

    Uri resolved;
    try {
      if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
        resolved = Uri.parse(trimmed);
      } else if (trimmed.startsWith('/')) {
        final basePath = baseUri.path; // normalized to end with '/'
        final baseNoSlash = basePath.length > 1
            ? basePath.substring(0, basePath.length - 1)
            : '';
        final alreadyHasBasePrefix =
            baseNoSlash.isNotEmpty &&
            (trimmed.startsWith(basePath) ||
                trimmed == baseNoSlash ||
                trimmed.startsWith('$baseNoSlash?'));
        // `/v2/...` is App Store Connect's own next version, not a path under
        // the base's `/v1/`.
        if (alreadyHasBasePrefix || _versionedApiPath.hasMatch(trimmed)) {
          resolved = baseUri.resolve(trimmed);
        } else {
          resolved = baseUri.resolve(trimmed.substring(1));
        }
      } else {
        resolved = baseUri.resolve(trimmed);
      }
    } on FormatException catch (error) {
      throw ShipException(
        'invalid App Store Connect API path `$path`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }

    if (resolved.userInfo.isNotEmpty) {
      throw const ShipException(
        'refusing App Store Connect URI containing userInfo credentials',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (resolved.scheme != baseUri.scheme ||
        resolved.host != baseUri.host ||
        resolved.port != baseUri.port) {
      throw ShipException(
        'refusing to send App Store Connect credentials to foreign host '
        '`${resolved.host}`',
        exitCode: ExitCode.invalidFile,
      );
    }

    if (query != null && query.isNotEmpty) {
      final merged = <String, List<String>>{
        for (final MapEntry(:key, :value)
            in resolved.queryParametersAll.entries)
          key: List<String>.of(value),
      };
      for (final MapEntry(:key, :value) in query.entries) {
        merged[key] = <String>[value];
      }
      resolved = resolved.replace(queryParameters: merged);
    }
    return resolved;
  }

  ShipHttpException _buildErrorException({
    required String method,
    required Uri uri,
    required ShipHttpResponse response,
    required String? activeToken,
  }) {
    final summary = _parseAppleErrors(response);
    final pathLabel = uri.path.isEmpty ? '/' : uri.path;
    final rawMessage = summary == null
        ? 'App Store Connect API $method $pathLabel failed with HTTP '
              '${response.statusCode}'
        : 'App Store Connect API $method $pathLabel failed (HTTP '
              '${response.statusCode}): $summary';
    final message = redactSecrets(rawMessage, [
      if (activeToken != null && activeToken.isNotEmpty) activeToken,
      key.privateKeyPem,
    ]);
    return ShipHttpException(message, statusCode: response.statusCode);
  }
}

JwtSigner _resolveSigner(ResolvedAscApiKey key, JwtSigner? signer) {
  if (signer != null) {
    if (signer.algorithm != 'ES256') {
      throw ArgumentError.value(
        signer.algorithm,
        'signer',
        'App Store Connect requires an ES256 JwtSigner',
      );
    }
    return signer;
  }
  try {
    return Es256JwtSigner.fromPem(key.privateKeyPem);
  } on CryptoException catch (error) {
    throw SecretException(
      'invalid App Store Connect `.p8` private key: ${error.message}',
    );
  }
}

Uri _normalizeBaseUri(Uri uri) {
  if ((uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw ArgumentError.value(
      uri,
      'baseUri',
      'must be an absolute http or https URI without userInfo',
    );
  }
  final path = uri.path;
  if (path.isEmpty) {
    return uri.replace(path: '/');
  }
  if (!path.endsWith('/')) {
    return uri.replace(path: '$path/');
  }
  return uri;
}

String _validateKeyId(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || !_safeKeyId.hasMatch(trimmed)) {
    throw const SecretException(
      'invalid App Store Connect key ID: must be a flat alphanumeric '
      'identifier (`[A-Za-z0-9_-]+`)',
    );
  }
  return trimmed;
}

String _validateIssuerId(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('\n') ||
      trimmed.contains('\r') ||
      trimmed.contains('\x00')) {
    throw const SecretException(
      'App Store Connect issuer ID must be a non-empty single-line value',
    );
  }
  return trimmed;
}

/// Flattens `errors[].meta.associatedErrors`: an object keyed by the
/// resource path the problem belongs to, each value a list of error objects
/// with `code` and `detail` (`ErrorResponse.errors[].meta` is free-form in the
/// OpenAPI spec; the shape is Apple's, as seen on 409 answers when a review
/// submission item is added or the submission is submitted).
List<String> _associatedErrors(Object? meta) {
  if (meta is! Map<String, Object?>) {
    return const [];
  }
  final associated = meta['associatedErrors'];
  if (associated is! Map<String, Object?>) {
    return const [];
  }
  String text(Object? value) => value is String ? value.trim() : '';
  final result = <String>[];
  for (final entry in associated.entries) {
    final items = entry.value is List<Object?>
        ? entry.value! as List<Object?>
        : [entry.value];
    for (final item in items) {
      final code = item is Map<String, Object?> ? text(item['code']) : '';
      final detail = item is Map<String, Object?>
          ? text(item['detail'])
          : text(item);
      final body = [
        if (code.isNotEmpty) '[$code]',
        if (detail.isNotEmpty) detail,
      ].join(' ');
      if (body.isNotEmpty) {
        result.add('${entry.key}: $body');
      }
    }
  }
  return result;
}

String? _parseAppleErrors(ShipHttpResponse response) {
  if (response.bodyBytes.isEmpty) {
    return null;
  }
  try {
    final decoded = response.jsonMap();
    final errors = decoded['errors'];
    if (errors is! List<Object?> || errors.isEmpty) {
      return null;
    }
    final parts = <String>[];
    for (final item in errors) {
      if (item is! Map<String, Object?>) {
        continue;
      }
      final code = item['code'] is String
          ? (item['code']! as String).trim()
          : '';
      final title = item['title'] is String
          ? (item['title']! as String).trim()
          : '';
      final detail = item['detail'] is String
          ? (item['detail']! as String).trim()
          : '';
      final headline = [
        if (title.isNotEmpty) title,
        if (detail.isNotEmpty && detail != title) detail,
      ].join(': ');
      final associated = _associatedErrors(item['meta']);
      final suffix = associated.isEmpty
          ? ''
          : ' (associated errors: ${associated.join('; ')})';
      if (code.isNotEmpty && headline.isNotEmpty) {
        parts.add('[$code] $headline$suffix');
      } else if (headline.isNotEmpty) {
        parts.add('$headline$suffix');
      } else if (code.isNotEmpty) {
        parts.add('[$code]$suffix');
      }
    }
    return parts.isEmpty ? null : parts.join('; ');
  } on FormatException {
    return null;
  }
}
