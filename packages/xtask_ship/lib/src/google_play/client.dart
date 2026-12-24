/// The client of the Google Play Developer API v3 and its upload transaction.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/http_transport.dart';
import '../common/platform.dart';
import '../crypto/jwt.dart';
import 'auth.dart';
import 'config.dart';
import 'errors.dart';
import 'upload.dart';

final class GooglePlayClient {
  /// Creates a [GooglePlayClient].
  ///
  /// Defaults [signerFactory] to [Rs256JwtSigner.fromPem], [now] to
  /// [DateTime.now], [baseUri] to [defaultBaseUri], and [allowedTokenHosts] to
  /// [defaultAllowedTokenHosts].
  ///
  /// [allowedUploadHosts] optionally permits additional HTTPS hostnames (beyond
  /// [baseUri] same-origin and `*.googleapis.com`) for resumable upload
  /// `Location` redirects (for example in tests or enterprise proxies).
  GooglePlayClient({
    required this.transport,
    JwtSigner Function(String pem)? signerFactory,
    DateTime Function()? now,
    Uri? baseUri,
    Set<String>? allowedTokenHosts,
    Set<String>? allowedUploadHosts,
    this.maxAttempts = 4,
    this.sleep,
  }) : _signerFactory = signerFactory ?? Rs256JwtSigner.fromPem,
       _now = now ?? DateTime.now,
       baseUri = _normalizeBaseUri(baseUri ?? defaultBaseUri),
       allowedTokenHosts = _normalizeAllowedHosts(
         allowedTokenHosts ?? defaultAllowedTokenHosts,
         'allowedTokenHosts',
       ),
       allowedUploadHosts = _normalizeAllowedHosts(
         allowedUploadHosts ?? const <String>{},
         'allowedUploadHosts',
       );

  /// Default Google Play Developer API base URI.
  static final Uri defaultBaseUri = Uri.parse(
    'https://androidpublisher.googleapis.com',
  );

  /// Default Google OAuth 2.0 token exchange URI.
  static final Uri defaultTokenUri = Uri.parse(
    'https://oauth2.googleapis.com/token',
  );

  /// Default allowlisted HTTPS hostnames accepted for service account
  /// `token_uri`.
  static const defaultAllowedTokenHosts = <String>{
    'oauth2.googleapis.com',
    'accounts.google.com',
    'www.googleapis.com',
  };

  /// Lifetime in seconds of minted RS256 service-account JWT assertions.
  static const assertionLifetimeSeconds = 3600;

  /// Minimum remaining lifetime in seconds before a cached access token is
  /// refreshed.
  static const refreshLeewaySeconds = 60;

  /// Underlying HTTP transport seam.
  final ShipHttpTransport transport;

  /// Base API URI (without trailing slash).
  final Uri baseUri;

  /// Allowlisted lowercase HTTPS hostnames permitted for service account
  /// `token_uri`.
  final Set<String> allowedTokenHosts;

  /// Additional allowlisted lowercase HTTPS hostnames permitted for resumable
  /// upload `Location` URIs (in addition to [baseUri] same-origin and
  /// `*.googleapis.com`).
  final Set<String> allowedUploadHosts;

  /// Maximum retry attempts passed to [sendWithRetry].
  final int maxAttempts;

  /// Optional sleep hook forwarded to [sendWithRetry] for deterministic tests.
  final Future<void> Function(Duration delay)? sleep;

  final JwtSigner Function(String pem) _signerFactory;
  final DateTime Function() _now;

  late final _access = PlayAccess(
    transport: transport,
    signerFactory: _signerFactory,
    now: _now,
    allowedTokenHosts: allowedTokenHosts,
    maxAttempts: maxAttempts,
    sleep: sleep,
  );

  late final _api = PlayApi(
    transport: transport,
    baseUri: baseUri,
    allowedUploadHosts: allowedUploadHosts,
    maxAttempts: maxAttempts,
    sleep: sleep,
    now: _now,
  );

  /// Resolves an OAuth 2.0 bearer access token for [auth].
  ///
  /// For [ServiceAccountPlayAuth], caches the exchanged token and refreshes it
  /// automatically when fewer than [refreshLeewaySeconds] remain or if the
  /// clock moves backward. For [OAuthTokenPlayAuth], returns the resolved
  /// token directly.
  Future<String> resolveAccessToken(
    VerbContext context,
    GooglePlayAuth auth, {
    ShipHost? host,
  }) => _access.resolve(context, auth, host: host);

  /// Executes the full transactional Google Play Developer API v3 release
  /// upload flow for the `.aab` at [bundlePath].
  ///
  /// 1. Validates target options (including the `releaseName` length), `.aab`
  ///    ZIP integrity, optional mapping and native debug symbols files, and
  ///    release notes (`<= 500` chars) BEFORE opening an edit.
  /// 2. Opens an edit (`POST .../edits`).
  /// 3. Initiates a resumable upload session and streams the `.aab` directly
  ///    from disk (`File.openRead()`) via `PUT` without buffering the archive
  ///    in memory.
  /// 4. Uploads optional `proguard` mapping and `nativeCode` debug symbols
  ///    streamed from disk.
  /// 5. Updates the target track release metadata.
  /// 6. Validates the edit (`:validate`). When [GooglePlayTarget.validateOnly]
  ///    is `true`, deletes the edit and returns `validatedOnly: true`.
  /// 7. Commits the edit (`:commit`, with `changesNotSentForReview=true` when
  ///    configured), in a single attempt. When the outcome is unclear (no
  ///    answer, or `5xx`), reads the target track: if the `versionCode` is
  ///    live there or the track cannot be read, throws a [ShipException] with
  ///    [ExitCode.continuationFailed] (`4`); otherwise a [ShipHttpException]
  ///    (`1`). A commit that is interrupted is unclear too (`4`).
  /// 8. Deletes the edit on a best-effort basis if any failure occurs before
  ///    commit.
  Future<GooglePlayUploadResult> upload(
    VerbContext context, {
    required GooglePlayTarget target,
    required String bundlePath,
    String? version,
    ShipHost? host,
  }) async => publishPlayUpload(
    context,
    _api,
    await planPlayUpload(
      context,
      _access,
      target: target,
      bundlePath: bundlePath,
      version: version,
      host: host,
    ),
  );
}

/// The authorized calls of the API: what is sent, and what an answer that is
/// not a success is thrown as.
final class PlayApi {
  /// Creates a [PlayApi]; [baseUri] is as [GooglePlayClient] normalized it.
  const PlayApi({
    required this.transport,
    required this.baseUri,
    required this.allowedUploadHosts,
    required this.maxAttempts,
    required this.sleep,
    required this.now,
  });

  /// As [GooglePlayClient.transport].
  final ShipHttpTransport transport;

  /// As [GooglePlayClient.baseUri].
  final Uri baseUri;

  /// As [GooglePlayClient.allowedUploadHosts].
  final Set<String> allowedUploadHosts;

  /// As [GooglePlayClient.maxAttempts].
  final int maxAttempts;

  /// As [GooglePlayClient.sleep].
  final Future<void> Function(Duration delay)? sleep;

  /// The clock of the retries.
  final DateTime Function() now;

  /// Streams [file] to [apiPath] over one resumable upload session.
  Future<ShipHttpResponse> uploadResumable(
    VerbContext context, {
    required String apiPath,
    required File file,
    required Future<String> Function() getToken,
  }) async {
    final fileSize = file.lengthSync();
    final initiateUri = _apiUri(
      apiPath,
      query: const {'uploadType': 'resumable'},
    );
    final initToken = await getToken();
    final initResponse = await _sendChecked(
      context,
      () => ShipHttpRequest(
        method: 'POST',
        uri: initiateUri,
        headers: {
          'Authorization': 'Bearer $initToken',
          'Accept': 'application/json',
          'X-Upload-Content-Type': 'application/octet-stream',
          'X-Upload-Content-Length': '$fileSize',
        },
        bodyBytes: Uint8List(0),
        contentLength: 0,
      ),
      token: initToken,
    );
    final uploadUri = _parseValidatedUploadUri(
      initResponse.header('location'),
      baseUri: baseUri,
      allowedUploadHosts: allowedUploadHosts,
    );
    final sendAuthToUpload = _isSameOrigin(uploadUri, baseUri);
    final putToken = await getToken();
    return _sendChecked(
      context,
      () => ShipHttpRequest(
        method: 'PUT',
        uri: uploadUri,
        headers: {
          if (sendAuthToUpload) 'Authorization': 'Bearer $putToken',
          'Accept': 'application/json',
          'Content-Type': 'application/octet-stream',
          'Content-Length': '$fileSize',
        },
        bodyStream: file.openRead(),
        contentLength: fileSize,
      ),
      token: putToken,
    );
  }

  /// Uploads [file] as the deobfuscation file of [versionCode].
  Future<void> uploadDeobfuscationFile(
    VerbContext context, {
    required String encodedPkg,
    required String encodedEditId,
    required int versionCode,
    required String deobfuscationType,
    required File file,
    required Future<String> Function() getToken,
  }) async {
    await uploadResumable(
      context,
      apiPath:
          '/upload/androidpublisher/v3/applications/$encodedPkg/edits/'
          '$encodedEditId/apks/$versionCode/deobfuscationFiles/'
          '$deobfuscationType',
      file: file,
      getToken: getToken,
    );
  }

  /// An authorized API call that answers a JSON object, or nothing.
  Future<Map<String, Object?>> sendJson(
    VerbContext context, {
    required String method,
    required String apiPath,
    required Future<String> Function() getToken,
    Map<String, String>? query,
    Map<String, Object?>? body,
  }) async {
    final response = await send(
      context,
      method: method,
      apiPath: apiPath,
      getToken: getToken,
      query: query,
      body: body,
    );
    if (response.bodyBytes.isEmpty) {
      return const <String, Object?>{};
    }
    return decodeJsonObject(response, contextLabel: '$method $apiPath');
  }

  /// An authorized API call whose success is the status alone.
  Future<ShipHttpResponse> send(
    VerbContext context, {
    required String method,
    required String apiPath,
    required Future<String> Function() getToken,
    Map<String, String>? query,
    Map<String, Object?>? body,
  }) async {
    final uri = _apiUri(apiPath, query: query);
    final encodedBody = body == null
        ? null
        : Uint8List.fromList(utf8.encode(jsonEncode(body)));
    final effectiveBody =
        encodedBody ?? (method == 'POST' ? Uint8List(0) : null);
    final token = await getToken();
    return _sendChecked(
      context,
      () => ShipHttpRequest(
        method: method,
        uri: uri,
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/json',
          if (encodedBody != null) 'Content-Type': 'application/json',
        },
        bodyBytes: effectiveBody,
        contentLength: effectiveBody?.length,
      ),
      token: token,
    );
  }

  /// Deletes the edit; a failure is thrown.
  Future<void> deleteEdit(
    VerbContext context, {
    required String encodedPkg,
    required String encodedEditId,
    required Future<String> Function() getToken,
  }) async {
    final uri = _apiUri(
      '/androidpublisher/v3/applications/$encodedPkg/edits/$encodedEditId',
    );
    final token = await getToken();
    await _sendChecked(
      context,
      () => ShipHttpRequest(
        method: 'DELETE',
        uri: uri,
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/json',
        },
      ),
      token: token,
    );
  }

  /// Deletes the edit, once, and swallows a failure.
  Future<void> deleteEditBestEffort(
    VerbContext context, {
    required String encodedPkg,
    required String encodedEditId,
    required Future<String> Function() getToken,
  }) async {
    if (context.isInterrupted) {
      return;
    }
    final uri = _apiUri(
      '/androidpublisher/v3/applications/$encodedPkg/edits/$encodedEditId',
    );
    try {
      final token = await getToken();
      await sendWithRetry(
        context,
        transport,
        () => ShipHttpRequest(
          method: 'DELETE',
          uri: uri,
          headers: {
            'Authorization': 'Bearer $token',
            'Accept': 'application/json',
          },
        ),
        maxAttempts: 1,
        sleep: sleep,
        now: now,
      );
    } on Object {
      // Best-effort cleanup of uncommitted Google Play edit.
    }
  }

  Future<ShipHttpResponse> _sendChecked(
    VerbContext context,
    ShipHttpRequest Function() buildRequest, {
    required String token,
  }) async {
    late String method;
    late Uri uri;
    final response = await sendWithRetry(
      context,
      transport,
      () {
        final request = buildRequest();
        method = request.method;
        uri = request.uri;
        return request;
      },
      maxAttempts: maxAttempts,
      sleep: sleep,
      now: now,
    );
    if (!response.isSuccess) {
      throw buildPlayErrorException(
        method: method,
        uri: uri,
        response: response,
        token: token,
      );
    }
    return response;
  }

  Uri _apiUri(String apiPath, {Map<String, String>? query}) {
    final prefix = baseUri.path == '/' ? '' : baseUri.path;
    return baseUri.replace(
      path: '$prefix$apiPath',
      queryParameters: query == null || query.isEmpty ? null : query,
    );
  }
}

Set<String> _normalizeAllowedHosts(
  Iterable<String> hosts,
  String parameterName,
) {
  final normalized = <String>{};
  for (final raw in hosts) {
    final host = raw.trim().toLowerCase();
    if (host.isEmpty ||
        host.contains('/') ||
        host.contains(':') ||
        host.contains('\r') ||
        host.contains('\n') ||
        host.contains('\x00') ||
        whitespacePattern.hasMatch(host)) {
      throw ArgumentError.value(
        raw,
        parameterName,
        'must be a valid hostname',
      );
    }
    normalized.add(host);
  }
  return Set.unmodifiable(normalized);
}

bool _isGoogleApisHost(String hostLower) {
  const suffix = '.googleapis.com';
  if (!hostLower.endsWith(suffix)) {
    return false;
  }
  final prefix = hostLower.substring(0, hostLower.length - suffix.length);
  return prefix.isNotEmpty &&
      !prefix.startsWith('.') &&
      !prefix.endsWith('.') &&
      !prefix.contains('..');
}

Uri _normalizeBaseUri(Uri uri) {
  if ((uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
    throw ArgumentError.value(
      uri,
      'baseUri',
      'must be an absolute http or https URI',
    );
  }
  final path = uri.path;
  if (path.length > 1 && path.endsWith('/')) {
    return uri.replace(path: path.substring(0, path.length - 1));
  }
  return uri;
}

Uri _parseValidatedUploadUri(
  String? rawLocation, {
  required Uri baseUri,
  required Set<String> allowedUploadHosts,
}) {
  final trimmed = rawLocation?.trim();
  if (trimmed == null ||
      trimmed.isEmpty ||
      trimmed.contains('\r') ||
      trimmed.contains('\n') ||
      trimmed.contains('\x00')) {
    throw const ShipHttpException(
      'Google Play resumable upload response did not include a valid '
      '`Location` session URI',
    );
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      !uri.isAbsolute ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    throw const ShipHttpException(
      'Google Play resumable upload `Location` URI must be an absolute HTTPS '
      'URI without embedded credentials or fragments',
    );
  }
  final hostLower = uri.host.toLowerCase();
  final trustedHost =
      _isSameOrigin(uri, baseUri) ||
      _isGoogleApisHost(hostLower) ||
      allowedUploadHosts.contains(hostLower);
  if (!trustedHost) {
    throw ShipHttpException(
      'Google Play resumable upload `Location` host `${uri.host}` is not '
      'trusted (expected same origin, `*.googleapis.com`, or an allowlisted '
      'upload host)',
    );
  }
  return uri;
}

bool _isSameOrigin(Uri a, Uri b) {
  int effectivePort(Uri u) =>
      u.hasPort ? u.port : (u.scheme == 'https' ? 443 : 80);
  return a.scheme == b.scheme &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      effectivePort(a) == effectivePort(b);
}
