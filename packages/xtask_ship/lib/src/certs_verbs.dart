/// Certificate management verbs (`certsSync`, `certsCheck`, and
/// `appleDevicesRegister`) built over [CertVault] and
/// [AppleProvisioningClient].
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'apple_provisioning.dart';
import 'asc_auth.dart';
import 'cert_vault.dart';
import 'crypto.dart';
import 'http_transport.dart';
import 'platform.dart';
import 'secret.dart';

final _appleUdidPattern = RegExp(
  '^(?:[0-9A-Fa-f]{40}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|'
  r'[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12})$',
);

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

/// Declares an Apple signing certificate + provisioning profile pair managed by
/// [syncCertificates] / [certsSync].
final class AppleCertSyncTarget {
  /// Creates an [AppleCertSyncTarget].
  const AppleCertSyncTarget({
    required this.bundleId,
    required this.certificateType,
    required this.profileType,
    required this.profileName,
    this.commonName,
    this.email,
    this.teamId,
  });

  /// Reverse-DNS Apple Bundle ID (for example `com.example.app`).
  final String bundleId;

  /// Signing certificate type required for this target.
  final AppleCertificateType certificateType;

  /// Provisioning profile type required for this target.
  final AppleProfileType profileType;

  /// Display name of the provisioning profile in App Store Connect.
  final String profileName;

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
  /// The profile is named by [profileType] and [bundleId].
  AppleExportedFiles exportedFiles(String exportDirectory) {
    final team = _teamId(teamId);
    final certificate = p.join(
      exportDirectory.trim(),
      '${certificateType.apiValue.toLowerCase()}'
      '${team == null ? '' : '-$team'}',
    );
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

/// The paths of one target's files in an export directory, relative where the
/// directory is. See [AppleCertSyncTarget.exportedFiles].
final class AppleExportedFiles {
  const AppleExportedFiles._({
    required this.certificate,
    required this.certificateP12,
    required this.certificateP12Password,
    required this.provisioningProfile,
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
    this.fastlaneCompatCipher,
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
    this.fastlaneCompatCipher,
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
    this.fastlaneCompatCipher,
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
  /// For [GitCertVaultSource], this value governs whether the git vault is
  /// opened read-only or writable.
  final bool readonly;

  /// App Store Connect API key required when [readonly] is `false` and
  /// [appleTargets] is non-empty.
  final AscApiKey? ascApiKey;

  /// Apple signing targets to verify (when [readonly] is `true`) or
  /// create/repair (when [readonly] is `false`).
  final List<AppleCertSyncTarget> appleTargets;

  /// Warning window used to log upcoming certificate or profile expirations.
  final Duration warnBeforeExpiry;

  /// Optional directory (inside [VerbContext.root] or system temp scratch)
  /// into which decrypted certificates, `.p12` bundles, and profiles are
  /// exported, under the names [AppleCertSyncTarget.exportedFiles] gives.
  final String? exportDirectory;

  /// Optional explicit password used when exporting newly created `.p12`
  /// bundles. When omitted, a fresh password is generated via
  /// [generateSecurePassword] and stored encrypted alongside the `.p12` entry.
  final SecretSource? p12ExportPassword;

  /// Optional custom [VaultFormat] of the vault's files.
  final VaultFormat? format;

  /// Optional custom Fastlane `match` compatibility cipher.
  final VaultCipher? fastlaneCompatCipher;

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
    this.fastlaneCompatCipher,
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
    this.fastlaneCompatCipher,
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
    this.fastlaneCompatCipher,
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
  /// their types, profiles with their names and types) unless
  /// [auditWholeTeam] is set.
  final AscApiKey? ascApiKey;

  /// Apple signing targets that scope the live App Store Connect audit.
  final List<AppleCertSyncTarget> appleTargets;

  /// Audit every certificate and profile of the team instead of only the ones
  /// related to [appleTargets]. A real team usually holds expired or unrelated
  /// resources, so this is off by default.
  final bool auditWholeTeam;

  /// Optional platform filter (`apple`, `android`, or `windows`).
  final VaultPlatform? platform;

  /// Optional custom [VaultFormat] of the vault's files.
  final VaultFormat? format;

  /// Optional custom Fastlane `match` compatibility cipher.
  final VaultCipher? fastlaneCompatCipher;
}

/// A parsed Apple test device entry from a Fastlane-compatible TSV/CSV file or
/// programmatic list.
final class AppleDeviceEntry {
  /// Creates an [AppleDeviceEntry].
  const AppleDeviceEntry({
    required this.udid,
    required this.name,
    this.platform = AppleDevicePlatform.ios,
  });

  /// Unique device identifier (UDID).
  final String udid;

  /// Human-readable device name.
  final String name;

  /// Target Apple device platform (`IOS` or `MAC_OS`).
  final AppleDevicePlatform platform;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is AppleDeviceEntry &&
          other.udid == udid &&
          other.name == name &&
          other.platform == platform);

  @override
  int get hashCode => Object.hash(udid, name, platform);

  @override
  String toString() =>
      'AppleDeviceEntry(udid: $udid, name: $name, '
      'platform: ${platform.apiValue})';
}

/// Configuration for [registerAppleDevices] and the [appleDevicesRegister]
/// verb.
final class AppleDevicesRegisterConfig {
  /// Creates an [AppleDevicesRegisterConfig].
  const AppleDevicesRegisterConfig({
    required this.ascApiKey,
    this.devicesFile,
    this.devices = const [],
    this.defaultPlatform = AppleDevicePlatform.ios,
  });

  /// App Store Connect API credentials.
  final AscApiKey ascApiKey;

  /// Optional path (relative to [VerbContext.root]) to a Fastlane-compatible
  /// TSV (`Device ID\tDevice Name`) or CSV (`udid,name`) devices file.
  final String? devicesFile;

  /// Optional programmatic list of devices to register (combined with
  /// [devicesFile] when both are supplied).
  final List<AppleDeviceEntry> devices;

  /// Default platform when a row does not specify an explicit platform column.
  final AppleDevicePlatform defaultPlatform;
}

// ---------------------------------------------------------------------------
// Verb Factories
// ---------------------------------------------------------------------------

/// `do:` verb wrapping [syncCertificates].
Verb certsSync(
  CertSyncConfig config, {
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  DateTime Function()? now,
  ShipHost? host,
}) =>
    (context) => syncCertificates(
      context,
      config,
      transport: transport,
      jwtSigner: jwtSigner,
      ascBaseUri: ascBaseUri,
      now: now,
      host: host,
    );

/// `do:` verb wrapping [checkCertificates].
Verb certsCheck(
  CertCheckConfig config, {
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  DateTime Function()? now,
  ShipHost? host,
}) =>
    (context) => checkCertificates(
      context,
      config,
      transport: transport,
      jwtSigner: jwtSigner,
      ascBaseUri: ascBaseUri,
      now: now,
      host: host,
    );

/// `do:` verb wrapping [registerAppleDevices].
Verb appleDevicesRegister(
  AppleDevicesRegisterConfig config, {
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  DateTime Function()? now,
  ShipHost? host,
}) =>
    (context) => registerAppleDevices(
      context,
      config,
      transport: transport,
      jwtSigner: jwtSigner,
      ascBaseUri: ascBaseUri,
      now: now,
      host: host,
    );

// ---------------------------------------------------------------------------
// certsSync Implementation
// ---------------------------------------------------------------------------

/// Synchronizes signing certificates and provisioning profiles against a
/// [CertVault].
///
/// - When [CertSyncConfig.readonly] is `true` (default), pulls the vault,
///   verifies required entries exist and are not expired, optionally exports
///   decrypted artifacts into [CertSyncConfig.exportDirectory], and never
///   mutates App Store Connect or pushes to git.
/// - When [CertSyncConfig.readonly] is `false`, inspects live App Store
///   Connect certificates and profiles via [AppleProvisioningClient], repairs
///   missing, expired, or invalid certificates/profiles (generating an RSA
///   CSR, creating the ASC certificate, building a `.p12` bundle, and creating
///   the provisioning profile), writes encrypted artifacts and [CertMetadata]
///   to [CertVault], and calls [VaultBackend.commitAndPush].
Future<int> syncCertificates(
  VerbContext context,
  CertSyncConfig config, {
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  DateTime Function()? now,
  ShipHost? host,
  Future<void> Function(Duration delay)? sleep,
}) async {
  if (context.isInterrupted) {
    context.log('certificate sync interrupted before starting');
    return ExitCode.taskFailed;
  }
  if (config.warnBeforeExpiry < Duration.zero) {
    context.log('warnBeforeExpiry must not be negative');
    return ExitCode.invalidFile;
  }

  final effectiveHost = host ?? ShipHost.current();
  final clock = now ?? DateTime.now;
  final currentTime = clock().toUtc();

  // Created ASC resources not yet revoked. A revoked certificate leaves
  // nothing behind, so it must not turn the exit code into 4.
  var ascMutations = 0;
  bool mutatedRemoteAsc() => ascMutations > 0;
  var vaultCommitted = false;

  try {
    _validateCertSyncConfig(config);

    if (!config.readonly &&
        config.appleTargets.isNotEmpty &&
        config.ascApiKey == null) {
      throw const ShipException(
        'certsSync with `readonly: false` and Apple targets requires '
        '`ascApiKey`',
        exitCode: ExitCode.invalidFile,
      );
    }

    final exportDir = config.exportDirectory == null
        ? null
        : _resolveSafeExportDir(
            context,
            config.exportDirectory!,
            host: effectiveHost,
          );

    final passphrase = await resolveSecretString(
      context,
      config.passphrase,
      host: effectiveHost,
    );
    emitCiMask(context, passphrase, host: effectiveHost);

    return await _withVaultBackend(
      context,
      config.vault,
      readonly: config.readonly,
      host: effectiveHost,
      body: (backend) async {
        final vault = CertVault(
          backend: backend,
          passphrase: passphrase,
          format: config.format,
          fastlaneCompatCipher: config.fastlaneCompatCipher,
        );

        if (config.readonly) {
          return _syncReadonly(
            context,
            vault,
            config,
            currentTime: currentTime,
            now: clock,
            exportDir: exportDir,
            host: effectiveHost,
          );
        }

        if (config.appleTargets.isEmpty) {
          context.log('no Apple targets configured; nothing to sync');
          return ExitCode.success;
        }

        // Before App Store Connect is changed: a certificate that the vault
        // then refuses to store would have to be revoked.
        await vault.verifyPassphrase();

        return withAscClient<int>(
          context,
          config.ascApiKey!,
          (ascClient) async {
            final provisioning = AppleProvisioningClient(ascClient);

            final result = await _syncMutableApple(
              context,
              vault,
              provisioning,
              config,
              currentTime: currentTime,
              host: effectiveHost,
              onRemoteAscMutated: () => ascMutations++,
              onRemoteAscReverted: () => ascMutations--,
              onVaultPushed: () => vaultCommitted = true,
            );

            if (!result.mutatedVault) {
              context.log(
                'all configured certificates and profiles are up to date',
              );
            }

            if (exportDir != null) {
              await _exportResolvedTargets(
                context,
                vault,
                result.resolvedTargets,
                exportDir,
                host: effectiveHost,
              );
            }

            return ExitCode.success;
          },
          host: effectiveHost,
          transport: transport,
          signer: jwtSigner,
          baseUri: ascBaseUri,
          now: clock,
          sleep: sleep,
        );
      },
    );
  } on ShipException catch (error) {
    context.log('certsSync error: ${error.message}');
    if (error.exitCode == ExitCode.missingTool) {
      return ExitCode.missingTool;
    }
    if (vaultCommitted || mutatedRemoteAsc()) {
      context.log(
        vaultCommitted
            ? 'note: vault changes were already committed and pushed before '
                  'this failure'
            : 'note: App Store Connect resources were already mutated before '
                  'this failure',
      );
      return ExitCode.continuationFailed;
    }
    return error.exitCode;
  } on FormatException catch (error) {
    context.log('certsSync invalid input: ${error.message}');
    return (vaultCommitted || mutatedRemoteAsc())
        ? ExitCode.continuationFailed
        : ExitCode.invalidFile;
  } on FileSystemException catch (error) {
    context.log(
      'certsSync filesystem error: ${error.osError?.message ?? error.message}',
    );
    if (vaultCommitted || mutatedRemoteAsc()) {
      context.log(
        vaultCommitted
            ? 'note: vault changes were already committed and pushed before '
                  'this failure'
            : 'note: App Store Connect resources were already mutated before '
                  'this failure',
      );
      return ExitCode.continuationFailed;
    }
    return ExitCode.taskFailed;
  }
}

Future<int> _syncReadonly(
  VerbContext context,
  CertVault vault,
  CertSyncConfig config, {
  required DateTime currentTime,
  required DateTime Function() now,
  required Directory? exportDir,
  required ShipHost host,
}) async {
  if (config.appleTargets.isEmpty) {
    final report = await vault.auditExpirations(
      warnBefore: config.warnBeforeExpiry,
      now: now,
    );
    if (report.findings.isEmpty) {
      context.log('certificate vault is empty');
      return ExitCode.taskFailed;
    }
    for (final finding in report.expiringSoon) {
      context.log(
        'warning: `${finding.path}` expires soon '
        '(${finding.metadata.expiresAt?.toIso8601String()})',
      );
    }
    if (report.expired.isNotEmpty) {
      for (final finding in report.expired) {
        context.log(
          'expired: `${finding.path}` '
          '(${finding.metadata.expiresAt?.toIso8601String()})',
        );
      }
      context.log(
        'readonly sync failed: ${report.expired.length} expired vault '
        'entry/entries found; run certsSync with `readonly: false` to repair',
      );
      return ExitCode.taskFailed;
    }
    context.log(
      'readonly sync verified ${report.findings.length} vault entry/entries',
    );
    return ExitCode.success;
  }

  final appleMeta = await vault.listMetadata(platform: VaultPlatform.apple);
  final issues = <String>[];
  final resolvedTargets = <_ResolvedAppleTarget>[];
  final certEntries = await _loadVaultCertificates(vault, appleMeta);
  final reportedPaths = <String>{};

  for (final target in config.appleTargets) {
    if (context.isInterrupted) {
      context.log('readonly certificate sync interrupted');
      return ExitCode.taskFailed;
    }

    final team = _teamId(target.teamId);
    final (:certificate, :issue, :passedOver) = _readonlyCertificate(
      certEntries,
      target,
    );
    final certMatch = certificate;
    for (final entry in passedOver) {
      if (reportedPaths.add(entry.path)) {
        context.log(
          _leftEntry(
            entry,
            team,
            unproven: 'nothing shows that it is of team `$team`',
          ),
        );
      }
    }
    if (certMatch == null) {
      issues.add(issue!);
    } else {
      final certBytes = await vault.readBytes(certMatch.path);
      if (certBytes == null || certBytes.isEmpty) {
        issues.add(
          'missing certificate bytes at `${certMatch.path}` for '
          '`${target.bundleId}`',
        );
      }
      final keyPath = certMatch.metadata.extra['keyPath'];
      if (keyPath != null) {
        final keyBytes = await vault.readBytes(keyPath);
        if (keyBytes == null || keyBytes.isEmpty) {
          issues.add(
            'missing private key bytes at `$keyPath` for '
            '`${target.bundleId}`',
          );
        }
      }
      final p12Path = certMatch.metadata.extra['p12Path'];
      if (p12Path != null) {
        final p12Bytes = await vault.readBytes(p12Path);
        if (p12Bytes == null || p12Bytes.isEmpty) {
          issues.add(
            'missing PKCS#12 bytes at `$p12Path` for '
            '`${target.bundleId}`',
          );
        }
      }
      final p12PassPath = certMatch.metadata.extra['p12PassPath'];
      if (p12PassPath != null) {
        final p12PassBytes = await vault.readBytes(p12PassPath);
        if (p12PassBytes == null || p12PassBytes.isEmpty) {
          issues.add(
            'missing PKCS#12 password bytes at `$p12PassPath` for '
            '`${target.bundleId}`',
          );
        }
      }
      if (_isExpired(certMatch.metadata.expiresAt, currentTime)) {
        issues.add(
          'expired ${target.certificateType.apiValue} certificate '
          '`${certMatch.metadata.id}` '
          '(${certMatch.metadata.expiresAt!.toIso8601String()})',
        );
      } else if (_isExpiringSoon(
        certMatch.metadata.expiresAt,
        currentTime,
        config.warnBeforeExpiry,
      )) {
        context.log(
          'warning: certificate `${certMatch.metadata.id}` '
          '(${target.certificateType.apiValue}) expires on '
          '${certMatch.metadata.expiresAt!.toIso8601String()}',
        );
      }
    }

    final profileTeam = team ?? certMatch?.teamId;
    final profileMatch = _findVaultProfile(
      appleMeta,
      target,
      isForeign: (meta) =>
          _isOtherTeam(_profileTeam(meta, certEntries), profileTeam),
    );
    if (profileMatch == null) {
      issues.add(
        'missing ${target.profileType.apiValue} profile for '
        '`${target.bundleId}` (`${target.profileName}`)',
      );
    } else {
      final savedName = profileMatch.metadata.displayName;
      if (savedName != target.profileName) {
        issues.add(
          'the profile saved for `${target.bundleId}` is named `$savedName`, '
          'the target wants `${target.profileName}`',
        );
      }
      final profileBytes = await vault.readBytes(profileMatch.path);
      if (profileBytes == null || profileBytes.isEmpty) {
        issues.add(
          'missing profile bytes at `${profileMatch.path}` for '
          '`${target.bundleId}`',
        );
      } else if (_isExpired(profileMatch.metadata.expiresAt, currentTime)) {
        issues.add(
          'expired ${target.profileType.apiValue} profile '
          '`${profileMatch.metadata.displayName}` '
          '(${profileMatch.metadata.expiresAt!.toIso8601String()})',
        );
      } else if (_isExpiringSoon(
        profileMatch.metadata.expiresAt,
        currentTime,
        config.warnBeforeExpiry,
      )) {
        context.log(
          'warning: profile `${profileMatch.metadata.displayName}` '
          '(${target.bundleId}) expires on '
          '${profileMatch.metadata.expiresAt!.toIso8601String()}',
        );
      }
    }

    if (certMatch != null && profileMatch != null) {
      final boundCertId = profileMatch.metadata.extra['certificateId'];
      if (boundCertId != certMatch.metadata.id) {
        issues.add(
          'profile `${profileMatch.metadata.displayName}` '
          '(${target.bundleId}) is bound to certificate '
          '`${boundCertId ?? '<none>'}`, expected `${certMatch.metadata.id}`',
        );
      }
      resolvedTargets.add(
        _ResolvedAppleTarget(
          target: target,
          certPath: certMatch.path,
          p12Path: certMatch.metadata.extra['p12Path'],
          p12PassPath: certMatch.metadata.extra['p12PassPath'],
          profilePath: profileMatch.path,
        ),
      );
    }
  }

  if (issues.isNotEmpty) {
    for (final issue in issues) {
      context.log('certsSync (readonly): $issue');
    }
    context.log(
      'readonly sync failed with ${issues.length} issue(s); run with '
      '`readonly: false` to create or repair entries',
    );
    return ExitCode.taskFailed;
  }

  if (exportDir != null) {
    await _exportResolvedTargets(
      context,
      vault,
      resolvedTargets,
      exportDir,
      host: host,
    );
  }

  context.log(
    'readonly sync verified ${config.appleTargets.length} Apple signing '
    'target(s)',
  );
  return ExitCode.success;
}

Future<({bool mutatedVault, List<_ResolvedAppleTarget> resolvedTargets})>
_syncMutableApple(
  VerbContext context,
  CertVault vault,
  AppleProvisioningClient provisioning,
  CertSyncConfig config, {
  required DateTime currentTime,
  required ShipHost host,
  required void Function() onRemoteAscMutated,
  required void Function() onRemoteAscReverted,
  required void Function() onVaultPushed,
}) async {
  // Every ASC mutation is pushed before the next one: a certificate's private
  // key exists only in this clone until then.
  Future<void> pushVault(String what) async {
    await vault.backend.commitAndPush(config.commitMessage);
    onVaultPushed();
    context.log('committed and pushed $what to vault');
  }

  final appleMeta = await vault.listMetadata(platform: VaultPlatform.apple);
  final liveCertsByType = <AppleCertificateType, List<AscCertificate>>{};
  final liveProfilesByType = <AppleProfileType, List<AscProfile>>{};
  final liveDevicesByPlatform = <AppleDevicePlatform, List<AscDevice>>{};
  final bundleIdsByIdentifier = <String, AscBundleId>{};
  final reusableCertByType = <AppleCertificateType, _VaultEntry?>{};
  final activeCertByType = <AppleCertificateType, _VaultEntry>{};
  final certEntries = await _loadVaultCertificates(vault, appleMeta);
  final resolvedTargets = <_ResolvedAppleTarget>[];
  var mutatedVault = false;

  // Phase 1 (read-only pre-flight): inspect vault + live ASC state and resolve
  // every Bundle ID and required device list BEFORE creating any ASC
  // certificate or deleting any ASC profile.
  final healthyProfileByIndex = <int, _VaultEntry>{};
  final targetsNeedingProfile = <AppleCertSyncTarget>[];

  for (final target in config.appleTargets) {
    liveCertsByType[target.certificateType] ??= await provisioning
        .listCertificates(context, type: target.certificateType);
  }

  // The key is of one team, which its certificates name.
  final configuredTeam = config.appleTargets
      .map((target) => _teamId(target.teamId))
      .nonNulls
      .firstOrNull;
  final keyTeams = {
    for (final certs in liveCertsByType.values)
      for (final cert in certs)
        if (cert.certificateBytes case final der?) ?_certificateTeamId(der),
  };
  if (configuredTeam != null &&
      keyTeams.any((team) => team != configuredTeam)) {
    throw ShipException(
      'targets name `teamId` `$configuredTeam`, but the certificates of this '
      'App Store Connect API key are of team '
      '${keyTeams.map((team) => '`$team`').join(', ')}; fix `teamId` or use '
      "that team's key",
      exitCode: ExitCode.invalidFile,
    );
  }
  final runTeam =
      configuredTeam ?? (keyTeams.length == 1 ? keyTeams.single : null);

  // Whether [entry] may be reused, replaced and deleted by this run.
  bool isOwn(_VaultEntry entry, String? team) {
    if (entry.teamId != null && team != null) {
      return entry.teamId == team;
    }
    return liveCertsByType.values.any(
      (certs) => certs.any((cert) => cert.id == entry.metadata.id),
    );
  }

  List<_VaultEntry> ownCertificates(
    AppleCertificateType type,
    String? team,
  ) => [
    for (final entry in _certificatesOfType(certEntries, type))
      if (isOwn(entry, team)) entry,
  ];

  bool isForeignProfile(CertMetadata profile, String? team) =>
      _isOtherTeam(_profileTeam(profile, certEntries), team) &&
      !liveProfilesByType.values.any(
        (profiles) => profiles.any((live) => live.id == profile.id),
      );

  // Teams share a profile path, so one must not write over the other's.
  void refuseForeignProfilePath(AppleCertSyncTarget target, String? team) {
    final path = _profilePath(target);
    final saved = appleMeta[path];
    if (saved != null && isForeignProfile(saved, team)) {
      throw ShipException(
        '`$path` holds a profile of team '
        '`${_profileTeam(saved, certEntries)}`, and this sync is for team '
        '`$team`; keep each team in its own vault or vault branch, or delete '
        'that entry from the vault if it is stale',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  for (var i = 0; i < config.appleTargets.length; i++) {
    if (context.isInterrupted) {
      throw const ShipException('certificate sync interrupted');
    }
    final target = config.appleTargets[i];

    if (!reusableCertByType.containsKey(target.certificateType)) {
      final liveCertById = {
        for (final cert in liveCertsByType[target.certificateType]!)
          cert.id: cert,
      };
      final existingVaultCert = ownCertificates(
        target.certificateType,
        runTeam,
      ).firstOrNull;
      _VaultEntry? reusableCert;
      final liveCert = existingVaultCert == null
          ? null
          : liveCertById[existingVaultCert.metadata.id];
      if (existingVaultCert != null &&
          liveCert != null &&
          !_isExpired(existingVaultCert.metadata.expiresAt, currentTime) &&
          !_isExpired(liveCert.expirationDate, currentTime)) {
        final certBytes = await vault.readBytes(existingVaultCert.path);
        final keyPath = existingVaultCert.metadata.extra['keyPath'];
        final p12Path = existingVaultCert.metadata.extra['p12Path'];
        final p12PassPath = existingVaultCert.metadata.extra['p12PassPath'];
        final keyBytes = keyPath == null
            ? null
            : await vault.readBytes(keyPath);
        final p12Bytes = p12Path == null
            ? null
            : await vault.readBytes(p12Path);
        final p12PassBytes = p12PassPath == null
            ? null
            : await vault.readBytes(p12PassPath);
        final hasKey =
            keyPath == null || (keyBytes != null && keyBytes.isNotEmpty);
        final hasP12 =
            p12Path == null || (p12Bytes != null && p12Bytes.isNotEmpty);
        final hasP12Pass =
            p12PassPath == null ||
            (p12PassBytes != null && p12PassBytes.isNotEmpty);
        if (certBytes != null &&
            certBytes.isNotEmpty &&
            hasKey &&
            hasP12 &&
            hasP12Pass) {
          reusableCert = existingVaultCert;
        }
      }
      reusableCertByType[target.certificateType] = reusableCert;
    }

    final liveProfiles = liveProfilesByType[target.profileType] ??=
        List<AscProfile>.of(
          await provisioning.listProfiles(
            context,
            profileType: target.profileType,
          ),
        );
    final liveProfilesById = {
      for (final profile in liveProfiles) profile.id: profile,
    };

    final reusableCert = reusableCertByType[target.certificateType];
    final team = reusableCert?.teamId ?? runTeam;
    refuseForeignProfilePath(target, team);
    final existingProfile = _findVaultProfile(
      appleMeta,
      target,
      isForeign: (meta) => isForeignProfile(meta, team),
    );
    var profileHealthy = false;
    if (reusableCert != null && existingProfile != null) {
      final liveMatch = liveProfilesById[existingProfile.metadata.id];
      final boundCertId = existingProfile.metadata.extra['certificateId'];
      final profileBytes = await vault.readBytes(existingProfile.path);
      if (liveMatch != null &&
          liveMatch.isActive &&
          liveMatch.name == target.profileName &&
          existingProfile.metadata.displayName == target.profileName &&
          boundCertId == reusableCert.metadata.id &&
          profileBytes != null &&
          profileBytes.isNotEmpty &&
          !_isExpired(existingProfile.metadata.expiresAt, currentTime) &&
          !_isExpired(liveMatch.expirationDate, currentTime)) {
        profileHealthy = true;
        healthyProfileByIndex[i] = existingProfile;
      }
    }

    if (!profileHealthy) {
      targetsNeedingProfile.add(target);
    }
  }

  for (final target in targetsNeedingProfile) {
    if (context.isInterrupted) {
      throw const ShipException('certificate sync interrupted');
    }
    bundleIdsByIdentifier[target.bundleId] ??= await provisioning
        .requireBundleId(context, target.bundleId);

    if (target.profileType.requiresDevices) {
      final platform = target.profileType.devicePlatform;
      final devices = liveDevicesByPlatform[platform] ??= await provisioning
          .listDevices(context, platform: platform);
      final hasEnabledDevice = devices.any((device) => device.isEnabled);
      if (!hasEnabledDevice) {
        throw ShipException(
          'no enabled ${platform.apiValue} devices are registered in App Store '
          'Connect for ${target.profileType.apiValue} profile '
          '`${target.profileName}` — register at least one device via '
          '`appleDevicesRegister` before syncing',
          exitCode: ExitCode.invalidFile,
        );
      }
    }
  }

  // Phase 2 (mutations): create missing/expired certificates and repair or
  // recreate missing/invalid/unbound provisioning profiles.
  for (var i = 0; i < config.appleTargets.length; i++) {
    if (context.isInterrupted) {
      throw const ShipException('certificate sync interrupted');
    }
    final target = config.appleTargets[i];

    // The certificate first: the profile has to name it.
    var activeCert = activeCertByType[target.certificateType];
    if (activeCert == null) {
      final reusableCert = reusableCertByType[target.certificateType];
      if (reusableCert != null) {
        activeCert = reusableCert;
        context.log(
          'reusing valid ${target.certificateType.apiValue} certificate '
          '`${reusableCert.metadata.id}`',
        );
      } else {
        context.log(
          'creating new ${target.certificateType.apiValue} certificate via '
          'App Store Connect',
        );
        activeCert = await _createAndStoreAppleCertificate(
          context,
          vault,
          provisioning,
          target,
          p12ExportPassword: config.p12ExportPassword,
          configuredTeam: configuredTeam,
          runTeam: runTeam,
          host: host,
          onRemoteAscMutated: onRemoteAscMutated,
          onRemoteAscReverted: onRemoteAscReverted,
          persist: (entry) async {
            final team = entry.teamId ?? runTeam;
            for (final stale in ownCertificates(target.certificateType, team)) {
              if (stale.path != entry.path) {
                await _deleteStaleCertificateEntry(vault, stale);
                appleMeta.remove(stale.path);
              }
            }
            await pushVault('certificate `${entry.metadata.id}`');
          },
        );
        appleMeta[activeCert.path] = activeCert.metadata;
        certEntries.add(activeCert);
        mutatedVault = true;
      }
      // Said here, once the team of the run is as known as it gets.
      final team = activeCert.teamId ?? runTeam;
      for (final entry in _certificatesOfType(
        certEntries,
        target.certificateType,
      )) {
        if (entry.path != activeCert.path && !isOwn(entry, team)) {
          context.log(
            _leftEntry(
              entry,
              team,
              unproven:
                  'App Store Connect does not list certificate '
                  '`${entry.metadata.id}` under this API key, and nothing else '
                  'shows that it is of this team',
            ),
          );
        }
      }
      activeCertByType[target.certificateType] = activeCert;
    }

    // Then an active profile that names that certificate.
    var activeProfile = healthyProfileByIndex[i];
    if (activeProfile != null) {
      context.log(
        'reusing active ${target.profileType.apiValue} profile '
        '`${activeProfile.metadata.displayName}`',
      );
    } else {
      final team = activeCert.teamId ?? runTeam;
      refuseForeignProfilePath(target, team);
      final staleProfile = _findVaultProfile(
        appleMeta,
        target,
        isForeign: (meta) => isForeignProfile(meta, team),
      );
      context.log(
        'creating/repairing ${target.profileType.apiValue} profile '
        '`${target.profileName}` for `${target.bundleId}`',
      );
      final bundle = bundleIdsByIdentifier[target.bundleId]!;
      final liveProfiles = liveProfilesByType[target.profileType]!;

      // ASC profiles with this name and type. They are deleted only after
      // the replacement is stored and pushed, so a failed create or push
      // never leaves the target without a profile.
      final matchingProfiles = [
        for (final existing in liveProfiles)
          if (existing.name == target.profileName &&
              existing.profileType == target.profileType)
            existing,
      ];

      var deviceIds = const <String>[];
      if (target.profileType.requiresDevices) {
        final platform = target.profileType.devicePlatform;
        final devices = liveDevicesByPlatform[platform]!;
        deviceIds = [
          for (final device in devices)
            if (device.isEnabled) device.id,
        ];
      }

      final AscProfile createdProfile;
      try {
        createdProfile = await provisioning.createProfile(
          context,
          name: target.profileName,
          profileType: target.profileType,
          bundleIdId: bundle.id,
          certificateIds: [activeCert.metadata.id],
          deviceIds: deviceIds,
        );
      } on ShipHttpException catch (error) {
        if (matchingProfiles.isEmpty) {
          rethrow;
        }
        // ASC may refuse a second profile with the same name; the old one is
        // still in place because the delete comes after a successful create.
        throw ShipException(
          'App Store Connect refused to create ${target.profileType.apiValue} '
          'profile `${target.profileName}` while profile '
          '${matchingProfiles.map((e) => '`${e.id}`').join(', ')} with that '
          'name still exists (possible name clash): ${error.message}. The '
          'existing profile was left in place; delete it in the developer '
          'portal or change `profileName`, then re-run.',
          exitCode: error.exitCode,
          cause: error,
        );
      }
      onRemoteAscMutated();
      liveProfiles.add(createdProfile);

      final profileBytes = createdProfile.profileBytes;
      final profilePath = _profilePath(target);
      try {
        if (profileBytes == null || profileBytes.isEmpty) {
          throw ShipException(
            'App Store Connect returned empty profileContent for created '
            'profile `${createdProfile.id}`',
          );
        }

        final profileMeta = CertMetadata(
          id: createdProfile.id,
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: target.bundleId,
          displayName: createdProfile.name,
          sha256Fingerprint: crypto.sha256.convert(profileBytes).toString(),
          expiresAt: createdProfile.expirationDate,
          teamId: team,
          extra: {
            'profileType': target.profileType.apiValue,
            'profileState': createdProfile.profileState,
            'uuid': createdProfile.uuid,
            'certificateId': activeCert.metadata.id,
          },
        );
        await vault.writeBytes(profilePath, profileBytes);
        await vault.writeMetadata(profilePath, profileMeta);
        if (staleProfile != null && staleProfile.path != profilePath) {
          await vault.deleteEntry(staleProfile.path);
          appleMeta.remove(staleProfile.path);
        }
        activeProfile = _VaultEntry(
          path: profilePath,
          metadata: profileMeta,
          teamId: team,
        );
        appleMeta[profilePath] = profileMeta;
        mutatedVault = true;
        await pushVault('profile `${createdProfile.id}`');
      } on Object catch (error) {
        final reason = error is ShipException ? error.message : '$error';
        // Deleting would break a profile that did reach the vault.
        if (error is VaultPushOutcomeUnknownException) {
          throw ShipException(
            'profile `${createdProfile.id}`: $reason. Look in the history of '
            "the vault branch for this run's change of `$profilePath`, and "
            'only if it is not there delete profile `${createdProfile.id}` in '
            'App Store Connect by hand',
            exitCode: ExitCode.continuationFailed,
            cause: error,
          );
        }
        try {
          await provisioning.deleteProfile(context, createdProfile.id);
        } on Object catch (deleteError) {
          final deleteReason = deleteError is ShipException
              ? deleteError.message
              : '$deleteError';
          throw ShipException(
            'failed to store profile `${createdProfile.id}` ($reason) and '
            'could not delete it ($deleteReason); delete profile '
            '`${createdProfile.id}` in App Store Connect by hand',
            exitCode: ExitCode.continuationFailed,
            cause: error,
          );
        }
        liveProfiles.removeWhere((profile) => profile.id == createdProfile.id);
        onRemoteAscReverted();
        context.log('deleted profile `${createdProfile.id}` after failure');
        throw ShipException(
          '$reason; profile `${createdProfile.id}` was deleted, nothing was '
          'left in App Store Connect',
          exitCode:
              error is ShipException && error.exitCode == ExitCode.missingTool
              ? ExitCode.missingTool
              : ExitCode.taskFailed,
          cause: error,
        );
      }

      for (final existing in matchingProfiles) {
        await provisioning.deleteProfile(context, existing.id);
        liveProfiles.removeWhere((profile) => profile.id == existing.id);
      }
    }

    resolvedTargets.add(
      _ResolvedAppleTarget(
        target: target,
        certPath: activeCert.path,
        p12Path: activeCert.metadata.extra['p12Path'],
        p12PassPath: activeCert.metadata.extra['p12PassPath'],
        profilePath: activeProfile.path,
      ),
    );
  }

  return (mutatedVault: mutatedVault, resolvedTargets: resolvedTargets);
}

Future<_VaultEntry> _createAndStoreAppleCertificate(
  VerbContext context,
  CertVault vault,
  AppleProvisioningClient provisioning,
  AppleCertSyncTarget target, {
  required SecretSource? p12ExportPassword,
  required String? configuredTeam,
  required String? runTeam,
  required ShipHost host,
  required void Function() onRemoteAscMutated,
  required void Function() onRemoteAscReverted,
  required Future<void> Function(_VaultEntry entry) persist,
}) => context.withScratchDir((scratchDir) async {
  // Resolve export password before creating a certificate in ASC so invalid
  // secret configuration fails locally without burning Apple cert quota.
  final generatedP12Password = p12ExportPassword == null;
  final p12Password = generatedP12Password
      ? generateSecurePassword()
      : await resolveSecretString(context, p12ExportPassword, host: host);
  emitCiMask(context, p12Password, host: host);

  final csrResult = await generateRsaCsr(
    context,
    scratchDir,
    commonName:
        target.commonName ?? 'xtask_ship ${target.certificateType.apiValue}',
    email: target.email,
    host: host,
  );
  final secretsToRedact = <String>[p12Password, csrResult.privateKeyPem];

  final createdCert = await provisioning.createCertificate(
    context,
    type: target.certificateType,
    csrPem: csrResult.csrPem,
  );
  onRemoteAscMutated();
  context.log(
    'created App Store Connect ${target.certificateType.apiValue} certificate '
    '`${createdCert.id}`',
  );

  final typeKey = target.certificateType.apiValue.toLowerCase();
  final certPath = CertVault.appleCertPath(typeKey, createdCert.id);

  // The key exists only in this process until persist() has pushed it; any
  // failure before that leaves a certificate in ASC nobody can use, and Apple
  // caps certificates per team, so take it back.
  try {
    final certDer = createdCert.certificateBytes;
    if (certDer == null || certDer.isEmpty) {
      throw ShipException(
        'App Store Connect returned empty certificateContent for created '
        'certificate `${createdCert.id}`',
      );
    }

    // Before anything of the other team could be taken for this one's.
    final issuedTo = _certificateTeamId(certDer);
    if (issuedTo != null &&
        configuredTeam != null &&
        issuedTo != configuredTeam) {
      throw ShipException(
        'App Store Connect issued the certificate to team `$issuedTo`, but the '
        "target names `$configuredTeam`; fix `teamId` or use that team's key",
      );
    }

    final p12Bytes = await buildPkcs12(
      context,
      scratchDir,
      certificateDer: certDer,
      privateKeyPem: csrResult.privateKeyPem,
      exportPassword: p12Password,
      friendlyName: createdCert.name,
      host: host,
    );

    final keyPath = CertVault.appleKeyPath(typeKey, createdCert.id);
    final p12Path = CertVault.appleP12Path(typeKey, createdCert.id);
    final p12PassPath = generatedP12Password ? '$p12Path.pass' : null;

    await vault.writeBytes(certPath, certDer);
    await vault.writeBytes(
      keyPath,
      Uint8List.fromList(utf8.encode(csrResult.privateKeyPem)),
    );
    await vault.writeBytes(p12Path, p12Bytes);
    if (p12PassPath != null) {
      await vault.writeBytes(
        p12PassPath,
        Uint8List.fromList(utf8.encode(p12Password)),
      );
    }

    final teamId = issuedTo ?? configuredTeam ?? runTeam;
    final metadata = CertMetadata(
      id: createdCert.id,
      platform: VaultPlatform.apple,
      kind: VaultEntryKind.appleCertificate,
      identifier: target.bundleId,
      displayName: createdCert.name,
      serialNumber: createdCert.serialNumber.isEmpty
          ? null
          : createdCert.serialNumber,
      sha256Fingerprint: crypto.sha256.convert(certDer).toString(),
      expiresAt: createdCert.expirationDate,
      teamId: teamId,
      extra: {
        'certificateType': target.certificateType.apiValue,
        'keyPath': keyPath,
        'p12Path': p12Path,
        'p12PassPath': ?p12PassPath,
      },
    );
    await vault.writeMetadata(certPath, metadata);
    final entry = _VaultEntry(
      path: certPath,
      metadata: metadata,
      teamId: teamId,
    );
    await persist(entry);
    return entry;
  } on Object catch (error) {
    final reason = redactSecrets(
      error is ShipException ? error.message : '$error',
      secretsToRedact,
    );
    // Revoking would break a certificate that did reach the vault.
    if (error is VaultPushOutcomeUnknownException) {
      throw ShipException(
        'certificate `${createdCert.id}`: $reason. Look for `$certPath` in the '
        'vault, and only if it is not there revoke the certificate in App '
        'Store Connect by hand',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    try {
      await provisioning.revokeCertificate(context, createdCert.id);
    } on Object catch (revokeError) {
      final revokeReason = redactSecrets(
        revokeError is ShipException ? revokeError.message : '$revokeError',
        secretsToRedact,
      );
      throw ShipException(
        'failed to store certificate `${createdCert.id}` ($reason) and could '
        'not revoke it ($revokeReason); revoke certificate '
        '`${createdCert.id}` in App Store Connect by hand',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    onRemoteAscReverted();
    context.log('revoked certificate `${createdCert.id}` after failure');
    throw ShipException(
      '$reason; certificate `${createdCert.id}` was revoked, nothing was left '
      'in App Store Connect',
      exitCode: error is ShipException && error.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
      cause: error,
    );
  }
}, prefix: 'xtask_cert_');

// ---------------------------------------------------------------------------
// certsCheck Implementation
// ---------------------------------------------------------------------------

/// Audits expiration health across all entries in [CertVault] (Apple, Android,
/// and Windows) and optionally live App Store Connect portal certificates and
/// provisioning profiles when [CertCheckConfig.ascApiKey] is supplied.
///
/// Logs an aligned status table via [VerbContext.log] and returns
/// [ExitCode.success] (`0`) when every entry is valid or
/// [ExitCode.taskFailed] (`1`) if any entry is expired, invalid, or expiring
/// within [CertCheckConfig.warnBeforeExpiry].
Future<int> checkCertificates(
  VerbContext context,
  CertCheckConfig config, {
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  DateTime Function()? now,
  ShipHost? host,
  Future<void> Function(Duration delay)? sleep,
}) async {
  if (context.isInterrupted) {
    context.log('certificate check interrupted before starting');
    return ExitCode.taskFailed;
  }
  if (config.warnBeforeExpiry < Duration.zero) {
    context.log('warnBeforeExpiry must not be negative');
    return ExitCode.invalidFile;
  }

  final effectiveHost = host ?? ShipHost.current();
  final clock = now ?? DateTime.now;

  try {
    _validateTargets(config.appleTargets);

    final passphrase = await resolveSecretString(
      context,
      config.passphrase,
      host: effectiveHost,
    );
    emitCiMask(context, passphrase, host: effectiveHost);

    final certificateIssues = <String>[];
    final vaultFindings = await _withVaultBackend(
      context,
      config.vault,
      readonly: true,
      host: effectiveHost,
      body: (backend) async {
        final vault = CertVault(
          backend: backend,
          passphrase: passphrase,
          format: config.format,
          fastlaneCompatCipher: config.fastlaneCompatCipher,
        );
        final report = await vault.auditExpirations(
          warnBefore: config.warnBeforeExpiry,
          now: clock,
          platform: config.platform,
        );
        if (config.appleTargets.isNotEmpty &&
            (config.platform ?? VaultPlatform.apple) == VaultPlatform.apple) {
          final certEntries = await _loadVaultCertificates(
            vault,
            await vault.listMetadata(platform: VaultPlatform.apple),
          );
          // A vault with no certificate of a type has nothing to choose from:
          // targets also just scope the App Store Connect audit.
          certificateIssues.addAll([
            for (final target in config.appleTargets)
              if (_certificatesOfType(
                certEntries,
                target.certificateType,
              ).isNotEmpty)
                ?_readonlyCertificate(certEntries, target).issue,
          ]);
        }
        return report.findings;
      },
    );

    final allFindings = <CertAuditFinding>[...vaultFindings];

    if (config.ascApiKey case final apiKey?
        when config.platform == null ||
            config.platform == VaultPlatform.apple) {
      await withAscClient<void>(
        context,
        apiKey,
        (ascClient) async {
          final provisioning = AppleProvisioningClient(ascClient);
          final currentTime = clock().toUtc();

          final List<AscCertificate> liveCerts;
          final List<AscProfile> liveProfiles;
          if (config.auditWholeTeam) {
            liveCerts = await provisioning.listCertificates(context);
            liveProfiles = await provisioning.listProfiles(context);
          } else if (config.appleTargets.isEmpty) {
            context.log(
              'no appleTargets configured; skipping the App Store Connect '
              'audit (set auditWholeTeam to audit the whole team)',
            );
            liveCerts = const [];
            liveProfiles = const [];
          } else {
            final certTypes = {
              for (final target in config.appleTargets) target.certificateType,
            };
            final profileKeys = {
              for (final target in config.appleTargets)
                (target.profileType, target.profileName),
            };
            final seenCerts = <String>{};
            liveCerts = [
              for (final type in certTypes)
                for (final cert in await provisioning.listCertificates(
                  context,
                  type: type,
                ))
                  if (seenCerts.add(cert.id)) cert,
            ];
            final seenProfiles = <String>{};
            liveProfiles = [
              for (final profileType in {
                for (final target in config.appleTargets) target.profileType,
              })
                for (final profile in await provisioning.listProfiles(
                  context,
                  profileType: profileType,
                ))
                  if (profileKeys.contains((profileType, profile.name)) &&
                      seenProfiles.add(profile.id))
                    profile,
            ];
          }
          for (final cert in liveCerts) {
            final (status, remaining) = _evaluateExpiry(
              cert.expirationDate,
              currentTime,
              config.warnBeforeExpiry,
            );
            allFindings.add(
              CertAuditFinding(
                path: 'asc://certificates/${cert.id}',
                metadata: CertMetadata(
                  id: cert.id,
                  platform: VaultPlatform.apple,
                  kind: VaultEntryKind.appleCertificate,
                  identifier: cert.rawCertificateType,
                  displayName: cert.name,
                  serialNumber: cert.serialNumber.isEmpty
                      ? null
                      : cert.serialNumber,
                  expiresAt: cert.expirationDate,
                  extra: {'certificateType': cert.rawCertificateType},
                ),
                status: status,
                remaining: remaining,
              ),
            );
          }

          for (final profile in liveProfiles) {
            final (expiryStatus, remaining) = _evaluateExpiry(
              profile.expirationDate,
              currentTime,
              config.warnBeforeExpiry,
            );
            final status = expiryStatus == CertHealthStatus.expired
                ? CertHealthStatus.expired
                : !profile.isActive
                ? CertHealthStatus.invalid
                : expiryStatus;
            allFindings.add(
              CertAuditFinding(
                path: 'asc://profiles/${profile.id}',
                metadata: CertMetadata(
                  id: profile.id,
                  platform: VaultPlatform.apple,
                  kind: VaultEntryKind.appleProfile,
                  identifier: profile.name,
                  displayName: profile.name,
                  expiresAt: profile.expirationDate,
                  extra: {
                    'profileType': profile.rawProfileType,
                    'profileState': profile.profileState,
                    'uuid': profile.uuid,
                  },
                ),
                status: status,
                remaining: remaining,
              ),
            );
          }
        },
        host: effectiveHost,
        transport: transport,
        signer: jwtSigner,
        baseUri: ascBaseUri,
        now: clock,
        sleep: sleep,
      );
    }

    allFindings.sort((a, b) {
      final severityCompare = _auditSeverity(
        a.status,
      ).compareTo(_auditSeverity(b.status));
      if (severityCompare != 0) {
        return severityCompare;
      }
      return a.path.compareTo(b.path);
    });

    final report = CertAuditReport(allFindings);
    for (final line in report.formatTable().split('\n')) {
      context.log(line);
    }
    context.log(
      'audit summary: ${report.valid.length} valid, '
      '${report.expiringSoon.length} expiring soon, '
      '${report.expired.length} expired, '
      '${report.invalid.length} invalid',
    );
    for (final issue in certificateIssues) {
      context.log('certsCheck: $issue');
    }
    return report.hasIssues || certificateIssues.isNotEmpty
        ? ExitCode.taskFailed
        : ExitCode.success;
  } on ShipException catch (error) {
    context.log('certsCheck error: ${error.message}');
    return error.exitCode;
  } on FormatException catch (error) {
    context.log('certsCheck invalid data: ${error.message}');
    return ExitCode.invalidFile;
  }
}

// ---------------------------------------------------------------------------
// parseDevicesFile & appleDevicesRegister Implementation
// ---------------------------------------------------------------------------

/// Parses a Fastlane-compatible devices file in either tab-separated
/// (`Device ID\tDevice Name[\tDevice Platform]`) or comma-separated
/// (`udid,name[,platform]`) format.
///
/// Blank lines, `#` comments, UTF-8 BOMs, and header rows (`Device ID` /
/// `udid` + `Device Name` / `name`) are skipped automatically. Throws
/// [FormatException] with the 1-based line number on malformed entries.
List<AppleDeviceEntry> parseDevicesFile(
  String content, {
  AppleDevicePlatform defaultPlatform = AppleDevicePlatform.ios,
}) {
  final stripped = content.startsWith('\uFEFF')
      ? content.substring(1)
      : content;
  final lines = stripped.split(RegExp(r'\r\n|\r|\n'));
  final entries = <AppleDeviceEntry>[];

  for (var i = 0; i < lines.length; i++) {
    final lineNumber = i + 1;
    final rawLine = lines[i];
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) {
      continue;
    }

    final columns = rawLine.contains('\t')
        ? rawLine.split('\t').map((cell) => cell.trim()).toList()
        : _parseCsvLine(rawLine, lineNumber: lineNumber);

    if (columns.length < 2) {
      throw FormatException(
        'devices file line $lineNumber must contain at least 2 columns '
        '(UDID and name)',
      );
    }

    final col0 = columns[0].trim();
    final col1 = columns[1].trim();
    if (_isDevicesHeader(col0, col1)) {
      continue;
    }

    if (col0.isEmpty) {
      throw FormatException('devices file line $lineNumber has empty UDID');
    }
    if (!_appleUdidPattern.hasMatch(col0)) {
      throw FormatException(
        'devices file line $lineNumber has invalid Apple UDID `$col0` '
        '(expected 40-char hex, 8-16 hex, or 36-char UUID)',
      );
    }
    if (col1.isEmpty) {
      throw FormatException(
        'devices file line $lineNumber has empty device name',
      );
    }

    var platform = defaultPlatform;
    if (columns.length >= 3 && columns[2].trim().isNotEmpty) {
      platform = _parseDevicePlatform(columns[2].trim(), lineNumber);
    }

    entries.add(AppleDeviceEntry(udid: col0, name: col1, platform: platform));
  }
  return entries;
}

/// Idempotently registers Apple test devices in App Store Connect, skipping
/// UDIDs that are already registered.
Future<int> registerAppleDevices(
  VerbContext context,
  AppleDevicesRegisterConfig config, {
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  DateTime Function()? now,
  ShipHost? host,
  Future<void> Function(Duration delay)? sleep,
}) async {
  if (context.isInterrupted) {
    context.log('device registration interrupted before starting');
    return ExitCode.taskFailed;
  }

  final effectiveHost = host ?? ShipHost.current();
  var registeredCount = 0;

  try {
    if (context.args.length > 1) {
      throw ShipException(
        'appleDevicesRegister accepts at most one devicesFile CLI argument, '
        'got ${context.args.length}',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (context.args.isNotEmpty && config.devicesFile != null) {
      throw const ShipException(
        'appleDevicesRegister received a CLI devicesFile argument alongside '
        '`config.devicesFile`; pass only one',
        exitCode: ExitCode.invalidFile,
      );
    }

    final entries = <AppleDeviceEntry>[...config.devices];
    final filePath =
        config.devicesFile ??
        (context.args.length == 1 ? context.args.first : null);

    if (filePath != null) {
      final file = _resolveSafeInputFile(context, filePath);
      if (!file.existsSync()) {
        throw ShipException(
          'devices file `$filePath` does not exist',
          exitCode: ExitCode.invalidFile,
        );
      }
      final parsed = parseDevicesFile(
        file.readAsStringSync(),
        defaultPlatform: config.defaultPlatform,
      );
      entries.addAll(parsed);
    } else if (entries.isEmpty) {
      throw const ShipException(
        'no devices or devicesFile provided to appleDevicesRegister',
        exitCode: ExitCode.invalidFile,
      );
    }

    if (entries.isEmpty) {
      context.log('devices file contains 0 devices; nothing to register');
      return ExitCode.success;
    }

    // Validate all entries (both file and programmatic config.devices) upfront
    // before resolving credentials or making any HTTP call.
    for (final entry in entries) {
      final trimmedName = entry.name.trim();
      final trimmedUdid = entry.udid.trim();
      if (trimmedName.isEmpty) {
        throw ArgumentError.value(
          entry.name,
          'name',
          'device name must not be empty',
        );
      }
      if (!_appleUdidPattern.hasMatch(trimmedUdid)) {
        throw ShipException(
          'invalid Apple device UDID `${entry.udid}` for `$trimmedName` '
          '(expected 40-char hex, 8-16 hex, or 36-char UUID)',
          exitCode: ExitCode.invalidFile,
        );
      }
    }

    return await withAscClient<int>(
      context,
      config.ascApiKey,
      (ascClient) async {
        final provisioning = AppleProvisioningClient(ascClient);

        final existing = await provisioning.listDevices(context);
        final existingByUdid = <String, AscDevice>{
          for (final device in existing)
            device.udid.trim().toLowerCase(): device,
        };
        final knownUdids = <String>{...existingByUdid.keys};

        var skippedCount = 0;
        for (final entry in entries) {
          if (context.isInterrupted) {
            context.log(
              'device registration interrupted after registering '
              '$registeredCount device(s)',
            );
            return registeredCount > 0
                ? ExitCode.continuationFailed
                : ExitCode.taskFailed;
          }
          final normalizedUdid = entry.udid.trim().toLowerCase();
          if (knownUdids.contains(normalizedUdid)) {
            skippedCount++;
            final existingDevice = existingByUdid[normalizedUdid];
            if (existingDevice != null && !existingDevice.isEnabled) {
              context.log(
                'warning: device `${entry.name}` (${entry.udid}) is already '
                'registered in App Store Connect as `${existingDevice.name}` '
                'with status `${existingDevice.status}` and will not be '
                'included in provisioning profiles until re-enabled',
              );
            } else {
              context.log(
                'skipping already-registered device `${entry.name}` '
                '(${entry.udid})',
              );
            }
            continue;
          }

          final created = await provisioning.registerDevice(
            context,
            name: entry.name,
            udid: entry.udid,
            platform: entry.platform,
          );
          knownUdids.add(normalizedUdid);
          registeredCount++;
          context.log(
            'registered device `${created.name}` (${created.udid}, '
            '${created.rawPlatform})',
          );
        }

        context.log(
          'Apple devices summary: $registeredCount registered, '
          '$skippedCount already present (${entries.length} total)',
        );
        return ExitCode.success;
      },
      host: effectiveHost,
      transport: transport,
      signer: jwtSigner,
      baseUri: ascBaseUri,
      now: now,
      sleep: sleep,
    );
  } on ShipException catch (error) {
    context.log('appleDevicesRegister error: ${error.message}');
    if (error.exitCode == ExitCode.missingTool) {
      return ExitCode.missingTool;
    }
    return registeredCount > 0 ? ExitCode.continuationFailed : error.exitCode;
    // Convert programmatic invalid-argument failures (e.g. empty device name
    // or bad field values) into ExitCode.invalidFile at the verb boundary.
    // ignore: avoid_catching_errors
  } on ArgumentError catch (error) {
    context.log('appleDevicesRegister invalid argument: ${error.message}');
    return registeredCount > 0
        ? ExitCode.continuationFailed
        : ExitCode.invalidFile;
  } on FormatException catch (error) {
    context.log('appleDevicesRegister invalid devices file: ${error.message}');
    return ExitCode.invalidFile;
  } on FileSystemException catch (error) {
    context.log(
      'appleDevicesRegister cannot read devices file: '
      '${error.osError?.message ?? error.message}',
    );
    return ExitCode.invalidFile;
  }
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

final class _VaultEntry {
  const _VaultEntry({
    required this.path,
    required this.metadata,
    required this.teamId,
  });

  final String path;
  final CertMetadata metadata;

  /// The Apple team this entry is of, or `null` when nothing says.
  final String? teamId;
}

final class _ResolvedAppleTarget {
  const _ResolvedAppleTarget({
    required this.target,
    required this.certPath,
    required this.p12Path,
    required this.p12PassPath,
    required this.profilePath,
  });

  final AppleCertSyncTarget target;
  final String certPath;
  final String? p12Path;
  final String? p12PassPath;
  final String profilePath;
}

Future<T> _withVaultBackend<T>(
  VerbContext context,
  CertVaultSource source, {
  required bool readonly,
  required ShipHost host,
  required Future<T> Function(VaultBackend backend) body,
}) => switch (source) {
  GitCertVaultSource(:final config) => withGitVault(
    context,
    config.copyWith(readonly: readonly),
    body,
    host: host,
  ),
  BackendCertVaultSource(:final backend) => body(backend),
};

void _validateCertSyncConfig(CertSyncConfig config) {
  Never refuse(String message) =>
      throw ShipException(message, exitCode: ExitCode.invalidFile);

  final targets = config.appleTargets;
  if (targets.isEmpty && config.exportDirectory != null) {
    refuse(
      '`exportDirectory` is set and `appleTargets` is empty, so nothing would '
      'be exported; name the targets to export or remove `exportDirectory`',
    );
  }
  _validateTargets(targets);

  final teams = targets.map((target) => _teamId(target.teamId)).nonNulls;
  if (!config.readonly && teams.toSet().length > 1) {
    refuse(
      'targets name the teams ${teams.toSet().map((t) => '`$t`').join(', ')}, '
      'and one `ascApiKey` is of one team; sync each team with its own key',
    );
  }
}

final _fileNameTeam = RegExp(r'^[A-Za-z0-9]+$');

/// Refuses targets whose names cannot be file names, and targets that would
/// write over or delete one another.
void _validateTargets(List<AppleCertSyncTarget> targets) {
  Never refuse(String message) =>
      throw ShipException(message, exitCode: ExitCode.invalidFile);

  String describe(int i) =>
      'target ${i + 1} (`${targets[i].bundleId}`, '
      '`${targets[i].profileName}`)';

  for (var i = 0; i < targets.length; i++) {
    // Refuses a bundle id that is not one segment of a path.
    _profilePath(targets[i]);
    final team = _teamId(targets[i].teamId);
    if (team != null && !_fileNameTeam.hasMatch(team)) {
      refuse(
        '${describe(i)} has `teamId` `$team`; a team id is letters and digits',
      );
    }
  }

  for (var j = 1; j < targets.length; j++) {
    for (var i = 0; i < j; i++) {
      final a = targets[i];
      final b = targets[j];
      final teamA = _teamId(a.teamId);
      final teamB = _teamId(b.teamId);
      // Two spellings are two teams to the vault and one file name to a file
      // system that ignores case.
      if (a.certificateType == b.certificateType &&
          teamA != teamB &&
          teamA?.toLowerCase() == teamB?.toLowerCase()) {
        refuse(
          '${describe(i)} and ${describe(j)} name the teams `$teamA` and '
          '`$teamB`, whose certificate files would be one; write the team id '
          'the same way in both',
        );
      }
      if (a.profileType != b.profileType) {
        continue;
      }
      // Case-insensitive, as Apple's bundle ids and macOS file names are.
      if (a.bundleId.toLowerCase() == b.bundleId.toLowerCase()) {
        refuse(
          '${describe(i)} and ${describe(j)} are both the '
          '${a.profileType.apiValue} profile of one bundle id, saved to one '
          'vault path; keep one of them',
        );
      }
      if (a.profileName == b.profileName) {
        refuse(
          '${describe(i)} and ${describe(j)} share a '
          '${a.profileType.apiValue} profile name, so creating one would '
          'delete the other; give each its own `profileName`',
        );
      }
    }
  }
}

String? _teamId(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

bool _isOtherTeam(String? entryTeam, String? team) =>
    entryTeam != null && team != null && entryTeam != team;

final _teamIdPattern = RegExp(r'^[A-Z0-9]{10}$');

/// The team id Apple puts in the organizational unit of a signing
/// certificate's subject, or `null` if [der] holds none.
String? _certificateTeamId(Uint8List der) {
  try {
    final certificate = parseDerSequence(parseDer(der).value);
    if (certificate.isEmpty) {
      return null;
    }
    final fields = parseDerSequence(certificate.first.value);
    // Serial, signature algorithm, issuer and validity precede the subject,
    // after the version when there is one.
    final subject = fields.isNotEmpty && fields.first.tag == 0xa0 ? 5 : 4;
    if (fields.length <= subject) {
      return null;
    }
    for (final name in parseDerSequence(fields[subject].value)) {
      for (final attribute in parseDerSequence(name.value)) {
        final parts = parseDerSequence(attribute.value);
        if (parts.length == 2 && derElementToOid(parts.first) == '2.5.4.11') {
          final unit = utf8.decode(parts.last.value, allowMalformed: true);
          if (_teamIdPattern.hasMatch(unit)) {
            return unit;
          }
        }
      }
    }
  } on CryptoException {
    return null;
  }
  return null;
}

/// Every certificate entry, with the team its certificate names or, failing
/// that, the one recorded when it was saved.
Future<List<_VaultEntry>> _loadVaultCertificates(
  CertVault vault,
  Map<String, CertMetadata> entries,
) async {
  final result = <_VaultEntry>[];
  for (final MapEntry(key: path, value: meta) in entries.entries) {
    if (meta.kind != VaultEntryKind.appleCertificate) {
      continue;
    }
    Uint8List? der;
    try {
      der = await vault.readBytes(path);
    } on CryptoException {
      // An entry that cannot be read may be another team's; whoever needs it
      // fails when reading it.
      der = null;
    } on ShipException {
      der = null;
    }
    result.add(
      _VaultEntry(
        path: path,
        metadata: meta,
        teamId:
            (der == null ? null : _certificateTeamId(der)) ??
            _teamId(meta.teamId),
      ),
    );
  }
  return result;
}

/// Entries of [type], the furthest known expiration first, so that renewed
/// certificates take precedence over older or undated ones.
List<_VaultEntry> _certificatesOfType(
  List<_VaultEntry> entries,
  AppleCertificateType type,
) {
  final expectedPrefix = 'apple/certs/${type.apiValue.toLowerCase()}/';
  return [
    for (final entry in entries)
      if (entry.metadata.extra['certificateType'] == type.apiValue ||
          (entry.metadata.extra['certificateType'] == null &&
              entry.path.startsWith(expectedPrefix)))
        entry,
  ]..sort((a, b) {
    final aExp = a.metadata.expiresAt;
    final bExp = b.metadata.expiresAt;
    if (aExp == null && bExp == null) {
      return a.path.compareTo(b.path);
    }
    if (aExp == null) {
      return 1;
    }
    if (bExp == null) {
      return -1;
    }
    final cmp = bExp.compareTo(aExp);
    return cmp != 0 ? cmp : a.path.compareTo(b.path);
  });
}

/// What a sync without App Store Connect may take for [team] out of [ofType];
/// ambiguous when taking any would be a guess.
({List<_VaultEntry> candidates, bool ambiguous}) _readonlyCandidates(
  List<_VaultEntry> ofType,
  String? team,
) {
  if (team == null) {
    return ofType.map((entry) => entry.teamId).toSet().length > 1
        ? (candidates: const [], ambiguous: true)
        : (candidates: ofType, ambiguous: false);
  }
  final same = [
    for (final entry in ofType)
      if (entry.teamId == team) entry,
  ];
  if (same.isNotEmpty) {
    return (candidates: same, ambiguous: false);
  }
  final unknown = [
    for (final entry in ofType)
      if (entry.teamId == null) entry,
  ];
  return unknown.isNotEmpty && unknown.length < ofType.length
      ? (candidates: const [], ambiguous: true)
      : (candidates: unknown, ambiguous: false);
}

/// The certificate a sync without App Store Connect takes for [target], or why
/// it takes none; `passedOver` are the entries the target team rules out.
({_VaultEntry? certificate, String? issue, List<_VaultEntry> passedOver})
_readonlyCertificate(
  List<_VaultEntry> certEntries,
  AppleCertSyncTarget target,
) {
  final team = _teamId(target.teamId);
  final ofType = _certificatesOfType(certEntries, target.certificateType);
  final (:candidates, :ambiguous) = _readonlyCandidates(ofType, team);
  if (ambiguous) {
    final remedy = team == null
        ? 'set `teamId` on the target'
        : 'run `certsSync` with `readonly: false` to settle it against App '
              'Store Connect';
    return (
      certificate: null,
      issue:
          'cannot tell which ${target.certificateType.apiValue} certificate is '
          'of the team of `${target.bundleId}`: '
          '${ofType.map(_describeCandidate).join(', ')}; $remedy',
      passedOver: const [],
    );
  }
  final certificate = candidates.firstOrNull;
  return (
    certificate: certificate,
    issue: certificate == null
        ? 'missing ${target.certificateType.apiValue} certificate for '
              '`${target.bundleId}`'
        : null,
    passedOver: [
      if (team != null)
        for (final entry in ofType)
          if (!candidates.contains(entry)) entry,
    ],
  );
}

String _describeCandidate(_VaultEntry entry) =>
    '`${entry.path}` (team ${entry.teamId ?? 'unknown'})';

String _leftEntry(
  _VaultEntry entry,
  String? team, {
  required String unproven,
}) {
  final why = entry.teamId != null && team != null && entry.teamId != team
      ? 'it is of team `${entry.teamId}`, not `$team`'
      : unproven;
  return 'leaving `${entry.path}` in the vault: $why';
}

/// The team of a saved profile: the certificate it names says it best.
String? _profileTeam(CertMetadata profile, List<_VaultEntry> certificates) {
  final boundId = profile.extra['certificateId'];
  for (final entry in certificates) {
    if (entry.metadata.id == boundId && entry.teamId != null) {
      return entry.teamId;
    }
  }
  return _teamId(profile.teamId);
}

String _profilePath(AppleCertSyncTarget target) => CertVault.appleProfilePath(
  target.profileType.apiValue.toLowerCase(),
  target.bundleId,
  extension: target.profileType.fileExtension,
);

_VaultEntry? _findVaultProfile(
  Map<String, CertMetadata> entries,
  AppleCertSyncTarget target, {
  required bool Function(CertMetadata profile) isForeign,
}) {
  _VaultEntry found(String path, CertMetadata meta) =>
      _VaultEntry(path: path, metadata: meta, teamId: _teamId(meta.teamId));

  final expectedPath = _profilePath(target);
  if (entries[expectedPath] case final direct? when !isForeign(direct)) {
    return found(expectedPath, direct);
  }
  for (final MapEntry(key: path, value: meta) in entries.entries) {
    if (meta.kind == VaultEntryKind.appleProfile &&
        meta.identifier == target.bundleId &&
        meta.extra['profileType'] == target.profileType.apiValue &&
        !isForeign(meta)) {
      return found(path, meta);
    }
  }
  return null;
}

bool _isExpired(DateTime? expiresAt, DateTime now) =>
    expiresAt != null && !expiresAt.toUtc().isAfter(now);

bool _isExpiringSoon(DateTime? expiresAt, DateTime now, Duration warnBefore) {
  if (expiresAt == null) {
    return false;
  }
  final remaining = expiresAt.toUtc().difference(now);
  return remaining > Duration.zero && remaining <= warnBefore;
}

(CertHealthStatus, Duration?) _evaluateExpiry(
  DateTime? expiresAt,
  DateTime now,
  Duration warnBefore,
) {
  if (expiresAt == null) {
    return (CertHealthStatus.valid, null);
  }
  final remaining = expiresAt.toUtc().difference(now);
  if (remaining <= Duration.zero) {
    return (CertHealthStatus.expired, remaining);
  }
  if (remaining <= warnBefore) {
    return (CertHealthStatus.expiringSoon, remaining);
  }
  return (CertHealthStatus.valid, remaining);
}

int _auditSeverity(CertHealthStatus status) => switch (status) {
  CertHealthStatus.expired => 0,
  CertHealthStatus.invalid => 1,
  CertHealthStatus.expiringSoon => 2,
  CertHealthStatus.valid => 3,
};

Directory _resolveSafeExportDir(
  VerbContext context,
  String rawPath, {
  required ShipHost host,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw const ShipException(
      'exportDirectory must be a non-empty valid path',
      exitCode: ExitCode.invalidFile,
    );
  }
  final rootNorm = p.normalize(p.absolute(context.root));
  final tempNorm = p.normalize(p.absolute(Directory.systemTemp.path));
  final rawRunnerTemp = host.envValue('RUNNER_TEMP', env: context.env)?.trim();
  String? runnerTempNorm;
  if (rawRunnerTemp != null &&
      rawRunnerTemp.isNotEmpty &&
      !rawRunnerTemp.contains('\x00') &&
      !rawRunnerTemp.contains('\r') &&
      !rawRunnerTemp.contains('\n') &&
      p.isAbsolute(rawRunnerTemp)) {
    final normalized = p.normalize(rawRunnerTemp);
    if (p.dirname(normalized) != normalized) {
      runnerTempNorm = normalized;
    }
  }
  final resolved = p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(rootNorm, trimmed));

  final inRoot = _isSameOrWithin(rootNorm, resolved);
  final inTemp = _isSameOrWithin(tempNorm, resolved);
  final inRunnerTemp =
      runnerTempNorm != null && _isSameOrWithin(runnerTempNorm, resolved);
  if (!inRoot && !inTemp && !inRunnerTemp) {
    throw ShipException(
      'refusing exportDirectory `$rawPath` outside repository root, system '
      'scratch directory, and RUNNER_TEMP',
      exitCode: ExitCode.invalidFile,
    );
  }
  final realResolved = resolveRealWithAncestors(resolved);
  for (final path in [resolved, realResolved]) {
    if (p.split(path).any((s) => s.toLowerCase() == '.git')) {
      throw ShipException(
        'refusing exportDirectory `$rawPath` inside `.git`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  final matchingBase = [
    if (inRoot) rootNorm,
    if (inTemp) tempNorm,
    if (runnerTempNorm != null && inRunnerTemp) runnerTempNorm,
  ].first;
  // The walk ends at the first ancestor that is the base on disk, however it is
  // spelled: links that lead to the base are the machine's, not the export's.
  final realBase = resolveRealWithAncestors(matchingBase);
  var cursor = resolved;
  while (!p.equals(resolveRealWithAncestors(cursor), realBase)) {
    if (FileSystemEntity.isLinkSync(cursor)) {
      throw ShipException(
        'refusing exportDirectory `$rawPath` pointing to a symbolic link',
        exitCode: ExitCode.invalidFile,
      );
    }
    final parent = p.dirname(cursor);
    if (parent == cursor) {
      break;
    }
    cursor = parent;
  }
  return Directory(resolved);
}

File _resolveSafeInputFile(VerbContext context, String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw const ShipException(
      'devicesFile path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  final rootNorm = p.normalize(p.absolute(context.root));
  final tempNorm = p.normalize(p.absolute(Directory.systemTemp.path));
  final resolved = p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(rootNorm, trimmed));
  if (!_isSameOrWithin(rootNorm, resolved) &&
      !_isSameOrWithin(tempNorm, resolved)) {
    throw ShipException(
      'refusing devicesFile `$rawPath` outside repository root and temp '
      'directory',
      exitCode: ExitCode.invalidFile,
    );
  }
  return File(resolved);
}

bool _isSameOrWithin(String base, String candidate) {
  final realBase = resolveRealWithAncestors(base);
  final resolvedCandidate = resolveRealWithAncestors(candidate);
  return p.equals(realBase, resolvedCandidate) ||
      p.isWithin(realBase, resolvedCandidate);
}

Future<void> _deleteStaleCertificateEntry(
  CertVault vault,
  _VaultEntry stale,
) async {
  await vault.deleteEntry(stale.path);
  if (stale.metadata.extra['keyPath'] case final keyPath?
      when keyPath.isNotEmpty) {
    await vault.deleteEntry(keyPath, includeMetadata: false);
  }
  if (stale.metadata.extra['p12PassPath'] case final p12PassPath?
      when p12PassPath.isNotEmpty) {
    await vault.deleteEntry(p12PassPath, includeMetadata: false);
  }
  if (stale.metadata.extra['p12Path'] case final p12Path?
      when p12Path.isNotEmpty) {
    await vault.deleteEntry(p12Path, includeMetadata: false);
    await vault.deleteEntry('$p12Path.pass', includeMetadata: false);
  }
}

Future<void> _exportResolvedTargets(
  VerbContext context,
  CertVault vault,
  List<_ResolvedAppleTarget> targets,
  Directory exportDir, {
  required ShipHost host,
}) async {
  exportDir.createSync(recursive: true);
  // By name, not by vault path: one certificate has two names when one target
  // names its team and another does not.
  final exported = <String>{};

  for (final item in targets) {
    final files = item.target.exportedFiles(exportDir.path);
    if (exported.add(files.certificate)) {
      final certBytes = await vault.readBytes(item.certPath);
      if (certBytes != null) {
        await _writeExportFile(
          context,
          exportDir,
          p.basename(files.certificate),
          certBytes,
          secret: false,
          host: host,
        );
      }
      final p12Bytes = switch (item.p12Path) {
        final path? => await vault.readBytes(path),
        null => null,
      };
      final p12PassBytes = switch (item.p12PassPath) {
        final path? => await vault.readBytes(path),
        null => null,
      };
      if (p12PassBytes != null && p12PassBytes.isNotEmpty) {
        emitCiMask(
          context,
          utf8.decode(p12PassBytes, allowMalformed: true),
          host: host,
        );
      }
      for (final (path, bytes) in [
        (files.certificateP12, p12Bytes),
        (files.certificateP12Password, p12PassBytes),
      ]) {
        if (bytes == null || bytes.isEmpty) {
          // A file an earlier run left under this name belongs to another
          // certificate or password, and a build would pair it with this one.
          _removeExportFile(exportDir, p.basename(path));
        } else {
          await _writeExportFile(
            context,
            exportDir,
            p.basename(path),
            bytes,
            secret: true,
            host: host,
          );
        }
      }
    }

    final profileBytes = await vault.readBytes(item.profilePath);
    if (profileBytes != null) {
      await _writeExportFile(
        context,
        exportDir,
        p.basename(files.provisioningProfile),
        profileBytes,
        secret: false,
        host: host,
      );
    }
  }
}

void _removeExportFile(Directory exportDir, String fileName) {
  final target = File(p.join(exportDir.path, fileName));
  if (FileSystemEntity.isLinkSync(target.path)) {
    throw ShipException(
      'refusing to remove symbolic link `$fileName` from the export directory',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (target.existsSync()) {
    target.deleteSync();
  }
}

Future<void> _writeExportFile(
  VerbContext context,
  Directory exportDir,
  String fileName,
  Uint8List bytes, {
  required bool secret,
  required ShipHost host,
}) async {
  final target = File(p.join(exportDir.path, fileName));
  if (FileSystemEntity.isLinkSync(target.path)) {
    throw ShipException(
      'refusing to export over symbolic link `$fileName`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (target.existsSync()) {
    target.deleteSync();
  }
  target.createSync(exclusive: true);
  if (secret && host.isPosix) {
    final code = await setFileMode(context, '0600', target);
    if (code != ExitCode.success) {
      try {
        target.deleteSync();
      } on FileSystemException {
        // Best-effort cleanup.
      }
      throw ShipException(
        '`chmod 0600` failed for exported file `$fileName` (exit $code)',
        exitCode: code == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }
  }
  target.writeAsBytesSync(bytes, flush: true);
}

bool _isDevicesHeader(String col0, String col1) {
  final c0 = col0.toLowerCase();
  final c1 = col1.toLowerCase();
  return (c0 == 'device id' || c0 == 'udid' || c0 == 'id') &&
      (c1 == 'device name' || c1 == 'name');
}

AppleDevicePlatform _parseDevicePlatform(String raw, int lineNumber) {
  final normalized = raw.trim().toUpperCase().replaceAll('-', '_');
  return switch (normalized) {
    'IOS' => AppleDevicePlatform.ios,
    'MACOS' || 'MAC_OS' || 'MAC' => AppleDevicePlatform.macOs,
    _ => throw FormatException(
      'devices file line $lineNumber has unknown platform `$raw` '
      '(expected `ios` or `macos`)',
    ),
  };
}

List<String> _parseCsvLine(String line, {required int lineNumber}) {
  final fields = <String>[];
  final current = StringBuffer();
  var inQuotes = false;
  var closedQuote = false;

  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          current.write('"');
          i++;
        } else {
          inQuotes = false;
          closedQuote = true;
        }
      } else {
        current.write(ch);
      }
    } else if (closedQuote) {
      if (ch == ',') {
        fields.add(current.toString().trim());
        current.clear();
        closedQuote = false;
      } else if (ch == ' ' || ch == '\t') {
        // Optional whitespace after closing quote before comma or end of line.
      } else {
        throw FormatException(
          'devices file line $lineNumber has unexpected trailing characters '
          'after closing CSV quote',
        );
      }
    } else if (ch == '"') {
      if (current.toString().trim().isNotEmpty) {
        throw FormatException(
          'devices file line $lineNumber has unexpected quote inside unquoted '
          'CSV field',
        );
      }
      current.clear();
      inQuotes = true;
    } else if (ch == ',') {
      fields.add(current.toString().trim());
      current.clear();
    } else {
      current.write(ch);
    }
  }

  if (inQuotes) {
    throw FormatException(
      'devices file line $lineNumber has unterminated quoted CSV field',
    );
  }
  fields.add(current.toString().trim());
  return fields;
}
