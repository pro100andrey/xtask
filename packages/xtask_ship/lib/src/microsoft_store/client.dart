/// The client of the Partner Center Submission API v1.0.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../http_transport.dart';
import '../platform.dart';
import '../secret.dart';
import '../windows_config.dart';
import 'azure_blob.dart';

/// Parsed certification/publishing status returned by Partner Center
/// `GET /v1.0/my/applications/{appId}/submissions/{submissionId}/status`.
final class MicrosoftStoreSubmissionStatus {
  /// Creates a [MicrosoftStoreSubmissionStatus].
  const MicrosoftStoreSubmissionStatus({
    required this.status,
    this.errors = const <String>[],
    this.warnings = const <String>[],
  });

  /// Parses a Partner Center submission status JSON payload.
  factory MicrosoftStoreSubmissionStatus.fromJson(Map<String, Object?> json) {
    final rawStatus = json['status'];
    if (rawStatus is! String || rawStatus.trim().isEmpty) {
      throw const ShipException(
        'Microsoft Store status response is missing `status`',
      );
    }
    final errors = <String>[];
    final warnings = <String>[];
    final details = json['statusDetails'];
    if (details is Map<String, Object?>) {
      errors.addAll(_extractDetailMessages(details['errors']));
      warnings.addAll(_extractDetailMessages(details['warnings']));
    }
    return MicrosoftStoreSubmissionStatus(
      status: rawStatus.trim(),
      errors: List.unmodifiable(errors),
      warnings: List.unmodifiable(warnings),
    );
  }

  /// Raw Partner Center status string (for example `PreProcessing`,
  /// `Certification`, `Release`, `Published`, `PublishFailed`).
  final String status;

  /// Human-readable error messages from `statusDetails.errors`.
  final List<String> errors;

  /// Human-readable warning messages from `statusDetails.warnings`.
  final List<String> warnings;

  /// Whether the submission reached `Published`.
  bool get isPublished => status == 'Published';

  /// Whether the submission passed certification and is waiting for manual
  /// publication or a scheduled publish date (`PendingPublication`).
  bool get isPendingPublication => status == 'PendingPublication';

  /// Whether Partner Center refused the commit itself (`CommitFailed`,
  /// `PreProcessingFailed`): nothing was accepted for certification.
  bool get isCommitRejected =>
      status == 'CommitFailed' || status == 'PreProcessingFailed';

  /// Whether the commit has not been accepted yet (`PendingCommit`).
  bool get isPendingCommit => status == 'PendingCommit';

  /// Whether the Store is still taking the commit (`PendingCommit`,
  /// `CommitStarted`); `CommitFailed` can only follow from here.
  bool get isCommitInProgress =>
      status == 'PendingCommit' || status == 'CommitStarted';

  /// Whether the submission reached a terminal failure state.
  bool get isFailed =>
      status == 'PublishFailed' ||
      status == 'CommitFailed' ||
      status == 'PreProcessingFailed' ||
      status == 'CertificationFailed' ||
      status == 'ReleaseFailed' ||
      status == 'Canceled' ||
      status.endsWith('Failed');

  @override
  String toString() => 'MicrosoftStoreSubmissionStatus($status)';
}

/// Authenticated Microsoft Store Partner Center Submission API v1.0 client
/// over [ShipHttpTransport] with Azure AD OAuth2 token caching and retry
/// support.
final class MicrosoftStoreClient {
  /// Creates a [MicrosoftStoreClient].
  MicrosoftStoreClient({
    required this.auth,
    required this.transport,
    Uri? apiBaseUri,
    Uri? tokenBaseUri,
    DateTime Function()? now,
    this.sleep,
    this.maxAttempts = 4,
    this.host,
    this.chunkThresholdBytes = defaultChunkThresholdBytes,
    this.chunkSizeBytes = defaultChunkSizeBytes,
  }) : apiBaseUri = _normalizeBaseUri(apiBaseUri ?? defaultApiBaseUri),
       tokenBaseUri = _normalizeBaseUri(tokenBaseUri ?? defaultTokenBaseUri),
       _now = now ?? DateTime.now {
    if (chunkThresholdBytes <= 0) {
      throw ArgumentError.value(
        chunkThresholdBytes,
        'chunkThresholdBytes',
        'must be positive',
      );
    }
    if (chunkSizeBytes <= 0) {
      throw ArgumentError.value(
        chunkSizeBytes,
        'chunkSizeBytes',
        'must be positive',
      );
    }
  }

  /// Default Partner Center Submission API v1.0 base URI.
  static final Uri defaultApiBaseUri = Uri.parse(
    'https://manage.devcenter.microsoft.com/v1.0/my/',
  );

  /// Default Azure AD OAuth2 login base URI.
  static final Uri defaultTokenBaseUri = Uri.parse(
    'https://login.microsoftonline.com/',
  );

  /// Azure AD OAuth2 `resource` identifier for Partner Center.
  static const resource = 'https://manage.devcenter.microsoft.com';

  /// Minimum remaining token lifetime before refreshing a cached access token.
  static const tokenRefreshLeewaySeconds = 60;

  /// Default file-size threshold above which [uploadPackageBlob] switches from
  /// single-shot `Put Blob` to Azure Blob `Put Block` + `Put Block List`
  /// chunked uploads (32 MiB).
  static const int defaultChunkThresholdBytes = 32 * 1024 * 1024;

  /// Default block size used by [uploadPackageBlob] during chunked `Put Block`
  /// uploads (4 MiB).
  static const int defaultChunkSizeBytes = 4 * 1024 * 1024;

  /// Azure AD client credentials source.
  final MicrosoftStoreAuth auth;

  /// Underlying injectable HTTP transport.
  final ShipHttpTransport transport;

  /// Partner Center API base URI (normalized with trailing `/`).
  final Uri apiBaseUri;

  /// Azure AD login base URI (normalized with trailing `/`).
  final Uri tokenBaseUri;

  /// Optional sleep hook forwarded to [sendWithRetry].
  final Future<void> Function(Duration delay)? sleep;

  /// Maximum attempts passed to [sendWithRetry].
  final int maxAttempts;

  /// Optional host override used for environment secret lookup and CI masking.
  final ShipHost? host;

  /// Default file-size threshold for switching to Azure Blob chunked uploads.
  final int chunkThresholdBytes;

  /// Default block size for Azure Blob `Put Block` uploads.
  final int chunkSizeBytes;

  final DateTime Function() _now;

  String? _cachedToken;
  DateTime? _cachedTokenIssuedAt;
  DateTime? _cachedTokenExpiresAt;

  /// Acquires an Azure AD OAuth2 access token using `client_credentials` and
  /// caches it until [tokenRefreshLeewaySeconds] before expiration.
  Future<String> acquireAccessToken(VerbContext context) async {
    final currentTime = _now().toUtc();
    final cached = _cachedToken;
    final issuedAt = _cachedTokenIssuedAt;
    final expiresAt = _cachedTokenExpiresAt;
    if (cached != null &&
        issuedAt != null &&
        expiresAt != null &&
        !currentTime.isBefore(issuedAt) &&
        currentTime.isBefore(
          expiresAt.subtract(
            const Duration(seconds: tokenRefreshLeewaySeconds),
          ),
        )) {
      return cached;
    }

    final tenantId = validateResourceId(
      await resolveSecretString(context, auth.tenantId, host: host),
      'Microsoft Store tenant ID',
    );
    final clientId = (await resolveSecretString(
      context,
      auth.clientId,
      host: host,
    )).trim();
    if (clientId.isEmpty) {
      throw const SecretException('Microsoft Store client ID is empty');
    }
    final clientSecret = await resolveSecretString(
      context,
      auth.clientSecret,
      host: host,
    );
    if (clientSecret.isEmpty) {
      throw const SecretException('Microsoft Store client secret is empty');
    }
    emitCiMask(context, clientSecret, host: host);

    final tokenUri = tokenBaseUri.resolve(
      '${Uri.encodeComponent(tenantId)}/oauth2/token',
    );
    final formBody = <String, String>{
      'grant_type': 'client_credentials',
      'client_id': clientId,
      'client_secret': clientSecret,
      'resource': resource,
    };
    final encodedForm = formBody.entries
        .map(
          (entry) =>
              '${Uri.encodeQueryComponent(entry.key)}='
              '${Uri.encodeQueryComponent(entry.value)}',
        )
        .join('&');
    final bodyBytes = Uint8List.fromList(utf8.encode(encodedForm));

    final response = await sendWithRetry(
      context,
      transport,
      () => ShipHttpRequest(
        method: 'POST',
        uri: tokenUri,
        headers: const {
          'Content-Type': 'application/x-www-form-urlencoded',
          'Accept': 'application/json',
        },
        bodyBytes: bodyBytes,
      ),
      maxAttempts: maxAttempts,
      // Issuing a client-credentials token again has no side effect.
      retryNonIdempotent: true,
      sleep: sleep,
      now: _now,
    );

    if (!response.isSuccess) {
      throw _buildError(
        service: 'Azure AD OAuth2 token exchange',
        method: 'POST',
        uri: tokenUri,
        response: response,
        secrets: [clientSecret],
      );
    }

    final Map<String, Object?> payload;
    try {
      payload = response.jsonMap();
    } on FormatException {
      throw ShipHttpException(
        'Azure AD OAuth2 token endpoint returned invalid JSON (HTTP '
        '${response.statusCode})',
        statusCode: response.statusCode,
      );
    }

    final accessToken = payload['access_token'];
    if (accessToken is! String || accessToken.trim().isEmpty) {
      throw ShipHttpException(
        'Azure AD OAuth2 response is missing `access_token`',
        statusCode: response.statusCode,
      );
    }

    emitCiMask(context, accessToken, host: host);

    final expiresIn = _parsePositiveInt(payload['expires_in']) ?? 3600;
    final nowUtc = _now().toUtc();
    _cachedToken = accessToken;
    _cachedTokenIssuedAt = nowUtc;
    _cachedTokenExpiresAt = nowUtc.add(Duration(seconds: expiresIn));
    return accessToken;
  }

  /// Fetches application metadata from `GET applications/{applicationId}`.
  Future<Map<String, Object?>> getApplication(
    VerbContext context,
    String applicationId,
  ) {
    final safeAppId = validateResourceId(
      applicationId,
      'Microsoft Store applicationId',
    );
    return _sendApiJson(
      context,
      method: 'GET',
      path: 'applications/$safeAppId',
    );
  }

  /// Deletes a pending submission via
  /// `DELETE applications/{applicationId}/submissions/{submissionId}`.
  Future<void> deleteSubmission(
    VerbContext context,
    String applicationId,
    String submissionId,
  ) async {
    final safeAppId = validateResourceId(
      applicationId,
      'Microsoft Store applicationId',
    );
    final safeSubId = validateResourceId(
      submissionId,
      'Microsoft Store submissionId',
    );
    await _sendApi(
      context,
      method: 'DELETE',
      path: 'applications/$safeAppId/submissions/$safeSubId',
    );
  }

  /// Creates a new draft submission cloned from the last published submission
  /// via `POST applications/{applicationId}/submissions`.
  Future<Map<String, Object?>> createSubmission(
    VerbContext context,
    String applicationId,
  ) {
    final safeAppId = validateResourceId(
      applicationId,
      'Microsoft Store applicationId',
    );
    return _sendApiJson(
      context,
      method: 'POST',
      path: 'applications/$safeAppId/submissions',
    );
  }

  /// Updates an open submission via
  /// `PUT applications/{applicationId}/submissions/{submissionId}`.
  Future<Map<String, Object?>> updateSubmission(
    VerbContext context,
    String applicationId,
    String submissionId,
    Map<String, Object?> payload,
  ) {
    final safeAppId = validateResourceId(
      applicationId,
      'Microsoft Store applicationId',
    );
    final safeSubId = validateResourceId(
      submissionId,
      'Microsoft Store submissionId',
    );
    return _sendApiJson(
      context,
      method: 'PUT',
      path: 'applications/$safeAppId/submissions/$safeSubId',
      body: payload,
    );
  }

  /// Streams [archiveFile] (`.msixupload` ZIP) to the Azure Blob SAS [sasUrl].
  ///
  /// Files at or below [chunkThresholdBytes] (defaults to
  /// [MicrosoftStoreClient.chunkThresholdBytes], 32 MiB) are uploaded with a
  /// single streaming `Put Blob` (`x-ms-blob-type: BlockBlob`). Larger files
  /// are streamed in [chunkSizeBytes] blocks (default 4 MiB) via Azure Blob
  /// `Put Block` + `Put Block List` to avoid HTTP 413 payload limits.
  ///
  /// Enforces HTTPS, normalizes literal `+` in SAS query parameters to `%2B`,
  /// and **never** sends the Partner Center `Authorization` header to the SAS
  /// URL.
  Future<void> uploadPackageBlob(
    VerbContext context,
    Uri sasUrl,
    File archiveFile, {
    int? chunkThresholdBytes,
    int? chunkSizeBytes,
  }) async {
    final effectiveThreshold = chunkThresholdBytes ?? this.chunkThresholdBytes;
    final effectiveChunkSize = chunkSizeBytes ?? this.chunkSizeBytes;
    if (effectiveThreshold <= 0) {
      throw ArgumentError.value(
        effectiveThreshold,
        'chunkThresholdBytes',
        'must be positive',
      );
    }
    if (effectiveChunkSize <= 0) {
      throw ArgumentError.value(
        effectiveChunkSize,
        'chunkSizeBytes',
        'must be positive',
      );
    }
    if (sasUrl.scheme != 'https' || sasUrl.host.isEmpty) {
      throw const ShipException(
        'refusing to upload Microsoft Store package to non-HTTPS SAS URL',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (!archiveFile.existsSync()) {
      throw ShipException(
        'package archive to upload does not exist: `${archiveFile.path}`',
        exitCode: ExitCode.invalidFile,
      );
    }

    final normalizedSasUrl = normalizeAzureSasUri(sasUrl);
    final length = archiveFile.lengthSync();
    final sasSecrets = _collectSasSecrets(normalizedSasUrl, sasUrl);

    if (length <= effectiveThreshold) {
      final response = await sendWithRetry(
        context,
        transport,
        () => ShipHttpRequest(
          method: 'PUT',
          uri: normalizedSasUrl,
          headers: const {
            'x-ms-blob-type': 'BlockBlob',
            'Content-Type': 'application/zip',
          },
          bodyStream: archiveFile.openRead(),
          contentLength: length,
        ),
        maxAttempts: maxAttempts,
        sleep: sleep,
        now: _now,
      );

      if (!response.isSuccess) {
        throw _buildError(
          service: 'Azure Blob package upload',
          method: 'PUT',
          uri: normalizedSasUrl,
          response: response,
          secrets: sasSecrets,
        );
      }
      return;
    }

    final blockCount = (length + effectiveChunkSize - 1) ~/ effectiveChunkSize;
    if (blockCount > maxAzureBlockCount) {
      throw ShipException(
        'package archive `${archiveFile.path}` ($length bytes) requires '
        '$blockCount Azure Blob blocks at chunk size $effectiveChunkSize, '
        'exceeding Azure limit of $maxAzureBlockCount blocks',
        exitCode: ExitCode.invalidFile,
      );
    }

    final blockIds = <String>[];
    for (var blockIndex = 0; blockIndex < blockCount; blockIndex++) {
      final offset = blockIndex * effectiveChunkSize;
      final end = offset + effectiveChunkSize > length
          ? length
          : offset + effectiveChunkSize;
      final blockLen = end - offset;
      // Fixed 8-byte ASCII ID -> padded 12-char Base64 (all blocks must share
      // identical pre-encoding length per Azure Blob Storage requirements).
      final blockId = base64.encode(
        utf8.encode(blockIndex.toString().padLeft(8, '0')),
      );
      blockIds.add(blockId);

      final blockUri = appendQueryParams(
        normalizedSasUrl,
        'comp=block&blockid=${Uri.encodeQueryComponent(blockId)}',
      );
      final response = await sendWithRetry(
        context,
        transport,
        () => ShipHttpRequest(
          method: 'PUT',
          uri: blockUri,
          headers: const {'Content-Type': 'application/octet-stream'},
          bodyStream: archiveFile.openRead(offset, end),
          contentLength: blockLen,
        ),
        maxAttempts: maxAttempts,
        sleep: sleep,
        now: _now,
      );

      if (!response.isSuccess) {
        throw _buildError(
          service: 'Azure Blob Put Block ($blockIndex/$blockCount)',
          method: 'PUT',
          uri: blockUri,
          response: response,
          secrets: sasSecrets,
        );
      }
    }

    final xmlBuf = StringBuffer()
      ..write('<?xml version="1.0" encoding="utf-8"?><BlockList>');
    for (final id in blockIds) {
      xmlBuf.write('<Latest>$id</Latest>');
    }
    xmlBuf.write('</BlockList>');
    final xmlBytes = Uint8List.fromList(utf8.encode(xmlBuf.toString()));

    final blockListUri = appendQueryParams(normalizedSasUrl, 'comp=blocklist');
    final commitResponse = await sendWithRetry(
      context,
      transport,
      () => ShipHttpRequest(
        method: 'PUT',
        uri: blockListUri,
        headers: const {
          'Content-Type': 'application/xml; charset=utf-8',
          'x-ms-blob-content-type': 'application/zip',
        },
        bodyBytes: xmlBytes,
      ),
      maxAttempts: maxAttempts,
      sleep: sleep,
      now: _now,
    );

    if (!commitResponse.isSuccess) {
      throw _buildError(
        service: 'Azure Blob Put Block List',
        method: 'PUT',
        uri: blockListUri,
        response: commitResponse,
        secrets: sasSecrets,
      );
    }
  }

  /// Commits a submission for certification via
  /// `POST applications/{applicationId}/submissions/{submissionId}/commit`.
  Future<void> commitSubmission(
    VerbContext context,
    String applicationId,
    String submissionId,
  ) async {
    final safeAppId = validateResourceId(
      applicationId,
      'Microsoft Store applicationId',
    );
    final safeSubId = validateResourceId(
      submissionId,
      'Microsoft Store submissionId',
    );
    await _sendApi(
      context,
      method: 'POST',
      path: 'applications/$safeAppId/submissions/$safeSubId/commit',
    );
  }

  /// Queries certification and publishing status via
  /// `GET applications/{applicationId}/submissions/{submissionId}/status`.
  Future<MicrosoftStoreSubmissionStatus> getSubmissionStatus(
    VerbContext context,
    String applicationId,
    String submissionId,
  ) async {
    final safeAppId = validateResourceId(
      applicationId,
      'Microsoft Store applicationId',
    );
    final safeSubId = validateResourceId(
      submissionId,
      'Microsoft Store submissionId',
    );
    final json = await _sendApiJson(
      context,
      method: 'GET',
      path: 'applications/$safeAppId/submissions/$safeSubId/status',
    );
    return MicrosoftStoreSubmissionStatus.fromJson(json);
  }

  Future<Map<String, Object?>> _sendApiJson(
    VerbContext context, {
    required String method,
    required String path,
    Map<String, Object?>? body,
    int? maxAttempts,
  }) async {
    final response = await _sendApi(
      context,
      method: method,
      path: path,
      body: body,
      maxAttempts: maxAttempts,
    );
    if (response.bodyBytes.isEmpty) {
      return const <String, Object?>{};
    }
    try {
      return response.jsonMap();
    } on FormatException {
      throw ShipHttpException(
        'Microsoft Store API returned invalid JSON (HTTP '
        '${response.statusCode})',
        statusCode: response.statusCode,
      );
    }
  }

  Future<ShipHttpResponse> _sendApi(
    VerbContext context, {
    required String method,
    required String path,
    Map<String, Object?>? body,
    int? maxAttempts,
  }) async {
    final uri = _resolveApiUri(path);
    final encodedBody = body == null
        ? null
        : Uint8List.fromList(utf8.encode(jsonEncode(body)));
    final needsExplicitZeroLength =
        encodedBody == null && (method == 'POST' || method == 'PUT');

    final token = await acquireAccessToken(context);
    final response = await sendWithRetry(
      context,
      transport,
      () => ShipHttpRequest(
        method: method,
        uri: uri,
        headers: {
          'Authorization': 'Bearer $token',
          'Accept': 'application/json',
          if (encodedBody != null) 'Content-Type': 'application/json',
        },
        bodyBytes: encodedBody,
        contentLength: needsExplicitZeroLength ? 0 : null,
      ),
      maxAttempts: maxAttempts ?? this.maxAttempts,
      sleep: sleep,
      now: _now,
    );

    if (!response.isSuccess) {
      throw _buildError(
        service: 'Microsoft Store API',
        method: method,
        uri: uri,
        response: response,
        secrets: [token],
      );
    }
    return response;
  }

  List<String> _collectSasSecrets(Uri normalizedUri, Uri originalUri) {
    final secrets = <String>[?_cachedToken];
    for (final uri in [normalizedUri, originalUri]) {
      if (uri.hasQuery && uri.query.isNotEmpty) {
        secrets.add(uri.query);
        for (final part in uri.query.split('&')) {
          final eq = part.indexOf('=');
          if (eq >= 0 && eq + 1 < part.length) {
            secrets.add(part.substring(eq + 1));
          }
        }
        for (final value in uri.queryParameters.values) {
          if (value.isNotEmpty) {
            secrets.add(value);
          }
        }
      }
    }
    return secrets;
  }

  Uri _resolveApiUri(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(path, 'path', 'must not be empty');
    }
    if (trimmed.startsWith('//')) {
      throw ShipException(
        'refusing protocol-relative Microsoft Store API path `$trimmed`',
        exitCode: ExitCode.invalidFile,
      );
    }
    final relative = trimmed.startsWith('/') ? trimmed.substring(1) : trimmed;
    final resolved = apiBaseUri.resolve(relative);
    if (resolved.scheme != apiBaseUri.scheme ||
        resolved.host != apiBaseUri.host ||
        resolved.port != apiBaseUri.port) {
      throw ShipException(
        'refusing to send Microsoft Store credentials to foreign host '
        '`${resolved.host}`',
        exitCode: ExitCode.invalidFile,
      );
    }
    return resolved;
  }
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
  if (path.isEmpty) {
    return uri.replace(path: '/');
  }
  if (!path.endsWith('/')) {
    return uri.replace(path: '$path/');
  }
  return uri;
}

int? _parsePositiveInt(Object? raw) {
  if (raw is int) {
    return raw > 0 ? raw : null;
  }
  if (raw is String) {
    final parsed = int.tryParse(raw.trim(), radix: 10);
    return parsed != null && parsed > 0 ? parsed : null;
  }
  return null;
}

List<String> _extractDetailMessages(Object? raw) {
  if (raw is! List<Object?>) {
    return const <String>[];
  }
  final out = <String>[];
  for (final item in raw) {
    if (item is Map<String, Object?>) {
      final code = item['code'] is String
          ? (item['code']! as String).trim()
          : '';
      final details = item['details'] is String
          ? (item['details']! as String).trim()
          : '';
      if (code.isNotEmpty && details.isNotEmpty) {
        out.add('[$code] $details');
      } else if (details.isNotEmpty) {
        out.add(details);
      } else if (code.isNotEmpty) {
        out.add('[$code]');
      }
    } else if (item is String && item.trim().isNotEmpty) {
      out.add(item.trim());
    }
  }
  return out;
}

ShipHttpException _buildError({
  required String service,
  required String method,
  required Uri uri,
  required ShipHttpResponse response,
  required List<String> secrets,
}) {
  final authority = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  final pathLabel = uri.path.isEmpty ? '/' : uri.path;
  final target = '${uri.scheme}://$authority$pathLabel';
  final summary = _extractApiErrorSummary(response, secrets);
  final message = redactSecrets(
    summary == null
        ? '$service $method $target failed with HTTP ${response.statusCode}'
        : '$service $method $target failed (HTTP ${response.statusCode}): '
              '$summary',
    secrets,
  );
  return ShipHttpException(message, statusCode: response.statusCode);
}

String? _extractApiErrorSummary(
  ShipHttpResponse response,
  List<String> secrets,
) {
  if (response.bodyBytes.isEmpty) {
    return null;
  }
  try {
    final json = response.jsonMap();
    final parts = <String>[];
    for (final key in const [
      'code',
      'error',
      'message',
      'error_description',
    ]) {
      final value = json[key];
      if (value is String && value.trim().isNotEmpty) {
        parts.add(value.trim());
      }
    }
    if (parts.isNotEmpty) {
      return parts.join(': ');
    }
  } on FormatException {
    // Non-JSON response body (for example Azure Blob XML error).
  }
  // Redacted before the cut, which could leave the start of a secret.
  final text = redactSecrets(response.bodyText, secrets).trim();
  if (text.isEmpty) {
    return null;
  }
  return text.length > 300 ? '${text.substring(0, 300)}...' : text;
}
