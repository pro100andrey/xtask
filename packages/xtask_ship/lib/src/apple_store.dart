/// App Store Connect and TestFlight upload (`xcrun altool`), build processing
/// polling, TestFlight group/localization configuration, and App Store release
/// submission via the App Store Connect REST API v1.
library;

import 'package:xtask/xtask.dart';

import '_internal.dart';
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

// `READY_FOR_REVIEW` is the draft a run leaves behind once the version is
// attached to a review submission that is not submitted yet: a rerun reuses
// it instead of creating a second version with the same version string.
const _editableAppVersionStates =
    'PREPARE_FOR_SUBMISSION,DEVELOPER_REJECTED,REJECTED,'
    'METADATA_REJECTED,INVALID_BINARY,READY_FOR_REVIEW';

// A version in one of these states was submitted already.
const _submittedAppVersionStates = {'WAITING_FOR_REVIEW', 'IN_REVIEW'};

const _openReviewSubmissionStates =
    'READY_FOR_REVIEW,WAITING_FOR_REVIEW,IN_REVIEW,UNRESOLVED_ISSUES';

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
    this.alreadySubmitted = false,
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

  /// Whether the version was already `WAITING_FOR_REVIEW` / `IN_REVIEW` with
  /// this build, so nothing was changed.
  final bool alreadySubmitted;
}

/// High-level App Store Connect release and TestFlight workflow client built on
/// top of [AscApiClient].
final class AppStoreConnectReleaseClient {
  /// Creates an [AppStoreConnectReleaseClient] wrapping [api].
  const AppStoreConnectReleaseClient(this.api);

  /// Underlying authenticated App Store Connect REST API v1 client.
  final AscApiClient api;

  /// Looks up the numeric App Store Connect app ID for [bundleId], or returns
  /// `null` if no app has exactly that bundle ID.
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
    // The filter also lets through longer ids (`com.x.app.dev` for
    // `com.x.app`), so only an exact match may receive the upload.
    final items = await api.getPaginated(
      context,
      '/apps',
      query: {'filter[bundleId]': trimmed, 'limit': '200'},
    );
    for (final item in items) {
      final attributes = _optionalMap(item['attributes']);
      if (_optionalString(attributes?['bundleId']) == trimmed) {
        return _optionalString(item['id']);
      }
    }
    return null;
  }

  /// Queries App Store Connect for a build matching [appId], marketing
  /// [version] (`CFBundleShortVersionString`), [buildNumber]
  /// (`CFBundleVersion`), and optional [platform].
  ///
  /// Returns `null` when the build has not yet appeared in App Store Connect.
  Future<AscBuild?> findBuild(
    VerbContext context, {
    required String appId,
    required String version,
    required String buildNumber,
    ApplePlatform? platform,
  }) async {
    final safeAppId = validateResourceId(appId, 'appId');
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
        if (platform != null)
          'filter[preReleaseVersion.platform]': platform.ascValue,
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
  ///
  /// With [untilValid] `false`, returns as soon as the build is listed, whether
  /// or not Apple has finished processing it.
  Future<AscBuild> waitForBuildProcessing(
    VerbContext context, {
    required String appId,
    required String version,
    required String buildNumber,
    ApplePlatform? platform,
    List<Duration> waits = defaultAppleBuildProcessingWaits,
    Future<void> Function(Duration delay)? sleep,
    bool untilValid = true,
  }) async {
    final awaited = untilValid ? 'processing' : 'to appear';
    final result = await pollUntil<AscBuild>(
      context,
      waits: waits,
      sleep: sleep,
      label: 'App Store Connect build $version ($buildNumber) $awaited',
      check: (_) async {
        final build = await findBuild(
          context,
          appId: appId,
          version: version,
          buildNumber: buildNumber,
          platform: platform,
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
          _ when !untilValid => PollResult<AscBuild>.succeeded(
            build,
            message: 'build ${build.id} is listed',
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
        '$awaited',
      );
    }
    if (result.timedOut) {
      throw ShipException(
        'timed out waiting for build $version ($buildNumber) $awaited'
        '${result.message == null ? '' : ' (${result.message})'}; the upload '
        'is done and cannot be repeated, so finish the TestFlight or release '
        'setup in App Store Connect once the build is there',
      );
    }
    throw ShipException(
      result.message ??
          'App Store Connect build $version ($buildNumber) processing failed',
    );
  }

  /// Configures TestFlight settings for [buildId]: validates release notes
  /// (`<= 4000` characters per locale), updates `betaBuildLocalizations`,
  /// attaches
  /// [TestFlightOptions.betaGroups], and optionally submits
  /// `betaAppReviewSubmissions` when [TestFlightOptions.distributeExternal] is
  /// `true`.
  ///
  /// When [appId] is supplied, entries in [TestFlightOptions.betaGroups] are
  /// matched by either beta group ID or group name via `GET /v1/betaGroups`.
  /// When [appId] is omitted, entries are used directly as beta group IDs.
  ///
  /// The export-compliance answer is not handled here; call
  /// [ensureExportCompliance] first.
  Future<void> configureTestFlight(
    VerbContext context, {
    required String buildId,
    required TestFlightOptions options,
    required String version,
    String? appId,
  }) async {
    final safeBuildId = validateResourceId(buildId, 'buildId');

    LocalizedNotes? notes;
    if (options.releaseNotes case final notesSource?) {
      notes = await loadReleaseNotes(context, notesSource, version: version);
      assertValidReleaseNotes(
        notes,
        maxChars: appStoreReleaseNotesMaxChars,
        storeName: 'TestFlight',
      );
    }

    if (notes != null && notes.isNotEmpty) {
      final existingItems = await api.getPaginated(
        context,
        '/builds/$safeBuildId/betaBuildLocalizations',
        query: const {'limit': '200'},
      );
      final existingByLocale = _mapLocalizationsByLocale(existingItems);
      final locales = notes.byLocale.keys.toList()..sort();

      for (final locale in locales) {
        final whatsNew = notes.byLocale[locale]!;
        final existingId = existingByLocale[locale];
        if (existingId != null) {
          final safeLocId = validateResourceId(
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
      var hasBetaSubmission = false;
      try {
        final existing = await api.getJson(
          context,
          '/builds/$safeBuildId/betaAppReviewSubmission',
        );
        hasBetaSubmission = _optionalMap(existing['data']) != null;
      } on ShipHttpException catch (error) {
        if (error.statusCode != 404) {
          rethrow;
        }
      }
      if (!hasBetaSubmission) {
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
  }

  /// Settles the export-compliance answer of the processed build [buildId].
  ///
  /// Reads the build's `usesNonExemptEncryption` and follows fastlane:
  /// - build already answered: left alone; when [answer] differs, the
  ///   difference is logged and the build's answer stands;
  /// - build unanswered and [answer] given: `PATCH /v1/builds/{id}`, then waits
  ///   (bounded by [waits]) until the build's beta detail no longer shows
  ///   `MISSING_EXPORT_COMPLIANCE`, as pilot does;
  /// - build unanswered, no [answer] and [required] (the run submits for review
  ///   or to external testers): throws, naming `ITSAppUsesNonExemptEncryption`,
  ///   unless the build is still `PROCESSING` (not waited for), when the
  ///   answer its `Info.plist` may give is not known yet and is only logged.
  ///
  /// Never answers "no encryption" on the user's behalf.
  Future<void> ensureExportCompliance(
    VerbContext context, {
    required String buildId,
    required bool? answer,
    required bool required,
    List<Duration> waits = defaultAppleBuildProcessingWaits,
    Future<void> Function(Duration delay)? sleep,
  }) async {
    final safeBuildId = validateResourceId(buildId, 'buildId');
    if (answer == null && !required) {
      return;
    }
    final response = await api.getJson(context, '/builds/$safeBuildId');
    final data = _optionalMap(response['data']);
    final build = data == null ? null : AscBuild.fromJson(data);
    final current = build?.usesNonExemptEncryption;
    if (current != null) {
      if (answer != null && answer != current) {
        context.log(
          'build $safeBuildId already declares usesNonExemptEncryption='
          '$current; keeping it instead of the configured $answer',
        );
      }
      return;
    }
    if (answer == null) {
      // A build still processing has not yet taken the answer its Info.plist
      // may give: missing here does not mean missing.
      if (build?.processingState == 'PROCESSING') {
        context.log(
          'build $safeBuildId is still PROCESSING, so its export-compliance '
          'answer cannot be checked yet; if App Store Connect asks for one, '
          'add `ITSAppUsesNonExemptEncryption` to Info.plist',
        );
        return;
      }
      throw ShipException(
        'build $safeBuildId has no export-compliance answer and the release '
        'needs one; add `ITSAppUsesNonExemptEncryption` to Info.plist, or set '
        '`usesNonExemptEncryption` in the TestFlight / App Store release '
        'options',
      );
    }
    await api.patchJson(context, '/builds/$safeBuildId', {
      'data': {
        'type': 'builds',
        'id': safeBuildId,
        'attributes': {'usesNonExemptEncryption': answer},
      },
    });
    context.log(
      'export compliance set to usesNonExemptEncryption=$answer on build '
      '$safeBuildId; add `ITSAppUsesNonExemptEncryption` to Info.plist to skip '
      'this step',
    );
    final result = await pollUntil<bool>(
      context,
      waits: waits,
      sleep: sleep,
      label: 'build $safeBuildId export compliance',
      check: (_) async {
        final Map<String, Object?> detail;
        try {
          detail = await api.getJson(
            context,
            '/builds/$safeBuildId/buildBetaDetail',
          );
        } on ShipHttpException catch (error) {
          if (error.statusCode == 404) {
            return const PollResult<bool>.succeeded(true);
          }
          rethrow;
        }
        final attrs = _optionalMap(_optionalMap(detail['data'])?['attributes']);
        final missing = [
          attrs?['internalBuildState'],
          attrs?['externalBuildState'],
        ].any((state) => state == 'MISSING_EXPORT_COMPLIANCE');
        return missing
            ? const PollResult<bool>.pending(
                message: 'build still reports MISSING_EXPORT_COMPLIANCE',
              )
            : const PollResult<bool>.succeeded(true);
      },
    );
    if (result.isSucceeded) {
      return;
    }
    throw ShipException(
      result.interrupted
          ? 'interrupted while waiting for build $safeBuildId export '
                'compliance'
          : 'timed out waiting for build $safeBuildId export compliance to '
                'clear (${result.message ?? 'still missing'})',
    );
  }

  /// Prepares an App Store release version for [appId]: validates release
  /// notes (`<= 4000` characters per locale), finds or updates an editable
  /// `appStoreVersions` resource for [platform] (or creates one for [version]),
  /// attaches [buildId], configures phased release (`INACTIVE`) if enabled and
  /// absent, updates localized `whatsNew`, and optionally submits a
  /// `reviewSubmissions` record idempotently when
  /// [AppStoreReleaseOptions.submitForReview] is `true` (`false` by default).
  Future<AppStoreReleaseResult> prepareAppStoreRelease(
    VerbContext context, {
    required String appId,
    required String buildId,
    required ApplePlatform platform,
    required String version,
    required AppStoreReleaseOptions options,
    String? releaseNotesVersion,
    Future<void> Function(Duration delay)? sleep,
  }) async {
    final safeAppId = validateResourceId(appId, 'appId');
    final safeBuildId = validateResourceId(buildId, 'buildId');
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
        maxChars: appStoreReleaseNotesMaxChars,
        storeName: 'App Store',
      );
    }

    final existingVersions = await api.getPaginated(
      context,
      '/apps/$safeAppId/appStoreVersions',
      query: {
        'filter[platform]': platform.ascValue,
        'filter[appVersionState]':
            '$_editableAppVersionStates,'
            '${_submittedAppVersionStates.join(',')}',
        'limit': '200',
      },
    );

    for (final item in existingVersions) {
      final attrs = _optionalMap(item['attributes']);
      final state = _optionalString(attrs?['appVersionState'])?.toUpperCase();
      if (_optionalString(attrs?['versionString']) != trimmedVersion ||
          !_submittedAppVersionStates.contains(state)) {
        continue;
      }
      final submittedId = validateResourceId(
        _requireStringField(item, 'id', 'appStoreVersions resource'),
        'appStoreVersionId',
      );
      final linked = await api.getJson(
        context,
        '/appStoreVersions/$submittedId/relationships/build',
      );
      final linkedBuildId = _optionalString(
        _optionalMap(linked['data'])?['id'],
      );
      if (linkedBuildId != safeBuildId) {
        throw ShipException(
          'App Store version `$trimmedVersion` is already $state with '
          '${linkedBuildId == null ? 'no build' : 'build `$linkedBuildId`'}, '
          'not the uploaded build `$safeBuildId`; withdraw the submission in '
          'App Store Connect or use a new version number',
        );
      }
      context.log(
        'App Store version $trimmedVersion is already $state with build '
        '$safeBuildId; nothing to submit',
      );
      return AppStoreReleaseResult(
        appStoreVersionId: submittedId,
        buildId: safeBuildId,
        version: trimmedVersion,
        platform: platform,
        createdVersion: false,
        alreadySubmitted: true,
      );
    }

    final String versionId;
    final bool createdVersion;
    if (existingVersions.isNotEmpty) {
      // A rejected version has a review history; renaming it would rewrite
      // someone else's release. Only an untouched draft may be repurposed.
      Map<String, Object?>? matched;
      for (final item in existingVersions) {
        final attrs = _optionalMap(item['attributes']);
        if (_optionalString(attrs?['versionString']) == trimmedVersion) {
          matched = item;
          break;
        }
      }
      if (matched == null) {
        for (final item in existingVersions) {
          final attrs = _optionalMap(item['attributes']);
          final state =
              _optionalString(attrs?['appVersionState']) ??
              _optionalString(attrs?['appStoreState']);
          if (state?.toUpperCase() == 'PREPARE_FOR_SUBMISSION') {
            matched = item;
            break;
          }
        }
      }
      if (matched == null) {
        versionId = await _createAppStoreVersion(
          context,
          appId: safeAppId,
          platform: platform,
          versionString: trimmedVersion,
        );
        createdVersion = true;
      } else {
        versionId = validateResourceId(
          _requireStringField(matched, 'id', 'appStoreVersions resource'),
          'appStoreVersionId',
        );
        final existingVersionString = _optionalString(
          _optionalMap(matched['attributes'])?['versionString'],
        );
        if (existingVersionString != null &&
            existingVersionString != trimmedVersion) {
          await api.patchJson(context, '/appStoreVersions/$versionId', {
            'data': {
              'type': 'appStoreVersions',
              'id': versionId,
              'attributes': {'versionString': trimmedVersion},
            },
          });
        }
        createdVersion = false;
      }
    } else {
      versionId = await _createAppStoreVersion(
        context,
        appId: safeAppId,
        platform: platform,
        versionString: trimmedVersion,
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
      var hasPhasedRelease = false;
      try {
        final existingPhased = await api.getJson(
          context,
          '/appStoreVersions/$versionId/appStoreVersionPhasedRelease',
        );
        hasPhasedRelease = _optionalMap(existingPhased['data']) != null;
      } on ShipHttpException catch (error) {
        if (error.statusCode != 404) {
          rethrow;
        }
      }
      if (!hasPhasedRelease) {
        await api.postJson(context, '/appStoreVersionPhasedReleases', {
          'data': {
            'type': 'appStoreVersionPhasedReleases',
            'attributes': {'phasedReleaseState': 'INACTIVE'},
            'relationships': {
              'appStoreVersion': {
                'data': {'type': 'appStoreVersions', 'id': versionId},
              },
            },
          },
        });
      }
    }

    // Apple rejects "What's New" on the very first version of an app. Like
    // Codemagic, the first version is the only one the app has for the
    // platform.
    var skipNotes = false;
    if (notes != null && notes.isNotEmpty) {
      final knownVersions = await api.getJson(
        context,
        '/apps/$safeAppId/appStoreVersions',
        query: {'filter[platform]': platform.ascValue, 'limit': '2'},
      );
      if (_dataList(knownVersions).length < 2) {
        skipNotes = true;
        context.log(
          'skipping App Store "What\'s New": $trimmedVersion is the first '
          'version of this app on ${platform.ascValue}, and Apple rejects '
          'release notes for a first version',
        );
      }
    }

    if (notes != null && notes.isNotEmpty && !skipNotes) {
      final existingItems = await api.getPaginated(
        context,
        '/appStoreVersions/$versionId/appStoreVersionLocalizations',
        query: const {'limit': '200'},
      );
      final existingByLocale = _mapLocalizationsByLocale(existingItems);
      final locales = notes.byLocale.keys.toList()..sort();

      for (final locale in locales) {
        final whatsNew = notes.byLocale[locale]!;
        final existingId = existingByLocale[locale];
        if (existingId != null) {
          final safeLocId = validateResourceId(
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
      reviewSubmissionId = await _submitForReviewIdempotent(
        context,
        appId: safeAppId,
        versionId: versionId,
        platform: platform,
        readyForReviewWaits: options.readyForReviewWaits,
        sleep: sleep,
      );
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

  Future<String> _createAppStoreVersion(
    VerbContext context, {
    required String appId,
    required ApplePlatform platform,
    required String versionString,
  }) async {
    final created = await api.postJson(context, '/appStoreVersions', {
      'data': {
        'type': 'appStoreVersions',
        'attributes': {
          'platform': platform.ascValue,
          'versionString': versionString,
        },
        'relationships': {
          'app': {
            'data': {'type': 'apps', 'id': appId},
          },
        },
      },
    });
    final createdData = _optionalMap(created['data']);
    return validateResourceId(
      _requireStringField(
        createdData ?? const <String, Object?>{},
        'id',
        'created appStoreVersions resource',
      ),
      'appStoreVersionId',
    );
  }

  Future<String> _submitForReviewIdempotent(
    VerbContext context, {
    required String appId,
    required String versionId,
    required ApplePlatform platform,
    required List<Duration> readyForReviewWaits,
    Future<void> Function(Duration delay)? sleep,
  }) async {
    final openSubmissions = await api.getPaginated(
      context,
      '/apps/$appId/reviewSubmissions',
      query: {
        'filter[platform]': platform.ascValue,
        'filter[state]': _openReviewSubmissionStates,
        'limit': '200',
      },
    );

    final String safeSubId;
    var needsItemAttachment = true;

    Map<String, Object?>? chosen;
    if (openSubmissions.isNotEmpty) {
      String? foreignInFlight;
      for (final candidate in openSubmissions) {
        final candidateId = validateResourceId(
          _requireStringField(candidate, 'id', 'reviewSubmissions resource'),
          'reviewSubmissionId',
        );
        // `include` makes the API fill relationships.appStoreVersion.data.
        final items = await api.getPaginated(
          context,
          '/reviewSubmissions/$candidateId/items',
          query: const {'limit': '200', 'include': 'appStoreVersion'},
        );
        var hasOurs = false;
        var hasOtherVersion = false;
        for (final item in items) {
          // Apple keeps the version linkage of an item taken out of the
          // submission (`ReviewSubmissionItem.state` is `REMOVED`).
          final itemState = _optionalString(
            _optionalMap(item['attributes'])?['state'],
          );
          if (itemState?.toUpperCase() == 'REMOVED') {
            continue;
          }
          final relationships = _optionalMap(item['relationships']);
          final versionRel = _optionalMap(relationships?['appStoreVersion']);
          final versionData = _optionalMap(versionRel?['data']);
          final itemVersionId = _optionalString(versionData?['id']);
          if (itemVersionId == versionId) {
            hasOurs = true;
          } else if (itemVersionId != null) {
            hasOtherVersion = true;
          }
        }
        final state = _optionalString(
          _optionalMap(candidate['attributes'])?['state'],
        )?.toUpperCase();
        final inFlight = state == 'WAITING_FOR_REVIEW' || state == 'IN_REVIEW';
        if (hasOurs) {
          if (inFlight) {
            return candidateId;
          }
          chosen = candidate;
          needsItemAttachment = false;
          break;
        }
        if (inFlight) {
          foreignInFlight ??= candidateId;
        } else if (!hasOtherVersion) {
          chosen ??= candidate;
        }
      }
      if (needsItemAttachment && foreignInFlight != null) {
        throw ShipException(
          'review submission `$foreignInFlight` is already in flight for a '
          'different App Store version; refusing to submit version '
          '`$versionId` until it is resolved',
        );
      }
    }
    if (chosen != null) {
      safeSubId = validateResourceId(
        _requireStringField(chosen, 'id', 'reviewSubmissions resource'),
        'reviewSubmissionId',
      );
    } else {
      final submissionResponse = await api.postJson(
        context,
        '/reviewSubmissions',
        {
          'data': {
            'type': 'reviewSubmissions',
            'attributes': {'platform': platform.ascValue},
            'relationships': {
              'app': {
                'data': {'type': 'apps', 'id': appId},
              },
            },
          },
        },
      );
      final submissionData = _optionalMap(submissionResponse['data']);
      safeSubId = validateResourceId(
        _requireStringField(
          submissionData ?? const <String, Object?>{},
          'id',
          'reviewSubmissions resource',
        ),
        'reviewSubmissionId',
      );
    }

    if (needsItemAttachment) {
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
    }

    await _waitForReadyForReview(
      context,
      versionId: versionId,
      waits: readyForReviewWaits,
      sleep: sleep,
    );

    // The submission cannot be taken back, so a 2xx is enough whatever its body
    // says, and a lost answer is not a failure that is safe to repeat.
    try {
      await api.patch(context, '/reviewSubmissions/$safeSubId', {
        'data': {
          'type': 'reviewSubmissions',
          'id': safeSubId,
          'attributes': {'submitted': true},
        },
      });
    } on ShipHttpException catch (error) {
      final status = error.statusCode;
      if (status != null && status < 500) {
        rethrow;
      }
      throw ShipException(
        'submitting review submission `$safeSubId` got no answer '
        '(${error.message}); it may or may not have been submitted, check its '
        'state in App Store Connect before re-running',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    return safeSubId;
  }

  /// Polls the version until `appVersionState` is `READY_FOR_REVIEW`, which
  /// App Store Connect reaches a moment after an item is added to the review
  /// submission. Apple documents no such wait; fastlane `deliver` polls for it
  /// before submitting (`submit_for_review.rb`), and so does this. On timeout
  /// the caller submits anyway, as fastlane does, and the timeout is logged.
  Future<void> _waitForReadyForReview(
    VerbContext context, {
    required String versionId,
    required List<Duration> waits,
    Future<void> Function(Duration delay)? sleep,
  }) async {
    final result = await pollUntil<bool>(
      context,
      waits: waits,
      sleep: sleep,
      label: 'App Store version $versionId to be READY_FOR_REVIEW',
      check: (_) async {
        final response = await api.getJson(
          context,
          '/appStoreVersions/$versionId',
        );
        final state = _optionalString(
          _optionalMap(
            _optionalMap(response['data'])?['attributes'],
          )?['appVersionState'],
        );
        return state?.toUpperCase() == 'READY_FOR_REVIEW'
            ? const PollResult<bool>.succeeded(true)
            : PollResult<bool>.pending(
                message: 'App Store version state: ${state ?? 'unknown'}',
              );
      },
    );
    if (result.isSucceeded) {
      return;
    }
    if (result.interrupted) {
      throw const ShipException(
        'interrupted while waiting for the App Store version to be '
        'READY_FOR_REVIEW',
      );
    }
    context.log(
      'App Store version $versionId did not report READY_FOR_REVIEW in time '
      '(${result.message ?? 'no state'}); submitting anyway',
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
        for (final id in cleaned) validateResourceId(id, 'betaGroupId'),
      ];
    }

    final safeAppId = validateResourceId(appId, 'appId');
    final groups = await api.getPaginated(
      context,
      '/betaGroups',
      query: {'filter[app]': safeAppId, 'limit': '200'},
    );
    final byId = <String, String>{};
    final byName = <String, String>{};
    for (final group in groups) {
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
/// - refuses off macOS (`ExitCode.invalidFile`);
/// - verifies the artifact matches [AppleApp.platform] (`.ipa` for iOS,
///   `.pkg` for macOS) and passes [verifyAppleArtifact];
/// - loads and validates any configured TestFlight or App Store release notes
///   (`<= 4000` characters per locale);
/// - when the run submits for App Store review or to external testers, refuses
///   (`ExitCode.invalidFile`) an `.ipa` whose `Info.plist` lacks
///   `ITSAppUsesNonExemptEncryption` while no `usesNonExemptEncryption` option
///   is set. For a `.pkg` the `Info.plist` is not read before the upload; the
///   missing answer is found after processing and ends with exit 4.
///
/// If the `xcrun altool` upload succeeds and ANY subsequent post-upload step
/// fails (or is interrupted), returns [ExitCode.continuationFailed] (`4`) so
/// pipelines know the binary is already uploaded to App Store Connect. An
/// interrupted upload answers `4` as well, since the binary may have arrived.
/// With [validateOnly], nothing is uploaded and `4` is never returned.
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
        exitCode: ExitCode.invalidFile,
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

    // Export compliance: a run that submits for App Store review or to
    // external testers needs an answer. Find out before the upload when the
    // `.ipa`'s Info.plist can tell; a `.pkg` is checked after processing.
    final complianceAnswer = _exportComplianceAnswer(
      testFlight,
      appStoreRelease,
    );
    final complianceRequired =
        needsPostUpload &&
        ((appStoreRelease?.submitForReview ?? false) ||
            (testFlight?.distributeExternal ?? false));
    if (complianceRequired &&
        complianceAnswer == null &&
        verification.appBundleName != null &&
        verification.usesNonExemptEncryption == null) {
      throw const ShipException(
        'export compliance is unanswered: the `.ipa` Info.plist has no '
        '`ITSAppUsesNonExemptEncryption` and neither '
        '`TestFlightOptions.usesNonExemptEncryption` nor '
        '`AppStoreReleaseOptions.usesNonExemptEncryption` is set; add the key '
        'to Info.plist once (recommended) or set the option. Nothing was '
        'uploaded.',
        exitCode: ExitCode.invalidFile,
      );
    }

    // Pre-flight release notes validation BEFORE uploading binary (skipped
    // when validateOnly is true / no post-upload steps will run).
    if (needsPostUpload) {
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
          maxChars: appStoreReleaseNotesMaxChars,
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
          maxChars: appStoreReleaseNotesMaxChars,
          storeName: 'App Store',
        );
      }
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
    if (resolvedAppleId != null) {
      resolvedAppleId = validateResourceId(resolvedAppleId, 'appleId');
    }
    if (resolvedAppleId == null && needsPostUpload) {
      final lookedUp = await ensureReleaseClient().findAppIdByBundleId(
        context,
        app.bundleId,
      );
      if (lookedUp == null) {
        throw ShipException(
          'no App Store Connect app has the bundle id `${app.bundleId}`; '
          'register the app, or set AppleApp.appleId to the Apple ID of the '
          'one to upload to. Nothing was uploaded.',
          exitCode: ExitCode.invalidFile,
        );
      }
      resolvedAppleId = validateResourceId(lookedUp, 'appleId');
    }

    ensureToolAvailable(
      context,
      'xcrun',
      installHint: 'requires Xcode Command Line Tools',
    );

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
      if (code == ExitCode.success) {
        if (context.isInterrupted) {
          if (validateOnly) {
            context.log(
              'interrupted right after `xcrun altool` validated the '
              'artifact; nothing was uploaded',
            );
            return ExitCode.taskFailed;
          }
          context.log(
            'interrupted right after `xcrun altool` upload succeeded; '
            'post-upload steps did not run. Do not upload this build again: '
            'check App Store Connect and finish the setup there',
          );
          return ExitCode.continuationFailed;
        }
        return ExitCode.success;
      }
      if (code == ExitCode.missingTool) {
        context.log('macOS `xcrun` CLI not found on PATH');
        return ExitCode.missingTool;
      }
      if (context.isInterrupted) {
        if (validateOnly) {
          context.log(
            'interrupted during `xcrun altool` validation; nothing was '
            'uploaded',
          );
          return ExitCode.taskFailed;
        }
        context.log(
          'interrupted during `xcrun altool` upload; the build may or may not '
          'have reached App Store Connect, check App Store Connect for it '
          'before re-running',
        );
        return ExitCode.continuationFailed;
      }
      context.log('`xcrun altool` failed (exit $code)');
      return ExitCode.taskFailed;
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

      final untilValid =
          (testFlight?.waitForProcessing ?? false) ||
          (appStoreRelease?.waitForProcessing ?? false);
      // The schedule of whoever asked to wait; with neither, TestFlight's.
      final waits = (testFlight?.waitForProcessing ?? false)
          ? testFlight!.waits
          : (appStoreRelease?.waitForProcessing ?? false)
          ? appStoreRelease!.waits
          : testFlight?.waits ?? appStoreRelease!.waits;

      // A build just uploaded is not listed yet, so it is always waited for;
      // `waitForProcessing` only says whether it also has to be `VALID`.
      final build = await client.waitForBuildProcessing(
        context,
        appId: appId,
        version: shortVersion,
        buildNumber: bundleVersion,
        platform: app.platform,
        waits: waits,
        sleep: sleep,
        untilValid: untilValid,
      );

      await client.ensureExportCompliance(
        context,
        buildId: build.id,
        answer: complianceAnswer,
        // An answer in the `.ipa`'s Info.plist is App Store Connect's to read.
        required:
            complianceRequired && verification.usesNonExemptEncryption == null,
        waits: waits,
        sleep: sleep,
      );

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
          sleep: sleep,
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
      final sanitized = redactSecrets('$error', [resolvedKey.privateKeyPem]);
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

/// The export-compliance answer configured on either option set, refusing
/// two different answers for the one build.
bool? _exportComplianceAnswer(
  TestFlightOptions? testFlight,
  AppStoreReleaseOptions? appStoreRelease,
) {
  final fromTestFlight = testFlight?.usesNonExemptEncryption;
  final fromRelease = appStoreRelease?.usesNonExemptEncryption;
  if (fromTestFlight != null &&
      fromRelease != null &&
      fromTestFlight != fromRelease) {
    throw const ShipException(
      '`TestFlightOptions.usesNonExemptEncryption` and '
      '`AppStoreReleaseOptions.usesNonExemptEncryption` disagree; the build '
      'has one answer',
      exitCode: ExitCode.invalidFile,
    );
  }
  return fromTestFlight ?? fromRelease;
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
  if (!validateOnly && !useUploadApp && appleId != null && version != null) {
    final trimmedBundleId = app.bundleId.trim();
    if (trimmedBundleId.isEmpty || trimmedBundleId.startsWith('-')) {
      throw ShipException(
        'invalid Apple bundleId `${app.bundleId}`',
        exitCode: ExitCode.invalidFile,
      );
    }
    return <String>[
      'xcrun',
      'altool',
      '--upload-package',
      artifactPath,
      // altool(1) documents `-t, --platform`; the long spelling used to be
      // `--type`. `-t` is the one both share, and what --upload-app below and
      // fastlane use.
      '-t',
      app.platform.altoolType,
      '--apple-id',
      appleId,
      '--bundle-id',
      trimmedBundleId,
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

Map<String, String> _mapLocalizationsByLocale(
  List<Map<String, Object?>> items,
) {
  final result = <String, String>{};
  for (final item in items) {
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
