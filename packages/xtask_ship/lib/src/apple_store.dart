/// App Store Connect and TestFlight upload (`xcrun altool`), build processing
/// polling, TestFlight group/localization configuration, and App Store release
/// submission via the App Store Connect REST API v1.
library;

import 'package:xtask/xtask.dart';

import 'apple_build.dart';
import 'apple_config.dart';
import 'asc_auth.dart';
import 'crypto.dart';
import 'http_transport.dart';
import 'platform.dart';
import 'polling.dart';
import 'release_notes.dart';
import 'secret.dart';
import 'version.dart';

/// Maximum release-notes length per locale on App Store Connect and TestFlight
/// (`4000` characters).
const int appStoreMaxReleaseNotesLength = appStoreReleaseNotesMaxChars;

final _safeAscId = RegExp(r'^[A-Za-z0-9._-]+$');

/// Summary of an App Store Connect `builds` resource.
final class AscBuild {
  /// Creates an [AscBuild].
  const AscBuild({
    required this.id,
    required this.version,
    required this.processingState,
    this.usesNonExemptEncryption,
    this.expired = false,
    this.uploadedDate,
    this.preReleaseVersion,
  });

  /// Parses an App Store Connect `builds` JSON:API resource object.
  factory AscBuild.fromJson(
    Map<String, Object?> resource, {
    String? preReleaseVersion,
  }) {
    final id = _requireStringField(resource, 'id', 'build resource');
    final attributes = _optionalMap(resource['attributes']);
    final version = _optionalString(attributes?['version']) ?? '';
    final processingState =
        _optionalString(attributes?['processingState']) ?? 'PROCESSING';
    final usesEncryption = attributes?['usesNonExemptEncryption'];
    final expired = attributes?['expired'];
    final rawUploaded = _optionalString(attributes?['uploadedDate']);
    DateTime? uploadedDate;
    if (rawUploaded != null) {
      uploadedDate = DateTime.tryParse(rawUploaded)?.toUtc();
    }
    return AscBuild(
      id: id,
      version: version,
      processingState: processingState,
      usesNonExemptEncryption: usesEncryption is bool ? usesEncryption : null,
      expired: expired is bool && expired,
      uploadedDate: uploadedDate,
      preReleaseVersion: preReleaseVersion,
    );
  }

  /// App Store Connect build resource ID.
  final String id;

  /// Build number (`CFBundleVersion`, stored by ASC in `attributes.version`).
  final String version;

  /// App Store Connect processing state (`PROCESSING`, `FAILED`, `INVALID`, or
  /// `VALID`).
  final String processingState;

  /// Export-compliance encryption declaration on the build, if set.
  final bool? usesNonExemptEncryption;

  /// Whether the build has expired for testing.
  final bool expired;

  /// Upload timestamp in UTC, if returned by App Store Connect.
  final DateTime? uploadedDate;

  /// Marketing version (`CFBundleShortVersionString`), if known.
  final String? preReleaseVersion;

  @override
  String toString() =>
      'AscBuild(id: $id, version: $version, state: $processingState)';
}

/// Result of [AppStoreConnectReleaseClient.prepareAppStoreRelease].
final class AppStoreReleaseResult {
  /// Creates an [AppStoreReleaseResult].
  const AppStoreReleaseResult({
    required this.appStoreVersionId,
    required this.buildId,
    required this.version,
    required this.platform,
    required this.createdVersion,
    this.reviewSubmissionId,
  });

  /// App Store Connect `appStoreVersions` resource ID.
  final String appStoreVersionId;

  /// Attached `builds` resource ID.
  final String buildId;

  /// Marketing version string (`versionString`, e.g. `1.2.3`).
  final String version;

  /// Target platform of the App Store version.
  final ApplePlatform platform;

  /// Whether a new `appStoreVersions` resource was created (`false` when an
  /// existing editable version was reused).
  final bool createdVersion;

  /// Created `reviewSubmissions` ID when `submitForReview` was `true`.
  final String? reviewSubmissionId;
}

/// High-level App Store Connect release and TestFlight workflow client built on
/// top of [AscApiClient].
final class AppStoreConnectReleaseClient {
  /// Creates an [AppStoreConnectReleaseClient] wrapping [api].
  const AppStoreConnectReleaseClient(this.api);

  /// Underlying authenticated App Store Connect REST API v1 client.
  final AscApiClient api;

  /// Looks up the numeric App Store Connect app ID for [bundleId], or returns
  /// `null` if no matching app exists.
  Future<String?> findAppIdByBundleId(
    VerbContext context,
    String bundleId,
  ) async {
    final trimmed = bundleId.trim();
    if (trimmed.isEmpty) {
      throw const ShipException(
        'bundleId must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final response = await api.getJson(
      context,
      '/apps',
      query: {'filter[bundleId]': trimmed, 'limit': '1'},
    );
    final items = _dataList(response);
    if (items.isEmpty) {
      return null;
    }
    return _optionalString(items.first['id']);
  }

  /// Queries App Store Connect for a build matching [appId], marketing
  /// [version] (`CFBundleShortVersionString`), and [buildNumber]
  /// (`CFBundleVersion`).
  ///
  /// Returns `null` when the build has not yet appeared in App Store Connect.
  Future<AscBuild?> findBuild(
    VerbContext context, {
    required String appId,
    required String version,
    required String buildNumber,
  }) async {
    final safeAppId = _validateResourceId(appId, 'appId');
    final trimmedVersion = version.trim();
    final trimmedBuild = buildNumber.trim();
    if (trimmedVersion.isEmpty || trimmedBuild.isEmpty) {
      throw const ShipException(
        'version and buildNumber must not be empty when querying builds',
        exitCode: ExitCode.invalidFile,
      );
    }
    final response = await api.getJson(
      context,
      '/builds',
      query: {
        'filter[app]': safeAppId,
        'filter[version]': trimmedBuild,
        'filter[preReleaseVersion.version]': trimmedVersion,
        'sort': '-uploadedDate',
        'limit': '10',
      },
    );
    final items = _dataList(response);
    if (items.isEmpty) {
      return null;
    }
    return AscBuild.fromJson(items.first, preReleaseVersion: trimmedVersion);
  }

  /// Polls App Store Connect via [pollUntil] until the uploaded build reaches
  /// `VALID`, failing immediately on `INVALID`, `FAILED`, timeout, or
  /// [VerbContext.isInterrupted].
  Future<AscBuild> waitForBuildProcessing(
    VerbContext context, {
    required String appId,
    required String version,
    required String buildNumber,
    List<Duration> waits = defaultAppleBuildProcessingWaits,
    Future<void> Function(Duration delay)? sleep,
  }) async {
    final result = await pollUntil<AscBuild>(
      context,
      waits: waits,
      sleep: sleep,
      label: 'App Store Connect build $version ($buildNumber) processing',
      check: (_) async {
        final build = await findBuild(
          context,
          appId: appId,
          version: version,
          buildNumber: buildNumber,
        );
        if (build == null) {
          return PollResult<AscBuild>.pending(
            message:
                'build $version ($buildNumber) not yet visible in App Store '
                'Connect',
          );
        }
        return switch (build.processingState.toUpperCase()) {
          'VALID' => PollResult<AscBuild>.succeeded(
            build,
            message: 'build ${build.id} is VALID',
          ),
          'INVALID' || 'FAILED' => PollResult<AscBuild>.failed(
            message:
                'build ${build.id} processing ended with state '
                '${build.processingState}',
          ),
          _ => PollResult<AscBuild>.pending(
            message: 'build ${build.id} state: ${build.processingState}',
          ),
        };
      },
    );

    if (result.isSucceeded && result.value != null) {
      return result.value!;
    }
    if (result.interrupted) {
      throw ShipException(
        'interrupted while waiting for build $version ($buildNumber) '
        'processing',
      );
    }
    if (result.timedOut) {
      throw ShipException(
        'timed out waiting for build $version ($buildNumber) processing'
        '${result.message == null ? '' : ' (${result.message})'}',
      );
    }
    throw ShipException(
      result.message ??
          'App Store Connect build $version ($buildNumber) processing failed',
    );
  }

  /// Configures TestFlight settings for [buildId]: validates release notes
  /// (`<= 4000` characters per locale), sets `usesNonExemptEncryption` if
  /// specified, updates `betaBuildLocalizations`, attaches
  /// [TestFlightOptions.betaGroups], and optionally submits
  /// `betaAppReviewSubmissions` when [TestFlightOptions.distributeExternal] is
  /// `true`.
  ///
  /// When [appId] is supplied, entries in [TestFlightOptions.betaGroups] are
  /// matched by either beta group ID or group name via `GET /v1/betaGroups`.
  /// When [appId] is omitted, entries are used directly as beta group IDs.
  Future<void> configureTestFlight(
    VerbContext context, {
    required String buildId,
    required TestFlightOptions options,
    required String version,
    String? appId,
  }) async {
    final safeBuildId = _validateResourceId(buildId, 'buildId');

    LocalizedNotes? notes;
    if (options.releaseNotes case final notesSource?) {
      notes = await loadReleaseNotes(context, notesSource, version: version);
      assertValidReleaseNotes(
        notes,
        maxChars: appStoreMaxReleaseNotesLength,
        storeName: 'TestFlight',
      );
    }

    if (options.usesNonExemptEncryption case final usesEncryption?) {
      await api.patchJson(context, '/builds/$safeBuildId', {
        'data': {
          'type': 'builds',
          'id': safeBuildId,
          'attributes': {'usesNonExemptEncryption': usesEncryption},
        },
      });
    }

    if (notes != null && notes.isNotEmpty) {
      final existingResponse = await api.getJson(
        context,
        '/builds/$safeBuildId/betaBuildLocalizations',
      );
      final existingByLocale = _mapLocalizationsByLocale(existingResponse);
      final locales = notes.byLocale.keys.toList()..sort();

      for (final locale in locales) {
        final whatsNew = notes.byLocale[locale]!;
        final existingId = existingByLocale[locale];
        if (existingId != null) {
          final safeLocId = _validateResourceId(
            existingId,
            'betaBuildLocalizationId',
          );
          await api.patchJson(context, '/betaBuildLocalizations/$safeLocId', {
            'data': {
              'type': 'betaBuildLocalizations',
              'id': safeLocId,
              'attributes': {'whatsNew': whatsNew},
            },
          });
        } else {
          await api.postJson(context, '/betaBuildLocalizations', {
            'data': {
              'type': 'betaBuildLocalizations',
              'attributes': {'locale': locale, 'whatsNew': whatsNew},
              'relationships': {
                'build': {
                  'data': {'type': 'builds', 'id': safeBuildId},
                },
              },
            },
          });
        }
      }
    }

    if (options.betaGroups.isNotEmpty) {
      final groupIds = await _resolveBetaGroupIds(
        context,
        requested: options.betaGroups,
        appId: appId,
      );
      await api.postJson(
        context,
        '/builds/$safeBuildId/relationships/betaGroups',
        {
          'data': [
            for (final groupId in groupIds)
              {'type': 'betaGroups', 'id': groupId},
          ],
        },
      );
    }

    if (options.distributeExternal) {
      await api.postJson(context, '/betaAppReviewSubmissions', {
        'data': {
          'type': 'betaAppReviewSubmissions',
          'relationships': {
            'build': {
              'data': {'type': 'builds', 'id': safeBuildId},
            },
          },
        },
      });
    }
  }

  /// Prepares an App Store release version for [appId]: validates release
  /// notes (`<= 4000` characters per locale), finds or creates the
  /// `appStoreVersions` resource for [platform] and [version], attaches
  /// [buildId], configures phased release if enabled, updates localized
  /// `whatsNew`, and optionally creates and submits a `reviewSubmissions`
  /// record when [AppStoreReleaseOptions.submitForReview] is `true` (`false`
  /// by default).
  Future<AppStoreReleaseResult> prepareAppStoreRelease(
    VerbContext context, {
    required String appId,
    required String buildId,
    required ApplePlatform platform,
    required String version,
    required AppStoreReleaseOptions options,
    String? releaseNotesVersion,
  }) async {
    final safeAppId = _validateResourceId(appId, 'appId');
    final safeBuildId = _validateResourceId(buildId, 'buildId');
    final trimmedVersion = version.trim();
    if (trimmedVersion.isEmpty) {
      throw const ShipException(
        'App Store version string must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }

    LocalizedNotes? notes;
    if (options.releaseNotes case final notesSource?) {
      notes = await loadReleaseNotes(
        context,
        notesSource,
        version: releaseNotesVersion ?? trimmedVersion,
      );
      assertValidReleaseNotes(
        notes,
        maxChars: appStoreMaxReleaseNotesLength,
        storeName: 'App Store',
      );
    }

    final versionsResponse = await api.getJson(
      context,
      '/apps/$safeAppId/appStoreVersions',
      query: {
        'filter[platform]': platform.ascValue,
        'filter[versionString]': trimmedVersion,
      },
    );
    final existingVersions = _dataList(versionsResponse);

    final String versionId;
    final bool createdVersion;
    if (existingVersions.isNotEmpty) {
      versionId = _validateResourceId(
        _requireStringField(
          existingVersions.first,
          'id',
          'appStoreVersions resource',
        ),
        'appStoreVersionId',
      );
      createdVersion = false;
    } else {
      final created = await api.postJson(context, '/appStoreVersions', {
        'data': {
          'type': 'appStoreVersions',
          'attributes': {
            'platform': platform.ascValue,
            'versionString': trimmedVersion,
          },
          'relationships': {
            'app': {
              'data': {'type': 'apps', 'id': safeAppId},
            },
          },
        },
      });
      final createdData = _optionalMap(created['data']);
      versionId = _validateResourceId(
        _requireStringField(
          createdData ?? const <String, Object?>{},
          'id',
          'created appStoreVersions resource',
        ),
        'appStoreVersionId',
      );
      createdVersion = true;
    }

    await api.patchJson(
      context,
      '/appStoreVersions/$versionId/relationships/build',
      {
        'data': {'type': 'builds', 'id': safeBuildId},
      },
    );

    if (options.phasedRelease) {
      await api.postJson(context, '/appStoreVersionPhasedReleases', {
        'data': {
          'type': 'appStoreVersionPhasedReleases',
          'attributes': {'phasedReleaseState': 'ACTIVE'},
          'relationships': {
            'appStoreVersion': {
              'data': {'type': 'appStoreVersions', 'id': versionId},
            },
          },
        },
      });
    }

    if (notes != null && notes.isNotEmpty) {
      final locResponse = await api.getJson(
        context,
        '/appStoreVersions/$versionId/appStoreVersionLocalizations',
      );
      final existingByLocale = _mapLocalizationsByLocale(locResponse);
      final locales = notes.byLocale.keys.toList()..sort();

      for (final locale in locales) {
        final whatsNew = notes.byLocale[locale]!;
        final existingId = existingByLocale[locale];
        if (existingId != null) {
          final safeLocId = _validateResourceId(
            existingId,
            'appStoreVersionLocalizationId',
          );
          await api.patchJson(
            context,
            '/appStoreVersionLocalizations/$safeLocId',
            {
              'data': {
                'type': 'appStoreVersionLocalizations',
                'id': safeLocId,
                'attributes': {'whatsNew': whatsNew},
              },
            },
          );
        } else {
          await api.postJson(context, '/appStoreVersionLocalizations', {
            'data': {
              'type': 'appStoreVersionLocalizations',
              'attributes': {'locale': locale, 'whatsNew': whatsNew},
              'relationships': {
                'appStoreVersion': {
                  'data': {'type': 'appStoreVersions', 'id': versionId},
                },
              },
            },
          });
        }
      }
    }

    String? reviewSubmissionId;
    if (options.submitForReview) {
      final submissionResponse = await api.postJson(
        context,
        '/reviewSubmissions',
        {
          'data': {
            'type': 'reviewSubmissions',
            'attributes': {'platform': platform.ascValue},
            'relationships': {
              'app': {
                'data': {'type': 'apps', 'id': safeAppId},
              },
            },
          },
        },
      );
      final submissionData = _optionalMap(submissionResponse['data']);
      final safeSubId = _validateResourceId(
        _requireStringField(
          submissionData ?? const <String, Object?>{},
          'id',
          'reviewSubmissions resource',
        ),
        'reviewSubmissionId',
      );

      await api.postJson(context, '/reviewSubmissionItems', {
        'data': {
          'type': 'reviewSubmissionItems',
          'relationships': {
            'reviewSubmission': {
              'data': {'type': 'reviewSubmissions', 'id': safeSubId},
            },
            'appStoreVersion': {
              'data': {'type': 'appStoreVersions', 'id': versionId},
            },
          },
        },
      });

      await api.patchJson(context, '/reviewSubmissions/$safeSubId', {
        'data': {
          'type': 'reviewSubmissions',
          'id': safeSubId,
          'attributes': {'submitted': true},
        },
      });
      reviewSubmissionId = safeSubId;
    }

    return AppStoreReleaseResult(
      appStoreVersionId: versionId,
      buildId: safeBuildId,
      version: trimmedVersion,
      platform: platform,
      createdVersion: createdVersion,
      reviewSubmissionId: reviewSubmissionId,
    );
  }

  Future<List<String>> _resolveBetaGroupIds(
    VerbContext context, {
    required List<String> requested,
    required String? appId,
  }) async {
    final cleaned = <String>[];
    for (final item in requested) {
      final trimmed = item.trim();
      if (trimmed.isEmpty) {
        throw const ShipException(
          'TestFlight beta group name/ID must not be empty',
          exitCode: ExitCode.invalidFile,
        );
      }
      cleaned.add(trimmed);
    }

    if (appId == null) {
      return [
        for (final id in cleaned) _validateResourceId(id, 'betaGroupId'),
      ];
    }

    final safeAppId = _validateResourceId(appId, 'appId');
    final response = await api.getJson(
      context,
      '/betaGroups',
      query: {'filter[app]': safeAppId, 'limit': '200'},
    );
    final byId = <String, String>{};
    final byName = <String, String>{};
    for (final group in _dataList(response)) {
      final id = _optionalString(group['id']);
      if (id == null) {
        continue;
      }
      byId[id] = id;
      final attrs = _optionalMap(group['attributes']);
      final name = _optionalString(attrs?['name']);
      if (name != null) {
        byName[name] = id;
      }
    }

    final resolved = <String>[];
    for (final entry in cleaned) {
      final matched = byId[entry] ?? byName[entry];
      if (matched == null) {
        throw ShipException(
          'TestFlight beta group `$entry` not found for app `$safeAppId`',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (!resolved.contains(matched)) {
        resolved.add(matched);
      }
    }
    return resolved;
  }
}

/// Uploads an iOS `.ipa` or macOS `.pkg` artifact to App Store Connect via
/// `xcrun altool` using an ephemeral scratch `.p8` key, and optionally runs
/// post-upload build processing polling, TestFlight configuration, and App
/// Store release preparation.
///
/// Pre-flight checks run BEFORE uploading:
/// - refuses off macOS (`ExitCode.taskFailed`);
/// - verifies the artifact matches [AppleApp.platform] (`.ipa` for iOS,
///   `.pkg` for macOS) and passes [verifyAppleArtifact];
/// - loads and validates any configured TestFlight or App Store release notes
///   (`<= 4000` characters per locale).
///
/// If the `xcrun altool` upload succeeds and ANY subsequent post-upload step
/// fails (or is interrupted), returns [ExitCode.continuationFailed] (`4`) so
/// pipelines know the binary is already uploaded to App Store Connect.
Future<int> uploadToAppStore(
  VerbContext context,
  AppleApp app, {
  required String artifactPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  AscApiKey? ascApiKey,
  TestFlightOptions? testFlight,
  AppStoreReleaseOptions? appStoreRelease,
  bool validateOnly = false,
  bool useUploadApp = false,
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  Future<void> Function(Duration delay)? sleep,
  DateTime Function()? now,
  ShipHost? host,
}) async {
  DartIoShipHttpClient? ownedHttpClient;
  try {
    final effectiveHost = host ?? ShipHost.current();
    if (!effectiveHost.isMacOS) {
      throw ShipException(
        'App Store Connect upload requires macOS (`xcrun altool`); '
        'current host: ${effectiveHost.operatingSystem}',
      );
    }

    final effectiveKeySpec = ascApiKey ?? app.ascApiKey;
    if (effectiveKeySpec == null) {
      throw const ShipException(
        'App Store Connect upload requires an AscApiKey',
        exitCode: ExitCode.invalidFile,
      );
    }

    final expectedExt = app.platform == ApplePlatform.ios ? '.ipa' : '.pkg';
    if (!artifactPath.toLowerCase().endsWith(expectedExt)) {
      throw ShipException(
        'App Store Connect upload for ${app.platform.name} requires a '
        '`$expectedExt` artifact, got `$artifactPath`',
        exitCode: ExitCode.invalidFile,
      );
    }

    final needsPostUpload =
        !validateOnly && (testFlight != null || appStoreRelease != null);
    final effectiveVersion = await _resolveUploadVersion(
      context,
      app: app,
      version: version,
      buildNumber: buildNumber,
      required: needsPostUpload,
      host: effectiveHost,
    );

    // Pre-flight artifact check before upload.
    final verification = await verifyAppleArtifact(
      context,
      artifactPath,
      expectedBundleId: app.bundleId,
      expectedVersion: effectiveVersion,
      host: effectiveHost,
    );

    // Pre-flight release notes validation BEFORE uploading binary.
    final notesVersion =
        effectiveVersion?.versionName ?? verification.shortVersion ?? '';
    if (testFlight?.releaseNotes case final tfNotes?) {
      final loaded = await loadReleaseNotes(
        context,
        tfNotes,
        version: notesVersion,
      );
      assertValidReleaseNotes(
        loaded,
        maxChars: appStoreMaxReleaseNotesLength,
        storeName: 'TestFlight',
      );
    }
    if (appStoreRelease?.releaseNotes case final asNotes?) {
      final loaded = await loadReleaseNotes(
        context,
        asNotes,
        version: notesVersion,
      );
      assertValidReleaseNotes(
        loaded,
        maxChars: appStoreMaxReleaseNotesLength,
        storeName: 'App Store',
      );
    }

    final resolvedKey = await resolveAscApiKey(
      context,
      effectiveKeySpec,
      host: effectiveHost,
    );
    emitCiMask(context, resolvedKey.privateKeyPem, host: effectiveHost);

    AppStoreConnectReleaseClient? releaseClient;
    AppStoreConnectReleaseClient ensureReleaseClient() {
      if (releaseClient case final existing?) {
        return existing;
      }
      final effectiveTransport =
          transport ?? (ownedHttpClient ??= DartIoShipHttpClient()).send;
      final ascApi = AscApiClient(
        key: resolvedKey,
        transport: effectiveTransport,
        signer: jwtSigner,
        baseUri: ascBaseUri,
        now: now,
        sleep: sleep,
      );
      return releaseClient = AppStoreConnectReleaseClient(ascApi);
    }

    var resolvedAppleId = app.appleId?.trim();
    if (resolvedAppleId != null && resolvedAppleId.isEmpty) {
      resolvedAppleId = null;
    }
    if (resolvedAppleId == null && needsPostUpload) {
      final lookedUp = await ensureReleaseClient().findAppIdByBundleId(
        context,
        app.bundleId,
      );
      if (lookedUp == null) {
        throw ShipException(
          'no App Store Connect app found for bundleId `${app.bundleId}`; '
          'set AppleApp.appleId or register the app first',
          exitCode: ExitCode.invalidFile,
        );
      }
      resolvedAppleId = lookedUp;
    }

    // Execute upload with materialized .p8 in scratch dir via
    // API_PRIVATE_KEYS_DIR.
    final uploadCode = await context.withScratchDir((scratch) async {
      await resolvedKey.materializeP8(context, scratch, host: effectiveHost);
      final altoolArgv = _buildAltoolArgv(
        app: app,
        artifactPath: verification.artifactPath,
        appleId: resolvedAppleId,
        version: effectiveVersion,
        key: resolvedKey,
        validateOnly: validateOnly,
        useUploadApp: useUploadApp,
      );
      if (context.isInterrupted) {
        context.log('interrupted before xcrun altool upload');
        return ExitCode.taskFailed;
      }
      final code = await context.run(
        altoolArgv,
        env: {'API_PRIVATE_KEYS_DIR': scratch.path},
      );
      if (context.isInterrupted) {
        context.log('interrupted during xcrun altool upload');
        return ExitCode.taskFailed;
      }
      if (code == ExitCode.missingTool) {
        context.log('macOS `xcrun` CLI not found on PATH');
        return ExitCode.missingTool;
      }
      if (code != ExitCode.success) {
        context.log('`xcrun altool` failed (exit $code)');
        return ExitCode.taskFailed;
      }
      return ExitCode.success;
    }, prefix: 'xtask_altool_');

    if (uploadCode != ExitCode.success || validateOnly || !needsPostUpload) {
      return uploadCode;
    }

    // Upload has SUCCEEDED on App Store Connect; any failure from here onward
    // MUST return ExitCode.continuationFailed (4).
    context.log(
      'App Store Connect upload succeeded for ${app.bundleId} '
      '(${effectiveVersion!.iosShortVersion}+'
      '${effectiveVersion.iosBundleVersion})',
    );

    try {
      if (context.isInterrupted) {
        context.log(
          'App Store Connect upload succeeded, but post-upload configuration '
          'was interrupted',
        );
        return ExitCode.continuationFailed;
      }

      final client = ensureReleaseClient();
      final appId = resolvedAppleId!;
      final shortVersion = effectiveVersion.iosShortVersion;
      final bundleVersion = effectiveVersion.iosBundleVersion;

      final shouldWait =
          (testFlight?.waitForProcessing ?? false) ||
          (appStoreRelease?.waitForProcessing ?? false);
      final waits = (testFlight?.waitForProcessing ?? false)
          ? testFlight!.waits
          : (appStoreRelease?.waitForProcessing ?? false)
          ? appStoreRelease!.waits
          : defaultAppleBuildProcessingWaits;

      final AscBuild build;
      if (shouldWait) {
        build = await client.waitForBuildProcessing(
          context,
          appId: appId,
          version: shortVersion,
          buildNumber: bundleVersion,
          waits: waits,
          sleep: sleep,
        );
      } else {
        final found = await client.findBuild(
          context,
          appId: appId,
          version: shortVersion,
          buildNumber: bundleVersion,
        );
        if (found == null) {
          throw ShipException(
            'uploaded build $shortVersion ($bundleVersion) was not found in '
            'App Store Connect',
          );
        }
        build = found;
      }

      if (testFlight case final tfOptions?) {
        await client.configureTestFlight(
          context,
          buildId: build.id,
          options: tfOptions,
          version: effectiveVersion.versionName,
          appId: appId,
        );
      }

      if (appStoreRelease case final releaseOptions?) {
        await client.prepareAppStoreRelease(
          context,
          appId: appId,
          buildId: build.id,
          platform: app.platform,
          version: shortVersion,
          options: releaseOptions,
          releaseNotesVersion: effectiveVersion.versionName,
        );
      }

      if (context.isInterrupted) {
        context.log(
          'App Store Connect upload succeeded, but post-upload step was '
          'interrupted',
        );
        return ExitCode.continuationFailed;
      }
      return ExitCode.success;
    } on Object catch (error) {
      final sanitized = resolvedKey.privateKeyPem.isEmpty
          ? '$error'
          : '$error'.replaceAll(resolvedKey.privateKeyPem, '<redacted>');
      context.log(
        'App Store Connect upload succeeded, but post-upload step failed: '
        '$sanitized',
      );
      return ExitCode.continuationFailed;
    }
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  } finally {
    ownedHttpClient?.close();
  }
}

/// `do:` verb wrapping [uploadToAppStore].
Verb appStoreUpload(
  AppleApp app, {
  required String artifactPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  AscApiKey? ascApiKey,
  TestFlightOptions? testFlight,
  AppStoreReleaseOptions? appStoreRelease,
  bool validateOnly = false,
  bool useUploadApp = false,
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  Future<void> Function(Duration delay)? sleep,
  DateTime Function()? now,
  ShipHost? host,
}) =>
    (context) => uploadToAppStore(
      context,
      app,
      artifactPath: artifactPath,
      version: version,
      buildNumber: buildNumber,
      ascApiKey: ascApiKey,
      testFlight: testFlight,
      appStoreRelease: appStoreRelease,
      validateOnly: validateOnly,
      useUploadApp: useUploadApp,
      transport: transport,
      jwtSigner: jwtSigner,
      ascBaseUri: ascBaseUri,
      sleep: sleep,
      now: now,
      host: host,
    );

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

Future<AppVersion?> _resolveUploadVersion(
  VerbContext context, {
  required AppleApp app,
  required AppVersion? version,
  required BuildNumberSource? buildNumber,
  required bool required,
  required ShipHost host,
}) async {
  AppVersion? resolved;
  if (version != null) {
    resolved = version;
  } else if (buildNumber != null) {
    resolved = await resolveAppVersion(
      context,
      directory: app.projectDir,
      buildNumber: buildNumber,
      host: host,
    );
  } else if (required) {
    resolved = AppVersion.fromPubspec(context, directory: app.projectDir);
  }

  if (resolved != null) {
    try {
      resolved
        ..iosShortVersion
        ..iosBundleVersion;
    } on FormatException catch (error) {
      throw ShipException(
        'invalid Apple version `$resolved`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  return resolved;
}

List<String> _buildAltoolArgv({
  required AppleApp app,
  required String artifactPath,
  required String? appleId,
  required AppVersion? version,
  required ResolvedAscApiKey key,
  required bool validateOnly,
  required bool useUploadApp,
}) {
  if (!useUploadApp && appleId != null && version != null) {
    return <String>[
      'xcrun',
      'altool',
      if (validateOnly) '--validate-package' else '--upload-package',
      artifactPath,
      '--type',
      app.platform.altoolType,
      '--apple-id',
      appleId,
      '--bundle-id',
      app.bundleId,
      '--bundle-short-version-string',
      version.iosShortVersion,
      '--bundle-version',
      version.iosBundleVersion,
      '--apiKey',
      key.keyId,
      '--apiIssuer',
      key.issuerId,
    ];
  }
  return <String>[
    'xcrun',
    'altool',
    if (validateOnly) '--validate-app' else '--upload-app',
    '-f',
    artifactPath,
    '-t',
    app.platform.altoolType,
    '--apiKey',
    key.keyId,
    '--apiIssuer',
    key.issuerId,
  ];
}

String _validateResourceId(String raw, String fieldName) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || !_safeAscId.hasMatch(trimmed)) {
    throw ShipException(
      'invalid App Store Connect $fieldName `$raw`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed;
}

List<Map<String, Object?>> _dataList(Map<String, Object?> response) {
  final raw = response['data'];
  if (raw is! List<Object?>) {
    return const [];
  }
  return [
    for (final item in raw)
      if (item is Map<String, Object?>) item,
  ];
}

Map<String, String> _mapLocalizationsByLocale(Map<String, Object?> response) {
  final result = <String, String>{};
  for (final item in _dataList(response)) {
    final id = _optionalString(item['id']);
    final attrs = _optionalMap(item['attributes']);
    final locale = _optionalString(attrs?['locale']);
    if (id != null && locale != null) {
      result[locale] = id;
    }
  }
  return result;
}

Map<String, Object?>? _optionalMap(Object? value) =>
    value is Map<String, Object?> ? value : null;

String? _optionalString(Object? value) {
  if (value is! String) {
    return null;
  }
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String _requireStringField(
  Map<String, Object?> map,
  String key,
  String contextLabel,
) {
  final value = _optionalString(map[key]);
  if (value == null) {
    throw ShipException(
      'App Store Connect $contextLabel missing required `$key`',
    );
  }
  return value;
}
