/// The one client over the App Store Connect operations of each subject.
library;

import 'package:xtask/xtask.dart';

import '../apple/asc_auth.dart';
import '../common/errors.dart';
import 'builds.dart';
import 'json.dart';
import 'release.dart';
import 'testflight.dart';

/// High-level App Store Connect release and TestFlight workflow client built on
/// top of [AscApiClient].
final class AppStoreConnectReleaseClient
    with AscBuilds, AscTestFlight, AscVersions {
  /// Creates an [AppStoreConnectReleaseClient] wrapping [api].
  const AppStoreConnectReleaseClient(this.api);

  @override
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
      final attributes = optionalMap(item['attributes']);
      if (optionalString(attributes?['bundleId']) == trimmed) {
        return optionalString(item['id']);
      }
    }
    return null;
  }
}
