/// Microsoft Store Partner Center Submission API v1.0 client, `.msixupload`
/// packaging and streaming Azure Blob upload, certification polling, and
/// `msstore` CLI wrapper.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'http_transport.dart';
import 'platform.dart';
import 'polling.dart';
import 'release_notes.dart';
import 'secret.dart';
import 'ship_verb.dart';
import 'version.dart';
import 'windows_config.dart';
import 'zip.dart';

final _controlOrWhitespace = RegExp(r'[\s\x00-\x1F\x7F]');

const _maxAzureBlockCount = 50000;

const _supportedPackageExtensions = <String>{
  '.msix',
  '.msixbundle',
  '.appx',
  '.appxbundle',
  '.msixupload',
};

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

/// Result of a completed [uploadToMicrosoftStore] submission.
final class MicrosoftStoreUploadResult {
  /// Creates a [MicrosoftStoreUploadResult].
  const MicrosoftStoreUploadResult({
    required this.applicationId,
    required this.submissionId,
    required this.packageFileName,
    required this.committed,
    this.finalStatus,
  });

  /// Partner Center application Store ID.
  final String applicationId;

  /// Created and committed submission ID.
  final String submissionId;

  /// Package filename uploaded inside the `.msixupload` archive.
  final String packageFileName;

  /// Whether `POST /submissions/{id}/commit` completed.
  final bool committed;

  /// The last status read after the commit: the certification outcome when
  /// `waitForCertification` was `true`, otherwise the first status after the
  /// Store finished taking the commit.
  final MicrosoftStoreSubmissionStatus? finalStatus;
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

    final normalizedSasUrl = _normalizeAzureSasUri(sasUrl);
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
    if (blockCount > _maxAzureBlockCount) {
      throw ShipException(
        'package archive `${archiveFile.path}` ($length bytes) requires '
        '$blockCount Azure Blob blocks at chunk size $effectiveChunkSize, '
        'exceeding Azure limit of $_maxAzureBlockCount blocks',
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

      final blockUri = _appendQueryParams(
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

    final blockListUri = _appendQueryParams(normalizedSasUrl, 'comp=blocklist');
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

/// Uploads [packagePath] (`.msix`, `.msixbundle`, `.appx`, `.appxbundle`, or
/// `.msixupload`) to Microsoft Store Partner Center according to [target].
///
/// Validates package existence, target options, and localized release notes
/// (`<= 1500` chars per locale) before mutating Partner Center state. Throws a
/// [ShipException] with [ExitCode.continuationFailed] (`4`) when the commit is
/// interrupted or its outcome cannot be read, and when a post-commit
/// certification poll fails, times out, or is interrupted: the submission has
/// been committed, or may have been, and is not deleted.
Future<MicrosoftStoreUploadResult> uploadToMicrosoftStore(
  VerbContext context, {
  required MicrosoftStoreTarget target,
  required String packagePath,
  String? version,
  MicrosoftStoreClient? client,
  ShipHttpTransport? transport,
  ShipHost? host,
  DateTime Function()? now,
  Future<void> Function(Duration delay)? sleep,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  final safeAppId = validateResourceId(
    target.applicationId,
    'MicrosoftStoreTarget.applicationId',
  );
  _validateTargetOptions(target);

  final resolvedPackagePath = resolveAgainstRoot(
    context,
    packagePath,
    label: 'Microsoft Store package',
  );
  final packageFile = File(resolvedPackagePath);
  if (!packageFile.existsSync()) {
    throw ShipException(
      'Microsoft Store package does not exist: `$packagePath`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final ext = p.extension(resolvedPackagePath).toLowerCase();
  if (!_supportedPackageExtensions.contains(ext)) {
    throw ShipException(
      'unsupported Microsoft Store package extension `$ext` for '
      '`$packagePath` (expected .msix, .msixbundle, .appx, .appxbundle, or '
      '.msixupload)',
      exitCode: ExitCode.invalidFile,
    );
  }

  LocalizedNotes? loadedNotes;
  if (target.releaseNotes case final notesSource?) {
    final effectiveVersion = _resolveNotesVersion(
      context,
      notesSource,
      version: version,
    );
    loadedNotes = await loadReleaseNotes(
      context,
      notesSource,
      version: effectiveVersion,
    );
    assertValidReleaseNotes(
      loadedNotes,
      maxChars: microsoftStoreReleaseNotesMaxChars,
      storeName: 'Microsoft Store',
    );
  }

  final String packageFileName;
  if (ext == '.msixupload') {
    packageFileName = _extractPrimaryPackageNameFromUploadZip(
      packageFile,
      packagePath: packagePath,
    );
  } else {
    packageFileName = p.basename(resolvedPackagePath);
  }

  final ownsHttpClient = client == null && transport == null;
  final ioClient = ownsHttpClient ? DartIoShipHttpClient() : null;
  final activeClient =
      client ??
      MicrosoftStoreClient(
        auth: target.auth,
        transport: transport ?? ioClient!.call,
        now: now,
        sleep: sleep,
        host: effectiveHost,
      );

  try {
    // A pending submission blocks creating a new one.
    final app = await activeClient.getApplication(context, safeAppId);
    final pending = app['pendingApplicationSubmission'];
    if (pending is Map<String, Object?>) {
      final pendingId = pending['id'];
      if (pendingId is String && pendingId.trim().isNotEmpty) {
        if (!target.deletePendingSubmission) {
          throw ShipException(
            'Microsoft Store application `$safeAppId` already has a pending '
            'submission (`${pendingId.trim()}`); complete or delete it in '
            'Partner Center, or set `deletePendingSubmission: true`',
            exitCode: ExitCode.invalidFile,
          );
        }
        context.log(
          'deleting existing pending Microsoft Store submission '
          '`${pendingId.trim()}`',
        );
        await activeClient.deleteSubmission(
          context,
          safeAppId,
          pendingId.trim(),
        );
      }
    }

    // The clone carries the listings and the existing packages.
    final created = await activeClient.createSubmission(context, safeAppId);
    final rawSubId = created['id'];
    if (rawSubId is! String || rawSubId.trim().isEmpty) {
      throw const ShipException(
        'Microsoft Store createSubmission response is missing `id`',
      );
    }
    final submissionId = rawSubId.trim();

    // From here to the commit this run owns a pending submission; leaving it
    // behind blocks the next run, so every failure deletes it.
    try {
      final rawUploadUrl = created['fileUploadUrl'];
      if (rawUploadUrl is! String || rawUploadUrl.trim().isEmpty) {
        throw ShipException(
          'Microsoft Store submission `$submissionId` is missing '
          '`fileUploadUrl`',
        );
      }
      final parsedUploadUri = Uri.tryParse(rawUploadUrl.trim());
      if (parsedUploadUri == null ||
          parsedUploadUri.scheme != 'https' ||
          parsedUploadUri.host.isEmpty) {
        throw const ShipException(
          'refusing to upload Microsoft Store package to non-HTTPS SAS URL',
          exitCode: ExitCode.invalidFile,
        );
      }
      final uploadUri = _normalizeAzureSasUri(parsedUploadUri);

      // The Store rejects a package whose version and architecture are
      // already in the submission only after the upload; the clone already
      // lists those versions.
      _requireUnusedPackageVersion(
        created,
        ownVersion: _readPackageVersion(packageFile, ext),
      );

      final updatedPayload = _buildUpdatedSubmissionPayload(
        created,
        packageFileName: packageFileName,
        target: target,
        releaseNotes: loadedNotes,
        log: context.log,
      );
      await activeClient.updateSubmission(
        context,
        safeAppId,
        submissionId,
        updatedPayload,
      );

      // The Store takes `.msixupload`; a bare package is wrapped first.
      if (ext == '.msixupload') {
        await activeClient.uploadPackageBlob(context, uploadUri, packageFile);
      } else {
        await context.withScratchDir((scratchDir) async {
          final uploadZip = File(
            p.join(
              scratchDir.path,
              '${p.basenameWithoutExtension(packageFileName)}.msixupload',
            ),
          );
          try {
            ZipWriter.writeSingleStoredFile(
              packageFile,
              packageFileName,
              uploadZip,
            );
          } on ZipException catch (error) {
            throw ShipException(
              'failed to package `$packagePath` into `.msixupload`: '
              '${error.message}',
              exitCode: ExitCode.invalidFile,
            );
          }
          await activeClient.uploadPackageBlob(context, uploadUri, uploadZip);
        }, prefix: 'xtask_msstore_');
      }
    } on Object catch (error, stackTrace) {
      // Only the returned exception names a submission that stayed behind.
      Error.throwWithStackTrace(
        await _abandonSubmission(
          context,
          activeClient,
          safeAppId,
          submissionId,
          error,
        ),
        stackTrace,
      );
    }

    // Commit is the point of no return. A commit that fails without an
    // answer may still have gone through, so the status decides.
    try {
      await activeClient.commitSubmission(context, safeAppId, submissionId);
    } on ShipHttpException catch (error) {
      final status = error.statusCode;
      if (status != null && status < 500) {
        throw await _abandonSubmission(
          context,
          activeClient,
          safeAppId,
          submissionId,
          error,
        );
      }
      if (context.isInterrupted) {
        throw ShipException(
          'Microsoft Store submission `$submissionId` commit was interrupted; '
          'it may or may not have been accepted, so it was not deleted: check '
          'Partner Center before re-running',
          exitCode: ExitCode.continuationFailed,
          cause: error,
        );
      }
      final MicrosoftStoreSubmissionStatus current;
      try {
        current = await activeClient.getSubmissionStatus(
          context,
          safeAppId,
          submissionId,
        );
      } on ShipException catch (statusError) {
        throw ShipException(
          'committing Microsoft Store submission `$submissionId` failed '
          '(${error.message}) and its status could not be read '
          '(${statusError.message}); check Partner Center before re-running, '
          'the submission was not deleted',
          exitCode: ExitCode.continuationFailed,
          cause: error,
        );
      }
      if (current.isPendingCommit || current.isCommitRejected) {
        throw await _abandonSubmission(
          context,
          activeClient,
          safeAppId,
          submissionId,
          ShipException(
            'committing Microsoft Store submission `$submissionId` failed '
            '(${error.message}) and it was not accepted (status '
            '`${current.status}`)',
          ),
        );
      }
      if (current.isFailed) {
        throw ShipException(
          'Microsoft Store submission `$submissionId` was accepted after an '
          'ambiguous commit error (${error.message}) and later failed with '
          'status `${current.status}`',
          exitCode: ExitCode.continuationFailed,
          cause: error,
        );
      }
      context.log(
        'commit of Microsoft Store submission `$submissionId` gave no answer '
        'but its status is `${current.status}`; treating it as committed',
      );
    }
    context.log(
      '✓ committed Microsoft Store submission `$submissionId` for `$safeAppId`',
    );

    // The commit call answers before the Store has taken the commit:
    // `CommitFailed` comes later, from `CommitStarted` (submission status
    // docs; msstore-cli polls out of `CommitStarted` the same way). Without
    // waiting for certification, the poll ends once the commit is taken.
    final commitOnly = !target.waitForCertification;

    // The commit was accepted, so a failure from here on is exit 4, except
    // a commit the Store refuses afterwards.
    var commitRejected = false;
    final PollResult<MicrosoftStoreSubmissionStatus> pollResult;
    try {
      pollResult = await pollUntil<MicrosoftStoreSubmissionStatus>(
        context,
        waits: target.waits,
        sleep: sleep,
        label: 'Microsoft Store submission $submissionId',
        check: (_) async {
          final status = await activeClient.getSubmissionStatus(
            context,
            safeAppId,
            submissionId,
          );
          if (status.isPublished ||
              (status.isPendingPublication &&
                  target.publishMode != MicrosoftStorePublishMode.immediate)) {
            return PollResult.succeeded(status, message: status.status);
          }
          if (status.isCommitRejected) {
            commitRejected = true;
            return PollResult.failed(
              message: status.errors.isEmpty
                  ? status.status
                  : '${status.status}: ${status.errors.join('; ')}',
            );
          }
          if (status.isFailed) {
            final details = status.errors.isEmpty
                ? status.status
                : '${status.status}: ${status.errors.join('; ')}';
            return PollResult.failed(message: details);
          }
          if (commitOnly && !status.isCommitInProgress) {
            return PollResult.succeeded(status, message: status.status);
          }
          return PollResult.pending(message: 'status: ${status.status}');
        },
      );
    } on ShipException catch (error) {
      throw ShipException(
        'Microsoft Store submission `$submissionId` was committed, but status '
        'polling failed: ${error.message}',
        exitCode: ExitCode.continuationFailed,
      );
    }

    if (commitRejected) {
      throw await _abandonSubmission(
        context,
        activeClient,
        safeAppId,
        submissionId,
        ShipException(
          'Microsoft Store refused the commit of submission `$submissionId`: '
          '${pollResult.message ?? 'unknown failure'}',
        ),
      );
    }

    if (pollResult.isSucceeded && pollResult.value != null) {
      return MicrosoftStoreUploadResult(
        applicationId: safeAppId,
        submissionId: submissionId,
        packageFileName: packageFileName,
        committed: true,
        finalStatus: pollResult.value,
      );
    }

    if (pollResult.interrupted) {
      throw ShipException(
        'Microsoft Store submission `$submissionId` was committed, but '
        'certification polling was interrupted',
        exitCode: ExitCode.continuationFailed,
      );
    }
    if (pollResult.timedOut) {
      final unfinished = commitOnly
          ? 'the Store did not finish taking the commit'
          : 'certification did not finish';
      throw ShipException(
        'Microsoft Store submission `$submissionId` was committed, but '
        '$unfinished within the polling budget '
        '(${pollResult.message ?? 'pending'})',
        exitCode: ExitCode.continuationFailed,
      );
    }

    throw ShipException(
      'Microsoft Store submission `$submissionId` was committed, but '
      'certification/publishing failed: '
      '${pollResult.message ?? 'unknown failure'}',
      exitCode: ExitCode.continuationFailed,
    );
  } finally {
    ioClient?.close();
  }
}

/// Returns an `xtask` [Verb] wrapping [uploadToMicrosoftStore].
Verb microsoftStoreUpload({
  required MicrosoftStoreTarget target,
  required String packagePath,
  String? version,
  MicrosoftStoreClient? client,
  ShipHttpTransport? transport,
  ShipHost? host,
  DateTime Function()? now,
  Future<void> Function(Duration delay)? sleep,
}) => shipVerb('microsoftStoreUpload', (context) async {
  await uploadToMicrosoftStore(
    context,
    target: target,
    packagePath: packagePath,
    version: version,
    client: client,
    transport: transport,
    host: host,
    now: now,
    sleep: sleep,
  );
});

/// Publishes a Win32 installer (`.exe`/`.msi`), `.msix`/`.msixupload` package,
/// project directory, HTTPS download URL, or flight via the official Microsoft
/// Store Developer CLI (`msstore publish`).
///
/// The package file, project directory, or HTTPS URL is passed as the
/// positional `pathOrUrl` argument; `-i/--inputDirectory` takes a directory
/// and is not used.
///
/// Throws a [ShipException] with [ExitCode.missingTool] (`3`) if `msstore` is
/// not on `PATH`, [ExitCode.invalidFile] (`2`) for invalid arguments or a
/// missing [inputPath], [ExitCode.taskFailed] (`1`) on any non-zero `msstore`
/// exit status or Ctrl-C, and [ExitCode.continuationFailed] (`4`) when a
/// publish that commits is interrupted, since it may have committed.
Future<void> uploadWithMsstoreCli(
  VerbContext context, {
  required String inputPath,
  String? appId,
  String? flightId,
  int? packageRolloutPercentage,
  bool noCommit = false,
  List<String> extraArgs = const <String>[],
}) async {
  final trimmedInput = inputPath.trim();
  if (trimmedInput.isEmpty ||
      trimmedInput.startsWith('-') ||
      trimmedInput.contains('\x00') ||
      trimmedInput.contains('\r') ||
      trimmedInput.contains('\n')) {
    throw ShipException(
      'invalid msstore inputPath `$inputPath`: must be a non-empty path or '
      'HTTPS URL not starting with `-`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final parsedUri = Uri.tryParse(trimmedInput);
  final hasHttpScheme =
      parsedUri != null &&
      (parsedUri.scheme == 'http' || parsedUri.scheme == 'https');
  final isHttpsUrl =
      parsedUri != null &&
      parsedUri.scheme == 'https' &&
      parsedUri.host.isNotEmpty &&
      !_controlOrWhitespace.hasMatch(trimmedInput);

  final List<String> inputArgs;
  if (isHttpsUrl) {
    inputArgs = <String>[trimmedInput];
  } else if (hasHttpScheme) {
    throw ShipException(
      'invalid msstore inputPath `$inputPath`: remote URLs must use https://',
      exitCode: ExitCode.invalidFile,
    );
  } else {
    final resolvedInput = resolveAgainstRoot(
      context,
      trimmedInput,
      label: 'msstore inputPath',
    );
    final isFile = FileSystemEntity.isFileSync(resolvedInput);
    final isDir = Directory(resolvedInput).existsSync();
    if (!isFile && !isDir) {
      throw ShipException(
        'msstore publish input does not exist: `$inputPath`',
        exitCode: ExitCode.invalidFile,
      );
    }
    // `-i` is the directory holding the package, never the package: the
    // CLI takes the package (or project) as the positional `pathOrUrl` and
    // derives the directory from it.
    inputArgs = <String>[resolvedInput];
  }

  if (appId != null) {
    final trimmed = appId.trim();
    if (trimmed.isEmpty || trimmed.startsWith('-')) {
      throw ShipException(
        'invalid Microsoft Store appId `$appId`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  if (flightId != null) {
    final trimmed = flightId.trim();
    if (trimmed.isEmpty || trimmed.startsWith('-')) {
      throw ShipException(
        'invalid Microsoft Store flightId `$flightId`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  if (packageRolloutPercentage != null &&
      (packageRolloutPercentage < 1 || packageRolloutPercentage > 100)) {
    throw ShipException(
      'invalid packageRolloutPercentage `$packageRolloutPercentage`: '
      'must be an integer between 1 and 100',
      exitCode: ExitCode.invalidFile,
    );
  }

  final msstorePath = ensureToolAvailable(
    context,
    'msstore',
    workingDirectory: context.root,
    installHint:
        'install Microsoft Store Developer CLI (https://aka.ms/msstore-cli)',
  );

  final argv = <String>[
    msstorePath,
    'publish',
    ...inputArgs,
    if (appId case final id?) ...['-id', id.trim()],
    if (flightId case final fid?) ...['-f', fid.trim()],
    if (packageRolloutPercentage case final pct?) ...['-prp', '$pct'],
    if (noCommit) '--noCommit',
    ...extraArgs,
  ];

  if (context.isInterrupted) {
    throw const ShipException('interrupted before `msstore publish`');
  }
  final code = await context.run(argv, workingDirectory: context.root);
  if (context.isInterrupted) {
    // `msstore publish` commits unless told not to, and nothing tells how far
    // it got.
    if (code == ExitCode.missingTool ||
        argv.contains('--noCommit') ||
        argv.contains('-nc')) {
      throw const ShipException('interrupted during `msstore publish`');
    }
    throw const ShipException(
      'interrupted during `msstore publish`; the submission may have been '
      'committed, check Partner Center before re-running',
      exitCode: ExitCode.continuationFailed,
    );
  }
  if (code != ExitCode.success) {
    throw ShipException('`msstore publish` failed (exit $code)');
  }
}

/// Returns an `xtask` [Verb] wrapping [uploadWithMsstoreCli].
Verb microsoftStoreCliUpload({
  required String inputPath,
  String? appId,
  String? flightId,
  int? packageRolloutPercentage,
  bool noCommit = false,
  List<String> extraArgs = const <String>[],
}) => shipVerb(
  'microsoftStoreCliUpload',
  (context) => uploadWithMsstoreCli(
    context,
    inputPath: inputPath,
    appId: appId,
    flightId: flightId,
    packageRolloutPercentage: packageRolloutPercentage,
    noCommit: noCommit,
    extraArgs: extraArgs,
  ),
);

Map<String, Object?> _buildUpdatedSubmissionPayload(
  Map<String, Object?> created, {
  required String packageFileName,
  required MicrosoftStoreTarget target,
  required LocalizedNotes? releaseNotes,
  required void Function(String message) log,
}) {
  final payload = _deepCloneMap(created);

  // Update applicationPackages.
  final existingPackages = payload['applicationPackages'];
  final nextPackages = <Map<String, Object?>>[];
  if (existingPackages is List<Object?>) {
    for (final item in existingPackages) {
      if (item is Map<String, Object?>) {
        final copy = _deepCloneMap(item);
        if (target.deleteOldPackages) {
          copy['fileStatus'] = 'PendingDelete';
        }
        nextPackages.add(copy);
      }
    }
  }
  nextPackages.add(<String, Object?>{
    'fileName': packageFileName,
    'fileStatus': 'PendingUpload',
    'minimumDirectXVersion': 'None',
    'minimumSystemRam': 'None',
  });
  payload['applicationPackages'] = nextPackages;

  // Update targetPublishMode & targetPublishDate.
  payload['targetPublishMode'] = target.publishMode.apiValue;
  if (target.publishMode == MicrosoftStorePublishMode.specificDate &&
      target.targetPublishDate != null) {
    payload['targetPublishDate'] = target.targetPublishDate!
        .toUtc()
        .toIso8601String();
  } else {
    payload['targetPublishDate'] = null;
  }

  // Update gradual package rollout nested under packageDeliveryOptions.
  if (target.gradualRolloutPercentage case final pct?) {
    final existingDelivery = payload['packageDeliveryOptions'];
    final deliveryOptions = existingDelivery is Map<String, Object?>
        ? _deepCloneMap(existingDelivery)
        : <String, Object?>{};
    final existingRollout = deliveryOptions['packageRollout'];
    final rollout = existingRollout is Map<String, Object?>
        ? _deepCloneMap(existingRollout)
        : <String, Object?>{};
    rollout['isPackageRollout'] = true;
    rollout['packageRolloutPercentage'] = pct;
    deliveryOptions['packageRollout'] = rollout;
    payload['packageDeliveryOptions'] = deliveryOptions;
  }

  // Update localized listings.<locale>.baseListing.releaseNotes ONLY on
  // locales that already exist in the cloned submission.
  if (releaseNotes != null && releaseNotes.isNotEmpty) {
    final rawListings = payload['listings'];
    if (rawListings is Map<String, Object?> && rawListings.isNotEmpty) {
      final listings = _deepCloneMap(rawListings);
      var matchedCount = 0;

      for (final MapEntry(key: locale, value: text)
          in releaseNotes.byLocale.entries) {
        final matchedKey = _findKeyCaseInsensitive(listings, locale);
        if (matchedKey == null) {
          log(
            'warning: Microsoft Store submission has no existing listing for '
            'locale `$locale`; skipping release notes for `$locale`',
          );
          continue;
        }
        matchedCount++;
        final existingListing = listings[matchedKey];
        final listingMap = existingListing is Map<String, Object?>
            ? _deepCloneMap(existingListing)
            : <String, Object?>{};
        final existingBase = listingMap['baseListing'];
        final baseListing = existingBase is Map<String, Object?>
            ? _deepCloneMap(existingBase)
            : <String, Object?>{};
        baseListing['releaseNotes'] = text;
        listingMap['baseListing'] = baseListing;
        listings[matchedKey] = listingMap;
      }

      if (matchedCount == 0) {
        final provided = releaseNotes.byLocale.keys.join(', ');
        final available = listings.keys.join(', ');
        throw ShipException(
          'none of the provided Microsoft Store release notes locales '
          '($provided) matched existing submission listings ($available)',
          exitCode: ExitCode.invalidFile,
        );
      }
      payload['listings'] = listings;
    } else {
      final provided = releaseNotes.byLocale.keys.join(', ');
      log(
        'warning: Microsoft Store submission has no existing listings; '
        'skipping release notes for $provided',
      );
    }
  }

  return payload;
}

String _extractPrimaryPackageNameFromUploadZip(
  File file, {
  required String packagePath,
}) {
  final ZipReader reader;
  try {
    reader = ZipReader.fromFile(file);
  } on ZipException catch (error) {
    throw ShipException(
      'invalid `.msixupload` archive `$packagePath`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  for (final header in reader.listEntries()) {
    if (header.isDirectory) {
      continue;
    }
    final lower = header.name.toLowerCase();
    if (lower.endsWith('.msix') ||
        lower.endsWith('.msixbundle') ||
        lower.endsWith('.appx') ||
        lower.endsWith('.appxbundle')) {
      return header.name;
    }
  }
  throw ShipException(
    '`.msixupload` archive `$packagePath` contains no `.msix`, `.msixbundle`, '
    '`.appx`, or `.appxbundle` package',
    exitCode: ExitCode.invalidFile,
  );
}

void _validateTargetOptions(MicrosoftStoreTarget target) {
  if (target.publishMode == MicrosoftStorePublishMode.specificDate &&
      target.targetPublishDate == null) {
    throw const ShipException(
      'MicrosoftStoreTarget.targetPublishDate is required when publishMode is '
      'MicrosoftStorePublishMode.specificDate',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (target.gradualRolloutPercentage case final pct?) {
    if (!pct.isFinite || pct <= 0 || pct > 100) {
      throw ShipException(
        'MicrosoftStoreTarget.gradualRolloutPercentage must be > 0 and <= 100, '
        'got $pct',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

String _resolveNotesVersion(
  VerbContext context,
  ReleaseNotesSource source, {
  required String? version,
}) {
  if (version != null && version.trim().isNotEmpty) {
    return version.trim();
  }
  if (source is ChangelogReleaseNotes) {
    return AppVersion.fromPubspec(context).versionName;
  }
  return '';
}

Uri _normalizeAzureSasUri(Uri uri) {
  if (!uri.hasQuery || !uri.query.contains('+')) {
    return uri;
  }
  return uri.replace(query: uri.query.replaceAll('+', '%2B'));
}

Uri _appendQueryParams(Uri uri, String extraQuery) {
  final existing = uri.query;
  final combined = existing.isEmpty ? extraQuery : '$existing&$extraQuery';
  return uri.replace(query: combined);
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

String? _findKeyCaseInsensitive(Map<String, Object?> map, String target) {
  if (map.containsKey(target)) {
    return target;
  }
  final lower = target.toLowerCase();
  for (final key in map.keys) {
    if (key.toLowerCase() == lower) {
      return key;
    }
  }
  return null;
}

/// Deletes the submission this run created and returns the error to throw.
///
/// Best effort: when the delete fails too, the message names the submission
/// so the person can remove it in Partner Center. The exit code of [error] is
/// kept for a [ShipException].
Future<ShipException> _abandonSubmission(
  VerbContext context,
  MicrosoftStoreClient client,
  String applicationId,
  String submissionId,
  Object error,
) async {
  final reason = error is ShipException ? error.message : '$error';
  final code = error is ShipException ? error.exitCode : ExitCode.taskFailed;
  try {
    await client.deleteSubmission(context, applicationId, submissionId);
    context.log(
      'deleted unfinished Microsoft Store submission `$submissionId`',
    );
    return ShipException(reason, exitCode: code, cause: error);
  } on Object catch (deleteError) {
    final detail = deleteError is ShipException
        ? deleteError.message
        : '$deleteError';
    return ShipException(
      '$reason; deleting the unfinished submission `$submissionId` also '
      'failed ($detail), remove it in Partner Center before the next run',
      exitCode: code,
      cause: error,
    );
  }
}

final _xmlCommentPattern = RegExp('<!--.*?-->', dotAll: true);
final _manifestIdentityVersion = RegExp(
  r'''<(?:\w+:)?Identity\b[^>]*?\bVersion=["'](\d+(?:\.\d+){1,3})["']''',
  caseSensitive: false,
);
final _manifestIdentityArch = RegExp(
  r'''<(?:\w+:)?Identity\b[^>]*?\bProcessorArchitecture=["']([^"']+)["']''',
  caseSensitive: false,
);

/// Reads `Identity/@Version` and architecture from the manifest of
/// [packageFile], or `null` when it cannot be read (the check is then
/// skipped, the Store still enforces it).
({String version, String? architecture})? _readPackageVersion(
  File packageFile,
  String ext,
) {
  Directory? tempDir;
  try {
    var reader = ZipReader.fromFile(packageFile);
    if (ext == '.msixupload') {
      final inner = reader.listEntries().where((header) {
        final lower = header.name.toLowerCase();
        return !header.isDirectory &&
            (lower.endsWith('.msix') ||
                lower.endsWith('.msixbundle') ||
                lower.endsWith('.appx') ||
                lower.endsWith('.appxbundle'));
      });
      if (inner.isEmpty) {
        return null;
      }
      final bytes = reader.readEntry(inner.first.name)?.bytes;
      if (bytes == null) {
        return null;
      }
      // Stage inner archive to disk so ZipReader.fromFile avoids a second
      // full-buffer copy via ZipReader.fromBytes.
      tempDir = Directory.systemTemp.createTempSync('xtask_msix_ver_');
      final staged = File(p.join(tempDir.path, 'inner.zip'))
        ..writeAsBytesSync(bytes, flush: true);
      reader = ZipReader.fromFile(staged);
    }
    const manifestTargets = {
      'appxmanifest.xml',
      'appxmetadata/appxbundlemanifest.xml',
      'appxbundlemanifest.xml',
    };
    for (final header in reader.listEntries()) {
      if (header.isDirectory) {
        continue;
      }
      if (!manifestTargets.contains(header.name.toLowerCase())) {
        continue;
      }
      final manifest = reader.readEntry(header.name)?.bytes;
      if (manifest == null) {
        continue;
      }
      final rawText = utf8.decode(manifest, allowMalformed: true);
      final text = rawText.replaceAll(_xmlCommentPattern, '');
      final version = _manifestIdentityVersion.firstMatch(text)?.group(1);
      if (version != null) {
        return (
          version: version,
          architecture: _manifestIdentityArch.firstMatch(text)?.group(1),
        );
      }
    }
  } on Object {
    return null;
  } finally {
    if (tempDir != null && tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of temp inspection directory.
      }
    }
  }
  return null;
}

List<int>? _parseDottedVersion(String? text) {
  if (text == null) {
    return null;
  }
  final parts = text.trim().split('.');
  final out = <int>[];
  for (final part in parts) {
    final value = int.tryParse(part);
    if (value == null || value < 0) {
      return null;
    }
    out.add(value);
  }
  return out.isEmpty ? null : out;
}

int _compareVersions(List<int> a, List<int> b) {
  for (var i = 0; i < 4; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) {
      return x.compareTo(y);
    }
  }
  return 0;
}

/// Refuses with [ExitCode.invalidFile] when the cloned submission [created]
/// already holds a package with [ownVersion] and the same architecture: the
/// Store identifies a package by name, version and architecture, which must be
/// unique. A lower or higher version is fine; the Store accepts packages in any
/// order (Package version numbering, "you can submit these packages in any
/// order"). Skips the check when either side has no readable version.
void _requireUnusedPackageVersion(
  Map<String, Object?> created, {
  required ({String version, String? architecture})? ownVersion,
}) {
  final existing = created['applicationPackages'];
  final own = _parseDottedVersion(ownVersion?.version);
  if (ownVersion == null || own == null || existing is! List<Object?>) {
    return;
  }
  final ownArch = ownVersion.architecture?.trim().toLowerCase();
  bool comparable(String? other) =>
      ownArch == null ||
      other == null ||
      ownArch == 'neutral' ||
      other.trim().toLowerCase() == 'neutral' ||
      other.trim().toLowerCase() == ownArch;
  for (final item in existing) {
    if (item is! Map<String, Object?>) {
      continue;
    }
    final raw = item['version'];
    final other = _parseDottedVersion(raw is String ? raw : null);
    final arch = item['architecture'];
    if (other == null || !comparable(arch is String ? arch : null)) {
      continue;
    }
    if (_compareVersions(own, other) == 0) {
      throw ShipException(
        'package version ${ownVersion.version} is already in the Microsoft '
        'Store submission (version $raw, same architecture); raise the '
        'version (the Store requires the 4th part to be 0, so bump '
        'major.minor.patch, a new build number is not enough)',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

Map<String, Object?> _deepCloneMap(Map<String, Object?> source) => {
  for (final MapEntry(:key, :value) in source.entries) key: _deepClone(value),
};

Object? _deepClone(Object? value) {
  if (value is Map<String, Object?>) {
    return _deepCloneMap(value);
  }
  if (value is List<Object?>) {
    return [for (final item in value) _deepClone(item)];
  }
  return value;
}
