/// Uploaded builds: lookup, processing and export compliance.
library;

import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../apple_config.dart';
import '../asc_auth.dart';
import '../http_transport.dart';
import '../polling.dart';
import '../secret.dart';
import 'json.dart';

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
    final id = requireStringField(resource, 'id', 'build resource');
    final attributes = optionalMap(resource['attributes']);
    final version = optionalString(attributes?['version']) ?? '';
    final processingState =
        optionalString(attributes?['processingState']) ?? 'PROCESSING';
    final usesEncryption = attributes?['usesNonExemptEncryption'];
    final expired = attributes?['expired'];
    final rawUploaded = optionalString(attributes?['uploadedDate']);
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

/// The `builds` operations of `AppStoreConnectReleaseClient`.
mixin AscBuilds {
  /// Underlying authenticated App Store Connect REST API v1 client.
  AscApiClient get api;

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
    final items = dataList(response);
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
    final data = optionalMap(response['data']);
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
        final attrs = optionalMap(optionalMap(detail['data'])?['attributes']);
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
}
