/// What the certificate verbs are configured with.
library;

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../apple/asc_auth.dart';
import '../apple/provisioning.dart';
import '../common/secret.dart';
import '../crypto/password.dart';
import '../crypto/vault_cipher.dart';
import '../vault/audit.dart';
import '../vault/backend.dart';
import '../vault/git_backend.dart';
import '../vault/metadata.dart';
import 'check.dart';
import 'entries.dart';
import 'sync.dart';

/// Vault storage source for [CertSyncConfig] and [CertCheckConfig].
sealed class CertVaultSource {
  const CertVaultSource();
}

/// Opens a git-backed certificate vault via [withGitVault].
final class GitCertVaultSource extends CertVaultSource {
  /// Wraps a [GitVaultConfig].
  const GitCertVaultSource(this.config);

  /// Git repository configuration for the certificate vault.
  final GitVaultConfig config;
}

/// Uses a pre-constructed [VaultBackend] directly (such as
/// [MemoryVaultBackend] in tests or custom backends).
final class BackendCertVaultSource extends CertVaultSource {
  /// Wraps an existing [VaultBackend].
  const BackendCertVaultSource(this.backend);

  /// Backing encrypted storage implementation.
  final VaultBackend backend;
}

/// A certificate managed by [syncCertificates] / [certsSync]: one with a
/// provisioning profile ([AppleCertSyncTarget]) or one that has none
/// ([AppleCertOnlySyncTarget]).
///
/// Targets that share [certificateType] and [teamId] share one certificate,
/// whichever kind each is.
sealed class AppleSyncTarget {
  const AppleSyncTarget({
    required this.bundleId,
    required this.certificateType,
    this.commonName,
    this.email,
    this.teamId,
  });

  /// Reverse-DNS Apple Bundle ID (for example `com.example.app`) of the app
  /// this target signs.
  final String bundleId;

  /// Signing certificate type required for this target.
  final AppleCertificateType certificateType;

  /// Optional OpenSSL CSR Common Name when creating a new certificate.
  final String? commonName;

  /// Optional OpenSSL CSR email address when creating a new certificate.
  final String? email;

  /// Apple Developer Team ID of this target.
  ///
  /// [syncCertificates] neither reuses, replaces nor deletes a vault entry of
  /// another team. Where the certificate itself names its team, that is what
  /// is recorded in [CertMetadata.teamId], and a sync with `readonly: false`
  /// is refused when this differs from it.
  final String? teamId;

  /// The files [syncCertificates] writes for this target into
  /// `exportDirectory`, known before anything was synced, so that an
  /// `AppleSigningConfig` can name them.
  ///
  /// The certificate files are named by [certificateType] and [teamId],
  /// `distribution-ABCDE12345.p12`, so targets that share both share them.
  AppleCertificateFiles exportedFiles(String exportDirectory) {
    final certificate = _certificateFileStem(exportDirectory);
    return AppleCertificateFiles._(
      certificate: '$certificate.cer',
      certificateP12: '$certificate.p12',
      certificateP12Password: '$certificate.p12.pass',
    );
  }

  String _certificateFileStem(String exportDirectory) {
    final team = trimmedTeamId(teamId);
    return p.join(
      exportDirectory.trim(),
      '${certificateType.apiValue.toLowerCase()}'
      '${team == null ? '' : '-$team'}',
    );
  }
}

/// Declares an Apple signing certificate + provisioning profile pair.
final class AppleCertSyncTarget extends AppleSyncTarget {
  /// Creates an [AppleCertSyncTarget].
  const AppleCertSyncTarget({
    required super.bundleId,
    required super.certificateType,
    required this.profileType,
    required this.profileName,
    super.commonName,
    super.email,
    super.teamId,
  });

  /// Provisioning profile type required for this target.
  final AppleProfileType profileType;

  /// Display name of the provisioning profile in App Store Connect.
  final String profileName;

  /// As [AppleSyncTarget.exportedFiles], with the profile, which is named by
  /// [profileType] and [bundleId].
  @override
  AppleExportedFiles exportedFiles(String exportDirectory) {
    final certificate = _certificateFileStem(exportDirectory);
    return AppleExportedFiles._(
      certificate: '$certificate.cer',
      certificateP12: '$certificate.p12',
      certificateP12Password: '$certificate.p12.pass',
      provisioningProfile: p.join(
        exportDirectory.trim(),
        '${profileType.apiValue.toLowerCase()}_$bundleId.'
        '${profileType.fileExtension}',
      ),
    );
  }
}

/// Declares a signing certificate that has no provisioning profile: the Mac
/// Installer Distribution certificate, which signs the `.pkg` of a Mac App
/// Store app.
///
/// [certificateType] must be
/// [AppleCertificateType.macInstallerDistribution]; any other is refused with
/// [ExitCode.invalidFile].
final class AppleCertOnlySyncTarget extends AppleSyncTarget {
  /// Creates an [AppleCertOnlySyncTarget].
  const AppleCertOnlySyncTarget({
    required super.bundleId,
    required super.certificateType,
    super.commonName,
    super.email,
    super.teamId,
  });
}

/// The paths of a certificate's files in an export directory, relative where
/// the directory is. See [AppleSyncTarget.exportedFiles].
final class AppleCertificateFiles {
  const AppleCertificateFiles._({
    required this.certificate,
    required this.certificateP12,
    required this.certificateP12Password,
  });

  /// The DER certificate (`.cer`).
  final String certificate;

  /// The certificate with its private key (`.p12`).
  final String certificateP12;

  /// The password of [certificateP12] (`.p12.pass`).
  ///
  /// Written only for a generated password: with
  /// [CertSyncConfig.p12ExportPassword] the password stays where that reads it.
  final String certificateP12Password;
}

/// The paths of one [AppleCertSyncTarget]'s files.
final class AppleExportedFiles extends AppleCertificateFiles {
  const AppleExportedFiles._({
    required super.certificate,
    required super.certificateP12,
    required super.certificateP12Password,
    required this.provisioningProfile,
  }) : super._();

  /// The provisioning profile (`.mobileprovision` or `.provisionprofile`).
  final String provisioningProfile;
}

/// Configuration for [syncCertificates] and the [certsSync] verb.
final class CertSyncConfig {
  /// Creates a [CertSyncConfig].
  ///
  /// [readonly] defaults to `true` (safe CI default): it pulls the vault,
  /// verifies required entries exist and are not expired, and never mutates
  /// App Store Connect or pushes to git.
  const CertSyncConfig({
    required this.vault,
    required this.passphrase,
    this.readonly = true,
    this.ascApiKey,
    this.appleTargets = const [],
    this.warnBeforeExpiry = const Duration(days: 30),
    this.exportDirectory,
    this.p12ExportPassword,
    this.format,
    this.commitMessage =
        'chore(certs): sync Apple certificates and provisioning profiles',
  });

  /// Convenience constructor backed by a [GitVaultConfig].
  CertSyncConfig.git({
    required GitVaultConfig gitVault,
    required this.passphrase,
    this.readonly = true,
    this.ascApiKey,
    this.appleTargets = const [],
    this.warnBeforeExpiry = const Duration(days: 30),
    this.exportDirectory,
    this.p12ExportPassword,
    this.format,
    this.commitMessage =
        'chore(certs): sync Apple certificates and provisioning profiles',
  }) : vault = GitCertVaultSource(gitVault);

  /// Convenience constructor backed by an explicit [VaultBackend].
  CertSyncConfig.backend({
    required VaultBackend backend,
    required this.passphrase,
    this.readonly = true,
    this.ascApiKey,
    this.appleTargets = const [],
    this.warnBeforeExpiry = const Duration(days: 30),
    this.exportDirectory,
    this.p12ExportPassword,
    this.format,
    this.commitMessage =
        'chore(certs): sync Apple certificates and provisioning profiles',
  }) : vault = BackendCertVaultSource(backend);

  /// Where encrypted vault blobs are stored.
  final CertVaultSource vault;

  /// Secret source resolving the symmetric vault passphrase.
  final SecretSource passphrase;

  /// Whether vault and App Store Connect mutations are forbidden (`true` by
  /// default for safe CI runs).
  ///
  /// For a git vault (`CertSyncConfig.git`), this value governs whether it is
  /// opened read-only or writable.
  final bool readonly;

  /// App Store Connect API key required when [readonly] is `false` and
  /// [appleTargets] is non-empty.
  final AscApiKey? ascApiKey;

  /// Apple signing targets to verify (when [readonly] is `true`) or
  /// create/repair (when [readonly] is `false`).
  final List<AppleSyncTarget> appleTargets;

  /// Warning window used to log upcoming certificate or profile expirations.
  final Duration warnBeforeExpiry;

  /// Optional directory (inside [VerbContext.root] or system temp scratch)
  /// into which decrypted certificates, `.p12` bundles, and profiles are
  /// exported, under the names [AppleSyncTarget.exportedFiles] gives.
  final String? exportDirectory;

  /// Optional explicit password used when exporting newly created `.p12`
  /// bundles. When omitted, a fresh password is generated via
  /// [generateSecurePassword] and stored encrypted alongside the `.p12` entry.
  final SecretSource? p12ExportPassword;

  /// Optional custom [VaultFormat] of the vault's files.
  final VaultFormat? format;

  /// Git commit message used when [readonly] is `false` and entries changed.
  final String commitMessage;
}

/// Configuration for [checkCertificates] and the [certsCheck] verb.
final class CertCheckConfig {
  /// Creates a [CertCheckConfig].
  const CertCheckConfig({
    required this.vault,
    required this.passphrase,
    this.warnBeforeExpiry = const Duration(days: 30),
    this.ascApiKey,
    this.appleTargets = const [],
    this.auditWholeTeam = false,
    this.platform,
    this.format,
  });

  /// Convenience constructor backed by a [GitVaultConfig].
  CertCheckConfig.git({
    required GitVaultConfig gitVault,
    required this.passphrase,
    this.warnBeforeExpiry = const Duration(days: 30),
    this.ascApiKey,
    this.appleTargets = const [],
    this.auditWholeTeam = false,
    this.platform,
    this.format,
  }) : vault = GitCertVaultSource(gitVault);

  /// Convenience constructor backed by an explicit [VaultBackend].
  CertCheckConfig.backend({
    required VaultBackend backend,
    required this.passphrase,
    this.warnBeforeExpiry = const Duration(days: 30),
    this.ascApiKey,
    this.appleTargets = const [],
    this.auditWholeTeam = false,
    this.platform,
    this.format,
  }) : vault = BackendCertVaultSource(backend);

  /// Where encrypted vault blobs are stored (always opened read-only for git
  /// vaults).
  final CertVaultSource vault;

  /// Secret source resolving the symmetric vault passphrase.
  final SecretSource passphrase;

  /// Entries expiring within this duration are flagged as
  /// [CertHealthStatus.expiringSoon] and cause [checkCertificates] to return
  /// [ExitCode.taskFailed] (`1`).
  final Duration warnBeforeExpiry;

  /// Optional App Store Connect API key. When provided, live Apple portal
  /// certificates and provisioning profiles are audited alongside vault
  /// entries.
  ///
  /// Only resources related to [appleTargets] are audited (certificates of
  /// their types, profiles with the names and types of those that have one)
  /// unless [auditWholeTeam] is set.
  final AscApiKey? ascApiKey;

  /// Apple signing targets that scope the live App Store Connect audit.
  final List<AppleSyncTarget> appleTargets;

  /// Audit every certificate and profile of the team instead of only the ones
  /// related to [appleTargets]. A real team usually holds expired or unrelated
  /// resources, so this is off by default.
  final bool auditWholeTeam;

  /// Optional platform filter (`apple`, `android`, or `windows`).
  final VaultPlatform? platform;

  /// Optional custom [VaultFormat] of the vault's files.
  final VaultFormat? format;
}
