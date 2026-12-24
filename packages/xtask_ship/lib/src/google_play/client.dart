/// The client of the Google Play Developer API v3 and its upload transaction.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../android_artifact.dart';
import '../android_config.dart';
import '../crypto.dart';
import '../http_transport.dart';
import '../platform.dart';
import '../release_notes.dart';
import '../secret.dart';
import '../version.dart';
import '../zip.dart';
import 'auth.dart';
import 'errors.dart';
import 'upload.dart';

/// Transactional Google Play Developer API v3 client over [ShipHttpTransport].
///
/// Supports both service-account JSON credentials (RS256 JWT assertion ->
/// OAuth 2.0 token exchange with caching/refresh) and short-lived OAuth 2.0
/// bearer tokens (such as GitHub Actions OIDC Workload Identity Federation).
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
  final _tokenCache = <String, CachedAccessToken>{};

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
  }) => Future<String>.sync(() {
    final effectiveHost = host ?? ShipHost.current();
    return switch (auth) {
      OAuthTokenPlayAuth() => _resolveDirectOAuthToken(
        context,
        auth,
        effectiveHost,
      ),
      ServiceAccountPlayAuth() => _resolveServiceAccountToken(
        context,
        auth,
        effectiveHost,
      ),
    };
  });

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
  }) async {
    if (context.isInterrupted) {
      throw const ShipException('interrupted before Google Play upload');
    }

    final effectiveHost = host ?? ShipHost.current();

    // Everything that can be refused is refused before an edit is opened.
    target.validate();

    final resolvedBundlePath = _resolveExistingFilePath(
      context,
      bundlePath,
      label: 'Android App Bundle',
    );
    if (p.extension(resolvedBundlePath).toLowerCase() != '.aab') {
      throw ShipException(
        'Google Play upload requires an `.aab` Android App Bundle, got '
        '`$bundlePath`',
        exitCode: ExitCode.invalidFile,
      );
    }
    await verifyAndroidArtifact(context, resolvedBundlePath);
    final bundleFile = File(resolvedBundlePath);

    File? mappingFile;
    if (target.mappingFile case final rawMapping?) {
      final resolved = _resolveExistingFilePath(
        context,
        rawMapping,
        label: 'ProGuard/R8 mapping file',
      );
      final file = File(resolved);
      if (file.lengthSync() == 0) {
        throw ShipException(
          'ProGuard/R8 mapping file `$rawMapping` is empty',
          exitCode: ExitCode.invalidFile,
        );
      }
      mappingFile = file;
    }

    File? nativeSymbolsFile;
    if (target.nativeDebugSymbols case final rawSymbols?) {
      final resolved = _resolveExistingFilePath(
        context,
        rawSymbols,
        label: 'native debug symbols archive',
      );
      final file = File(resolved);
      if (file.lengthSync() == 0) {
        throw ShipException(
          'native debug symbols archive `$rawSymbols` is empty',
          exitCode: ExitCode.invalidFile,
        );
      }
      try {
        final reader = ZipReader.fromFile(file);
        if (reader.listEntries().isEmpty) {
          throw ShipException(
            'native debug symbols archive `$rawSymbols` contains no ZIP '
            'entries',
            exitCode: ExitCode.invalidFile,
          );
        }
      } on ZipException catch (error) {
        throw ShipException(
          'native debug symbols archive `$rawSymbols` is not a valid ZIP: '
          '${error.message}',
          exitCode: ExitCode.invalidFile,
        );
      } on FileSystemException catch (error) {
        throw ShipException(
          'cannot read native debug symbols archive `$rawSymbols`: '
          '${error.osError?.message ?? error.message}',
          exitCode: ExitCode.invalidFile,
        );
      }
      nativeSymbolsFile = file;
    }

    LocalizedNotes? notes;
    if (target.releaseNotes case final notesSource?) {
      final notesVersion = _resolveNotesVersion(
        context,
        source: notesSource,
        version: version,
      );
      notes = await loadReleaseNotes(
        context,
        notesSource,
        version: notesVersion,
      );
      assertValidReleaseNotes(
        notes,
        maxChars: googlePlayReleaseNotesMaxChars,
        storeName: 'Google Play',
      );
    }

    final getToken = await _createTokenGetter(
      context,
      target.auth,
      effectiveHost,
    );

    final encodedPkg = Uri.encodeComponent(target.packageName);

    // An orphaned edit expires on its own, so this POST keeps the default of
    // not being repeated.
    final editResponse = await _sendJson(
      context,
      method: 'POST',
      apiPath: '/androidpublisher/v3/applications/$encodedPkg/edits',
      getToken: getToken,
      body: const <String, Object?>{},
    );
    final rawEditId = editResponse['id'];
    if (rawEditId is! String ||
        rawEditId.trim() != rawEditId ||
        rawEditId.contains('..')) {
      throw const ShipHttpException(
        'Google Play API returned an invalid or missing edit `id`',
      );
    }
    final String editId;
    try {
      editId = validateResourceId(rawEditId, 'Google Play edit `id`');
    } on ShipException {
      throw const ShipHttpException(
        'Google Play API returned an invalid or missing edit `id`',
      );
    }
    final encodedEditId = Uri.encodeComponent(editId);

    var committed = false;
    var deleted = false;

    try {
      // No `timeout` on the upload: the transport applies an idle timeout to
      // streamed bodies, which does not cut off a slow but moving uplink.
      final uploadResponse = await _uploadResumable(
        context,
        apiPath:
            '/upload/androidpublisher/v3/applications/$encodedPkg/edits/'
            '$encodedEditId/bundles',
        file: bundleFile,
        getToken: getToken,
      );
      final bundleJson = decodeJsonObject(
        uploadResponse,
        contextLabel: 'bundle upload',
      );
      final versionCode = _parseVersionCode(bundleJson['versionCode']);

      var uploadedMapping = false;
      if (mappingFile != null) {
        await _uploadDeobfuscationFile(
          context,
          encodedPkg: encodedPkg,
          encodedEditId: encodedEditId,
          versionCode: versionCode,
          deobfuscationType: 'proguard',
          file: mappingFile,
          getToken: getToken,
        );
        uploadedMapping = true;
      }

      var uploadedSymbols = false;
      if (nativeSymbolsFile != null) {
        await _uploadDeobfuscationFile(
          context,
          encodedPkg: encodedPkg,
          encodedEditId: encodedEditId,
          versionCode: versionCode,
          deobfuscationType: 'nativeCode',
          file: nativeSymbolsFile,
          getToken: getToken,
        );
        uploadedSymbols = true;
      }

      // `target.track.name` is already validated by `target.validate()` and may
      // contain a single `:` form-factor prefix (e.g. `wear:production`); pass
      // it directly to `_apiUri` (`Uri.replace(path: ...)`) so `:` is never
      // double-encoded to `%253A`.
      final releasePayload = <String, Object?>{
        'versionCodes': <String>['$versionCode'],
        'status': target.status.apiValue,
        'userFraction': ?target.userFraction,
        'inAppUpdatePriority': ?target.inAppUpdatePriority,
        'name': ?target.releaseName,
        if (notes != null && notes.isNotEmpty)
          'releaseNotes': _formatPlayReleaseNotes(notes),
      };
      await _sendJson(
        context,
        method: 'PUT',
        apiPath:
            '/androidpublisher/v3/applications/$encodedPkg/edits/'
            '$encodedEditId/tracks/${target.track.name}',
        getToken: getToken,
        body: <String, Object?>{
          'track': target.track.name,
          'releases': <Map<String, Object?>>[releasePayload],
        },
      );

      await _sendJson(
        context,
        method: 'POST',
        apiPath:
            '/androidpublisher/v3/applications/$encodedPkg/edits/'
            '$encodedEditId:validate',
        getToken: getToken,
      );

      if (target.validateOnly) {
        deleted = true;
        await _deleteEdit(
          context,
          encodedPkg: encodedPkg,
          encodedEditId: encodedEditId,
          getToken: getToken,
        );
        return GooglePlayUploadResult(
          packageName: target.packageName,
          editId: editId,
          versionCode: versionCode,
          track: target.track,
          status: target.status,
          validatedOnly: true,
          sentForReview: false,
          uploadedMappingFile: uploadedMapping,
          uploadedNativeDebugSymbols: uploadedSymbols,
          userFraction: target.userFraction,
          releaseName: target.releaseName,
        );
      }

      // A lost answer is never repeated: it may hide a commit that landed,
      // which would come back as 404 and read as a failure, and a CI re-run
      // would upload the same versionCode again. The one recommit below is
      // only for a 400 that says the commit was refused.
      var notSentForReview = target.changesNotSentForReview;
      // The answer's body is not read: a 2xx means Play took the commit, and
      // failing on the body would report a live release as safe to repeat.
      Future<void> sendCommit() => _send(
        context,
        method: 'POST',
        apiPath:
            '/androidpublisher/v3/applications/$encodedPkg/edits/'
            '$encodedEditId:commit',
        query: {
          if (notSentForReview) 'changesNotSentForReview': 'true',
          if (!target.cancelChangesInReview)
            'changesInReviewBehavior': 'ERROR_IF_IN_REVIEW',
        },
        getToken: getToken,
      );
      try {
        try {
          await sendCommit();
        } on ShipHttpException catch (refusal) {
          final retry = context.isInterrupted
              ? null
              : _commitRetryDecision(
                  refusal,
                  flagSent: notSentForReview,
                  allowNotSent: target.retryWithoutSendingForReview,
                );
          if (retry == null) {
            rethrow;
          }
          notSentForReview = retry;
          context.log(
            retry
                ? 'WARNING: Google Play will not send changes of this app for '
                      'review automatically; committing edit `$editId` again '
                      'with changesNotSentForReview=true '
                      '(retryWithoutSendingForReview). The release is '
                      'committed but NOT sent for review: press "Send for '
                      'review" in Google Play Console.'
                : 'Google Play sends changes of this app for review '
                      'automatically, so changesNotSentForReview is not '
                      'accepted; committing edit `$editId` again without it.',
          );
          await sendCommit();
        }
      } on ShipHttpException catch (error) {
        if (!_commitOutcomeUnknown(error)) {
          rethrow;
        }
        // The edit may have been committed, so it is never deleted.
        committed = true;
        if (context.isInterrupted) {
          throw ShipException(
            'interrupted while committing Google Play edit `$editId`; the '
            'commit may or may not have landed. Before re-running, check in '
            'Google Play Console whether versionCode $versionCode is on track '
            '`${target.track.name}`',
            exitCode: ExitCode.continuationFailed,
            cause: error,
          );
        }
        await _reportUnknownCommit(
          context,
          error: error,
          encodedPkg: encodedPkg,
          editId: editId,
          target: target,
          versionCode: versionCode,
          notSentForReview: notSentForReview,
          getToken: getToken,
        );
      }
      committed = true;

      return GooglePlayUploadResult(
        packageName: target.packageName,
        editId: editId,
        versionCode: versionCode,
        track: target.track,
        status: target.status,
        validatedOnly: false,
        sentForReview: !notSentForReview,
        uploadedMappingFile: uploadedMapping,
        uploadedNativeDebugSymbols: uploadedSymbols,
        userFraction: target.userFraction,
        releaseName: target.releaseName,
      );
    } on Object {
      if (!committed && !deleted) {
        await _deleteEditBestEffort(
          context,
          encodedPkg: encodedPkg,
          encodedEditId: encodedEditId,
          getToken: getToken,
        );
      }
      rethrow;
    }
  }

  /// The `changesNotSentForReview` value for the one recommit that follows
  /// [refusal], or `null` when [refusal] is not a refusal over the parameter.
  ///
  /// Only a `400` is looked at, and only the two wordings known from fastlane
  /// `supply`, Bitrise and Codemagic (not from Google): "must not be set"
  /// (recommit without the flag, only if it was sent) and "set the query
  /// parameter changesNotSentForReview to true" (recommit with it, only when
  /// [allowNotSent]).
  bool? _commitRetryDecision(
    ShipHttpException refusal, {
    required bool flagSent,
    required bool allowNotSent,
  }) {
    if (refusal.statusCode != 400) {
      return null;
    }
    final text = refusal.message.toLowerCase();
    if (!text.contains('changesnotsentforreview')) {
      return null;
    }
    if (text.contains('must not be set')) {
      return flagSent ? false : null;
    }
    if (text.contains(
      'set the query parameter changesnotsentforreview to true',
    )) {
      return !flagSent && allowNotSent ? true : null;
    }
    return null;
  }

  /// Whether a failed `:commit` may still have been carried out: no answer
  /// (timeout, transport error) or a `5xx`. A `4xx` is a
  /// refusal and `429` an unprocessed request.
  bool _commitOutcomeUnknown(ShipHttpException error) {
    final status = error.statusCode;
    return status == null || status >= 500;
  }

  /// Always throws: reads the target track on a fresh edit to learn whether
  /// the commit that [error] left unclear landed.
  Future<Never> _reportUnknownCommit(
    VerbContext context, {
    required ShipHttpException error,
    required String encodedPkg,
    required String editId,
    required GooglePlayTarget target,
    required int versionCode,
    required bool notSentForReview,
    required Future<String> Function() getToken,
  }) async {
    final bool? live;
    try {
      live = await _isVersionLiveOnTrack(
        context,
        encodedPkg: encodedPkg,
        target: target,
        versionCode: versionCode,
        getToken: getToken,
      );
    } on Object catch (checkError) {
      throw ShipHttpException(
        'Google Play commit of edit `$editId` (versionCode $versionCode) '
        'failed (${error.message}) and the track `${target.track.name}` '
        'could not be read to tell whether it landed ($checkError); check '
        'Google Play Console before re-running',
        statusCode: error.statusCode,
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    if (live == null) {
      throw ShipHttpException(
        'Google Play commit of edit `$editId` (versionCode $versionCode) '
        'failed (${error.message}) and the track `${target.track.name}` '
        'could not be read to tell whether it landed; check Google Play '
        'Console before re-running',
        statusCode: error.statusCode,
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    if (live) {
      const sentNote =
          '; it was committed WITHOUT being sent for review: press "Send for '
          'review" in Google Play Console';
      throw ShipException(
        'Google Play commit of edit `$editId` reported a failure '
        '(${error.message}), but versionCode $versionCode is live on track '
        '`${target.track.name}`: the commit landed; do not upload it again'
        '${notSentForReview ? sentNote : ''}',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    throw ShipHttpException(
      'Google Play commit of edit `$editId` failed (${error.message}) and '
      'versionCode $versionCode is not on track `${target.track.name}`',
      statusCode: error.statusCode,
      cause: error,
    );
  }

  Future<bool?> _isVersionLiveOnTrack(
    VerbContext context, {
    required String encodedPkg,
    required GooglePlayTarget target,
    required int versionCode,
    required Future<String> Function() getToken,
  }) async {
    final opened = await _sendJson(
      context,
      method: 'POST',
      apiPath: '/androidpublisher/v3/applications/$encodedPkg/edits',
      getToken: getToken,
      body: const <String, Object?>{},
    );
    final id = opened['id'];
    if (id is! String) {
      return null;
    }
    final String safeId;
    try {
      safeId = validateResourceId(id, 'edit id');
    } on ShipException {
      return null;
    }
    final encodedId = Uri.encodeComponent(safeId);
    try {
      final track = await _sendJson(
        context,
        method: 'GET',
        apiPath:
            '/androidpublisher/v3/applications/$encodedPkg/edits/$encodedId/'
            'tracks/${target.track.name}',
        getToken: getToken,
      );
      final releases = track['releases'];
      if (releases is! List) {
        return false;
      }
      return releases.any(
        (release) =>
            release is Map &&
            release['versionCodes'] is List &&
            (release['versionCodes'] as List).any(
              (code) => '$code' == '$versionCode',
            ),
      );
    } finally {
      await _deleteEditBestEffort(
        context,
        encodedPkg: encodedPkg,
        encodedEditId: encodedId,
        getToken: getToken,
      );
    }
  }

  Future<Future<String> Function()> _createTokenGetter(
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

  Future<String> _resolveServiceAccountToken(
    VerbContext context,
    ServiceAccountPlayAuth auth,
    ShipHost host,
  ) async {
    final creds = await _resolveServiceAccount(context, auth, host);
    return _exchangeOrGetCachedToken(context, creds, host);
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
  ) async {
    final nowSeconds = _now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final cached = _tokenCache[creds.cacheKey];
    if (cached != null &&
        nowSeconds >= cached.issuedAtSeconds &&
        cached.expiresAtSeconds - nowSeconds >= refreshLeewaySeconds) {
      return cached.token;
    }

    final JwtSigner signer;
    try {
      signer = _signerFactory(creds.privateKeyPem);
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

    final expSeconds = nowSeconds + assertionLifetimeSeconds;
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

    final formBody = Uint8List.fromList(
      utf8.encode(
        Uri(
          queryParameters: {
            'grant_type': googleJwtBearerGrantType,
            'assertion': assertion,
          },
        ).query,
      ),
    );

    final response = await sendWithRetry(
      context,
      transport,
      () => ShipHttpRequest(
        method: 'POST',
        uri: creds.tokenUri,
        headers: const {
          'Content-Type': 'application/x-www-form-urlencoded',
          'Accept': 'application/json',
        },
        bodyBytes: formBody,
      ),
      maxAttempts: maxAttempts,
      retryNonIdempotent: true,
      sleep: sleep,
      now: _now,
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
    final expiresInRaw = payload['expires_in'];
    final expiresIn = expiresInRaw is int && expiresInRaw > 0
        ? expiresInRaw
        : assertionLifetimeSeconds;

    emitCiMask(context, accessToken, host: host);
    _tokenCache[creds.cacheKey] = CachedAccessToken(
      token: accessToken,
      issuedAtSeconds: nowSeconds,
      expiresAtSeconds: nowSeconds + expiresIn,
    );
    return accessToken;
  }

  Future<ShipHttpResponse> _uploadResumable(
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

  Future<void> _uploadDeobfuscationFile(
    VerbContext context, {
    required String encodedPkg,
    required String encodedEditId,
    required int versionCode,
    required String deobfuscationType,
    required File file,
    required Future<String> Function() getToken,
  }) async {
    await _uploadResumable(
      context,
      apiPath:
          '/upload/androidpublisher/v3/applications/$encodedPkg/edits/'
          '$encodedEditId/apks/$versionCode/deobfuscationFiles/'
          '$deobfuscationType',
      file: file,
      getToken: getToken,
    );
  }

  Future<Map<String, Object?>> _sendJson(
    VerbContext context, {
    required String method,
    required String apiPath,
    required Future<String> Function() getToken,
    Map<String, String>? query,
    Map<String, Object?>? body,
  }) async {
    final response = await _send(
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
  Future<ShipHttpResponse> _send(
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

  Future<void> _deleteEdit(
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

  Future<void> _deleteEditBestEffort(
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
        now: _now,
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
      now: _now,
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

int _parseVersionCode(Object? raw) {
  final parsed = switch (raw) {
    final int value => value,
    final String text => int.tryParse(text.trim(), radix: 10),
    _ => null,
  };
  if (parsed == null || parsed < 1) {
    throw ShipHttpException(
      'Google Play bundle upload response returned invalid `versionCode`: '
      '`$raw`',
    );
  }
  return parsed;
}

List<Map<String, String>> _formatPlayReleaseNotes(LocalizedNotes notes) {
  final locales = notes.locales.toList()..sort();
  return <Map<String, String>>[
    for (final locale in locales)
      <String, String>{'language': locale, 'text': notes[locale]!},
  ];
}

String _resolveExistingFilePath(
  VerbContext context,
  String path, {
  required String label,
}) {
  final resolved = resolveAgainstRoot(context, path, label: '$label path');
  if (!File(resolved).existsSync() || !FileSystemEntity.isFileSync(resolved)) {
    throw ShipException(
      '$label `$path` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return resolved;
}

String _resolveNotesVersion(
  VerbContext context, {
  required ReleaseNotesSource source,
  required String? version,
}) {
  if (version != null && version.trim().isNotEmpty) {
    return version.trim();
  }
  if (source is ChangelogReleaseNotes) {
    try {
      return AppVersion.fromPubspec(context).versionName;
    } on ShipException {
      throw const ShipException(
        'ChangelogReleaseNotes requires `version` (or a valid `pubspec.yaml` '
        'in the repository root)',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  return '';
}
