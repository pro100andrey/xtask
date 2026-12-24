/// The App Store version of a release and its submission for review.
library;

import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../apple_config.dart';
import '../asc_auth.dart';
import '../http_transport.dart';
import '../polling.dart';
import '../release_notes.dart';
import '../secret.dart';
import 'json.dart';
import 'localizations.dart';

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

/// Result of [AscVersions.prepareAppStoreRelease].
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

/// The version and review operations of `AppStoreConnectReleaseClient`.
mixin AscVersions {
  /// Underlying authenticated App Store Connect REST API v1 client.
  AscApiClient get api;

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
      final attrs = optionalMap(item['attributes']);
      final state = optionalString(attrs?['appVersionState'])?.toUpperCase();
      if (optionalString(attrs?['versionString']) != trimmedVersion ||
          !_submittedAppVersionStates.contains(state)) {
        continue;
      }
      final submittedId = validateResourceId(
        requireStringField(item, 'id', 'appStoreVersions resource'),
        'appStoreVersionId',
      );
      final linked = await api.getJson(
        context,
        '/appStoreVersions/$submittedId/relationships/build',
      );
      final linkedBuildId = optionalString(
        optionalMap(linked['data'])?['id'],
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
        final attrs = optionalMap(item['attributes']);
        if (optionalString(attrs?['versionString']) == trimmedVersion) {
          matched = item;
          break;
        }
      }
      if (matched == null) {
        for (final item in existingVersions) {
          final attrs = optionalMap(item['attributes']);
          final state =
              optionalString(attrs?['appVersionState']) ??
              optionalString(attrs?['appStoreState']);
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
          requireStringField(matched, 'id', 'appStoreVersions resource'),
          'appStoreVersionId',
        );
        final existingVersionString = optionalString(
          optionalMap(matched['attributes'])?['versionString'],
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
        hasPhasedRelease = optionalMap(existingPhased['data']) != null;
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
      if (dataList(knownVersions).length < 2) {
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
      final existingByLocale = mapLocalizationsByLocale(existingItems);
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
    final createdData = optionalMap(created['data']);
    return validateResourceId(
      requireStringField(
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
          requireStringField(candidate, 'id', 'reviewSubmissions resource'),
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
          final itemState = optionalString(
            optionalMap(item['attributes'])?['state'],
          );
          if (itemState?.toUpperCase() == 'REMOVED') {
            continue;
          }
          final relationships = optionalMap(item['relationships']);
          final versionRel = optionalMap(relationships?['appStoreVersion']);
          final versionData = optionalMap(versionRel?['data']);
          final itemVersionId = optionalString(versionData?['id']);
          if (itemVersionId == versionId) {
            hasOurs = true;
          } else if (itemVersionId != null) {
            hasOtherVersion = true;
          }
        }
        final state = optionalString(
          optionalMap(candidate['attributes'])?['state'],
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
        requireStringField(chosen, 'id', 'reviewSubmissions resource'),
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
      final submissionData = optionalMap(submissionResponse['data']);
      safeSubId = validateResourceId(
        requireStringField(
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
        final state = optionalString(
          optionalMap(
            optionalMap(response['data'])?['attributes'],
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
}
