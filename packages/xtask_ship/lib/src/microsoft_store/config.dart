/// Configuration of a Microsoft Store submission: the Azure AD credentials,
/// the application and how it is published.
library;

import '../common/release_notes.dart';
import '../common/secret.dart';

/// Default bounded wait schedule when polling Microsoft Store certification
/// status.
const defaultMicrosoftStoreWaits = <Duration>[
  Duration.zero,
  Duration(seconds: 15),
  Duration(seconds: 30),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
];

/// Azure AD (Microsoft Entra ID) service-principal credentials for the
/// Microsoft Store Submission API.
final class MicrosoftStoreAuth {
  /// Creates a [MicrosoftStoreAuth] from explicit [SecretSource]s.
  const MicrosoftStoreAuth({
    required SecretSource tenantId,
    required SecretSource clientId,
    required SecretSource clientSecret,
  }) : _sources = (
         tenantId: tenantId,
         clientId: clientId,
         clientSecret: clientSecret,
       ),
       _envSpec = null;

  /// Reads Microsoft Store credentials from environment variables.
  ///
  /// Defaults to `MS_STORE_TENANT_ID`, `MS_STORE_CLIENT_ID`, and
  /// `MS_STORE_CLIENT_SECRET`.
  const MicrosoftStoreAuth.env({
    String tenantId = 'MS_STORE_TENANT_ID',
    String clientId = 'MS_STORE_CLIENT_ID',
    String clientSecret = 'MS_STORE_CLIENT_SECRET',
  }) : _sources = null,
       _envSpec = (
         tenantId: tenantId,
         clientId: clientId,
         clientSecret: clientSecret,
       );

  final ({
    SecretSource tenantId,
    SecretSource clientId,
    SecretSource clientSecret,
  })?
  _sources;

  final ({String tenantId, String clientId, String clientSecret})? _envSpec;

  /// Source of the Azure AD tenant ID.
  SecretSource get tenantId =>
      _sources?.tenantId ?? EnvSecret(_envSpec!.tenantId);

  /// Source of the Azure AD application (client) ID.
  SecretSource get clientId =>
      _sources?.clientId ?? EnvSecret(_envSpec!.clientId);

  /// Source of the Azure AD client secret.
  SecretSource get clientSecret =>
      _sources?.clientSecret ?? EnvSecret(_envSpec!.clientSecret);

  @override
  String toString() =>
      'MicrosoftStoreAuth(tenantId: $tenantId, clientId: $clientId, '
      'clientSecret: <redacted>)';
}

/// Target publish timing for a Microsoft Store submission.
enum MicrosoftStorePublishMode {
  /// Publish automatically as soon as certification passes.
  immediate('Immediate'),

  /// Hold after certification until manually published in Partner Center.
  manual('Manual'),

  /// Publish automatically at `MicrosoftStoreTarget.targetPublishDate`.
  specificDate('SpecificDate');

  const MicrosoftStorePublishMode(this.apiValue);

  /// Exact enum string expected by the Partner Center Submission API.
  final String apiValue;
}

/// Target configuration for uploading a package to Microsoft Store Partner
/// Center.
final class MicrosoftStoreTarget {
  /// Creates a [MicrosoftStoreTarget].
  const MicrosoftStoreTarget({
    required this.applicationId,
    this.auth = const MicrosoftStoreAuth.env(),
    this.publishMode = MicrosoftStorePublishMode.immediate,
    this.targetPublishDate,
    this.gradualRolloutPercentage,
    this.deletePendingSubmission = false,
    this.deleteOldPackages = true,
    this.releaseNotes,
    this.waitForCertification = false,
    this.waits = defaultMicrosoftStoreWaits,
  });

  /// Partner Center Store ID (for example `9NBLGGH4R315`).
  final String applicationId;

  /// Azure AD OAuth2 client-credentials configuration.
  final MicrosoftStoreAuth auth;

  /// When the certified submission should be published.
  final MicrosoftStorePublishMode publishMode;

  /// Scheduled UTC publish timestamp required when [publishMode] is
  /// [MicrosoftStorePublishMode.specificDate].
  final DateTime? targetPublishDate;

  /// Optional initial gradual package rollout percentage (`0 < p <= 100`).
  final double? gradualRolloutPercentage;

  /// Whether to delete an existing pending submission before creating a new
  /// one. Defaults to `false` so concurrent work is not silently discarded.
  final bool deletePendingSubmission;

  /// Whether to mark previously uploaded packages as `PendingDelete` when
  /// attaching the new package.
  final bool deleteOldPackages;

  /// Optional localized release notes applied to existing `listings.<locale>`
  /// entries.
  final ReleaseNotesSource? releaseNotes;

  /// Whether to poll `/submissions/{id}/status` after committing until
  /// `Published` (or `PendingPublication` when [publishMode] is not
  /// [MicrosoftStorePublishMode.immediate]) or terminal failure.
  final bool waitForCertification;

  /// Bounded polling wait schedule used when [waitForCertification] is `true`.
  final List<Duration> waits;
}
