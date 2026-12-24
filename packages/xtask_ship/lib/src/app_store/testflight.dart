/// TestFlight: test notes, beta groups and the external beta review.
library;

import 'package:xtask/xtask.dart';

import '../apple/asc_auth.dart';
import '../apple/config.dart';
import '../common/errors.dart';
import '../common/paths.dart';
import '../common/release_notes.dart';
import 'json.dart';
import 'localizations.dart';

/// The TestFlight operations of `AppStoreConnectReleaseClient`.
mixin AscTestFlight {
  /// Underlying authenticated App Store Connect REST API v1 client.
  AscApiClient get api;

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
  /// [notes] are release notes the caller has read already; they are published
  /// in place of [TestFlightOptions.releaseNotes], which is not read.
  ///
  /// The export-compliance answer is not handled here; call
  /// `ensureExportCompliance` first.
  Future<void> configureTestFlight(
    VerbContext context, {
    required String buildId,
    required TestFlightOptions options,
    required String version,
    String? appId,
    LocalizedNotes? notes,
  }) async {
    final safeBuildId = validateResourceId(buildId, 'buildId');

    final whatsNew = await storeNotes(
      context,
      options.releaseNotes,
      version: version,
      storeName: 'TestFlight',
      loaded: notes,
    );

    if (whatsNew != null && whatsNew.isNotEmpty) {
      await upsertLocalizations(
        context,
        api,
        type: 'betaBuildLocalizations',
        parentType: 'builds',
        parentId: safeBuildId,
        relationship: 'build',
        idLabel: 'betaBuildLocalizationId',
        notes: whatsNew,
      );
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
      final existing = await api.getOptional(
        context,
        '/builds/$safeBuildId/betaAppReviewSubmission',
      );
      if (optionalMap(existing?['data']) == null) {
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
      final id = optionalString(group['id']);
      if (id == null) {
        continue;
      }
      byId[id] = id;
      final attrs = optionalMap(group['attributes']);
      final name = optionalString(attrs?['name']);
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
