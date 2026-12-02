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

import 'apple_provisioning.dart';
import 'asc_auth.dart';
import 'cert_vault.dart';
import 'crypto.dart';
import 'http_transport.dart';
import 'platform.dart';
import 'secret.dart';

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

  /// Optional Apple Developer Team ID recorded in [CertMetadata.teamId].
  final String? teamId;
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
    this.cipher,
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
    this.cipher,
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
    this.cipher,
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
  /// exported.
  final String? exportDirectory;

  /// Optional explicit password used when exporting newly created `.p12`
  /// bundles. When omitted, a fresh password is generated via
  /// [generateSecurePassword] and stored encrypted alongside the `.p12` entry.
  final SecretSource? p12ExportPassword;

  /// Optional custom [VaultCipher] (defaults to [Aes256GcmCipher]).
  final VaultCipher? cipher;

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
    this.platform,
    this.cipher,
    this.fastlaneCompatCipher,
  });

  /// Convenience constructor backed by a [GitVaultConfig].
  CertCheckConfig.git({
    required GitVaultConfig gitVault,
    required this.passphrase,
    this.warnBeforeExpiry = const Duration(days: 30),
    this.ascApiKey,
    this.platform,
    this.cipher,
    this.fastlaneCompatCipher,
  }) : vault = GitCertVaultSource(gitVault);

  /// Convenience constructor backed by an explicit [VaultBackend].
  CertCheckConfig.backend({
    required VaultBackend backend,
    required this.passphrase,
    this.warnBeforeExpiry = const Duration(days: 30),
    this.ascApiKey,
    this.platform,
    this.cipher,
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
  final AscApiKey? ascApiKey;

  /// Optional platform filter (`apple`, `android`, or `windows`).
  final VaultPlatform? platform;

  /// Optional custom [VaultCipher] (defaults to [Aes256GcmCipher]).
  final VaultCipher? cipher;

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

  var mutatedRemoteAsc = false;
  var vaultCommitted = false;

  try {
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
        : _resolveSafeExportDir(context, config.exportDirectory!);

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
          cipher: config.cipher,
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

        final resolvedKey = await resolveAscApiKey(
          context,
          config.ascApiKey!,
          host: effectiveHost,
        );

        final ownedHttp = transport == null ? DartIoShipHttpClient() : null;
        try {
          final ascClient = AscApiClient(
            key: resolvedKey,
            transport: transport ?? ownedHttp!.send,
            signer: jwtSigner,
            baseUri: ascBaseUri,
            now: clock,
          );
          final provisioning = AppleProvisioningClient(ascClient);

          final result = await _syncMutableApple(
            context,
            vault,
            provisioning,
            config,
            currentTime: currentTime,
            host: effectiveHost,
            onRemoteAscMutated: () => mutatedRemoteAsc = true,
          );

          if (result.mutatedVault) {
            await vault.backend.commitAndPush(config.commitMessage);
            vaultCommitted = true;
            context.log(
              'committed and pushed updated certificates/profiles to vault',
            );
          } else {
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
        } finally {
          ownedHttp?.close();
        }
      },
    );
  } on ShipException catch (error) {
    context.log('certsSync error: ${error.message}');
    if (error.exitCode == ExitCode.missingTool) {
      return ExitCode.missingTool;
    }
    if (vaultCommitted || mutatedRemoteAsc) {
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
    return (vaultCommitted || mutatedRemoteAsc)
        ? ExitCode.continuationFailed
        : ExitCode.invalidFile;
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

  for (final target in config.appleTargets) {
    if (context.isInterrupted) {
      context.log('readonly certificate sync interrupted');
      return ExitCode.taskFailed;
    }

    final certMatch = _findVaultCertificate(appleMeta, target.certificateType);
    if (certMatch == null) {
      issues.add(
        'missing ${target.certificateType.apiValue} certificate for '
        '`${target.bundleId}`',
      );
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

    final profileMatch = _findVaultProfile(appleMeta, target);
    if (profileMatch == null) {
      issues.add(
        'missing ${target.profileType.apiValue} profile for '
        '`${target.bundleId}` (`${target.profileName}`)',
      );
    } else {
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
      resolvedTargets.add(
        _ResolvedAppleTarget(
          target: target,
          certPath: certMatch.path,
          p12Path: certMatch.metadata.extra['p12Path'],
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
}) async {
  final appleMeta = await vault.listMetadata(platform: VaultPlatform.apple);
  final liveCertsByType = <AppleCertificateType, List<AscCertificate>>{};
  final liveProfilesByType = <AppleProfileType, List<AscProfile>>{};
  final liveDevicesByPlatform = <AppleDevicePlatform, List<AscDevice>>{};
  final activeCertByType = <AppleCertificateType, _VaultEntry>{};
  final resolvedTargets = <_ResolvedAppleTarget>[];
  var mutatedVault = false;

  for (final target in config.appleTargets) {
    if (context.isInterrupted) {
      throw const ShipException('certificate sync interrupted');
    }

    // 1. Ensure a healthy certificate exists in both the vault and ASC.
    var activeCert = activeCertByType[target.certificateType];
    if (activeCert == null) {
      final liveCerts = liveCertsByType[target.certificateType] ??=
          await provisioning.listCertificates(
            context,
            type: target.certificateType,
          );
      final liveCertIds = {for (final cert in liveCerts) cert.id};

      final existingVaultCert = _findVaultCertificate(
        appleMeta,
        target.certificateType,
      );
      if (existingVaultCert != null &&
          liveCertIds.contains(existingVaultCert.metadata.id) &&
          !_isExpired(existingVaultCert.metadata.expiresAt, currentTime)) {
        final certBytes = await vault.readBytes(existingVaultCert.path);
        final keyPath = existingVaultCert.metadata.extra['keyPath'];
        final p12Path = existingVaultCert.metadata.extra['p12Path'];
        final keyBytes = keyPath == null
            ? null
            : await vault.readBytes(keyPath);
        final p12Bytes = p12Path == null
            ? null
            : await vault.readBytes(p12Path);
        final hasKey =
            keyPath == null || (keyBytes != null && keyBytes.isNotEmpty);
        final hasP12 =
            p12Path == null || (p12Bytes != null && p12Bytes.isNotEmpty);
        if (certBytes != null && certBytes.isNotEmpty && hasKey && hasP12) {
          activeCert = existingVaultCert;
          context.log(
            'reusing valid ${target.certificateType.apiValue} certificate '
            '`${existingVaultCert.metadata.id}`',
          );
        }
      }

      if (activeCert == null) {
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
          host: host,
          onRemoteAscMutated: onRemoteAscMutated,
        );
        if (existingVaultCert != null &&
            existingVaultCert.path != activeCert.path) {
          await _deleteStaleCertificateEntry(vault, existingVaultCert);
          appleMeta.remove(existingVaultCert.path);
        }
        appleMeta[activeCert.path] = activeCert.metadata;
        mutatedVault = true;
      }
      activeCertByType[target.certificateType] = activeCert;
    }

    // 2. Ensure a healthy, ACTIVE provisioning profile bound to activeCert.
    final liveProfiles = liveProfilesByType[target.profileType] ??=
        await provisioning.listProfiles(
          context,
          profileType: target.profileType,
        );
    final liveProfilesById = {
      for (final profile in liveProfiles) profile.id: profile,
    };

    var activeProfile = _findVaultProfile(appleMeta, target);
    var profileHealthy = false;
    if (activeProfile != null) {
      final liveMatch = liveProfilesById[activeProfile.metadata.id];
      final boundCertId = activeProfile.metadata.extra['certificateId'];
      final profileBytes = await vault.readBytes(activeProfile.path);
      if (liveMatch != null &&
          liveMatch.isActive &&
          boundCertId == activeCert.metadata.id &&
          profileBytes != null &&
          profileBytes.isNotEmpty &&
          !_isExpired(activeProfile.metadata.expiresAt, currentTime) &&
          !_isExpired(liveMatch.expirationDate, currentTime)) {
        profileHealthy = true;
        context.log(
          'reusing active ${target.profileType.apiValue} profile '
          '`${activeProfile.metadata.displayName}`',
        );
      }
    }

    if (!profileHealthy) {
      context.log(
        'creating/repairing ${target.profileType.apiValue} profile '
        '`${target.profileName}` for `${target.bundleId}`',
      );
      final bundle = await provisioning.requireBundleId(
        context,
        target.bundleId,
      );

      // Remove any existing ASC profile with the exact same name & type so
      // recreation succeeds without name collisions.
      for (final existing in liveProfiles) {
        if (existing.name == target.profileName &&
            existing.profileType == target.profileType) {
          await provisioning.deleteProfile(context, existing.id);
          onRemoteAscMutated();
        }
      }

      var deviceIds = const <String>[];
      if (target.profileType.requiresDevices) {
        final platform = target.profileType.devicePlatform;
        final devices = liveDevicesByPlatform[platform] ??= await provisioning
            .listDevices(
              context,
              platform: platform,
            );
        deviceIds = [
          for (final device in devices)
            if (device.isEnabled) device.id,
        ];
      }

      final createdProfile = await provisioning.createProfile(
        context,
        name: target.profileName,
        profileType: target.profileType,
        bundleIdId: bundle.id,
        certificateIds: [activeCert.metadata.id],
        deviceIds: deviceIds,
      );
      onRemoteAscMutated();

      final profileBytes = createdProfile.profileBytes;
      if (profileBytes == null || profileBytes.isEmpty) {
        throw ShipException(
          'App Store Connect returned empty profileContent for created profile '
          '`${createdProfile.id}`',
        );
      }

      final profilePath = CertVault.appleProfilePath(
        target.profileType.apiValue.toLowerCase(),
        target.bundleId,
        extension: target.profileType.fileExtension,
      );
      final profileMeta = CertMetadata(
        id: createdProfile.id,
        platform: VaultPlatform.apple,
        kind: VaultEntryKind.appleProfile,
        identifier: target.bundleId,
        displayName: createdProfile.name,
        sha256Fingerprint: crypto.sha256.convert(profileBytes).toString(),
        expiresAt: createdProfile.expirationDate,
        teamId: target.teamId,
        extra: {
          'profileType': target.profileType.apiValue,
          'profileState': createdProfile.profileState,
          'uuid': createdProfile.uuid,
          'certificateId': activeCert.metadata.id,
        },
      );
      await vault.writeBytes(profilePath, profileBytes);
      await vault.writeMetadata(profilePath, profileMeta);
      if (activeProfile != null && activeProfile.path != profilePath) {
        await vault.deleteEntry(activeProfile.path);
        appleMeta.remove(activeProfile.path);
      }
      activeProfile = _VaultEntry(path: profilePath, metadata: profileMeta);
      appleMeta[profilePath] = profileMeta;
      mutatedVault = true;
    }

    resolvedTargets.add(
      _ResolvedAppleTarget(
        target: target,
        certPath: activeCert.path,
        p12Path: activeCert.metadata.extra['p12Path'],
        profilePath: activeProfile!.path,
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
  required ShipHost host,
  required void Function() onRemoteAscMutated,
}) => context.withScratchDir((scratchDir) async {
  final csrResult = await generateRsaCsr(
    context,
    scratchDir,
    commonName:
        target.commonName ?? 'xtask_ship ${target.certificateType.apiValue}',
    email: target.email,
    host: host,
  );

  final createdCert = await provisioning.createCertificate(
    context,
    type: target.certificateType,
    csrPem: csrResult.csrPem,
  );
  onRemoteAscMutated();

  final certDer = createdCert.certificateBytes;
  if (certDer == null || certDer.isEmpty) {
    throw ShipException(
      'App Store Connect returned empty certificateContent for created '
      'certificate `${createdCert.id}`',
    );
  }

  final generatedP12Password = p12ExportPassword == null;
  final p12Password = generatedP12Password
      ? generateSecurePassword()
      : await resolveSecretString(context, p12ExportPassword, host: host);
  emitCiMask(context, p12Password, host: host);

  final p12Bytes = await buildPkcs12(
    context,
    scratchDir,
    certificateDer: certDer,
    privateKeyPem: csrResult.privateKeyPem,
    exportPassword: p12Password,
    friendlyName: createdCert.name,
    host: host,
  );

  final typeKey = target.certificateType.apiValue.toLowerCase();
  final certPath = CertVault.appleCertPath(typeKey, createdCert.id);
  final keyPath = CertVault.appleKeyPath(typeKey, createdCert.id);
  final p12Path = CertVault.appleP12Path(typeKey, createdCert.id);

  await vault.writeBytes(certPath, certDer);
  await vault.writeBytes(
    keyPath,
    Uint8List.fromList(utf8.encode(csrResult.privateKeyPem)),
  );
  await vault.writeBytes(p12Path, p12Bytes);
  if (generatedP12Password) {
    await vault.writeBytes(
      '$p12Path.pass',
      Uint8List.fromList(utf8.encode(p12Password)),
    );
  }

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
    teamId: target.teamId,
    extra: {
      'certificateType': target.certificateType.apiValue,
      'keyPath': keyPath,
      'p12Path': p12Path,
    },
  );
  await vault.writeMetadata(certPath, metadata);
  return _VaultEntry(path: certPath, metadata: metadata);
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
    final passphrase = await resolveSecretString(
      context,
      config.passphrase,
      host: effectiveHost,
    );
    emitCiMask(context, passphrase, host: effectiveHost);

    final vaultFindings = await _withVaultBackend(
      context,
      config.vault,
      readonly: true,
      host: effectiveHost,
      body: (backend) async {
        final vault = CertVault(
          backend: backend,
          passphrase: passphrase,
          cipher: config.cipher,
          fastlaneCompatCipher: config.fastlaneCompatCipher,
        );
        final report = await vault.auditExpirations(
          warnBefore: config.warnBeforeExpiry,
          now: clock,
          platform: config.platform,
        );
        return report.findings;
      },
    );

    final allFindings = <CertAuditFinding>[...vaultFindings];

    if (config.ascApiKey case final apiKey?
        when config.platform == null ||
            config.platform == VaultPlatform.apple) {
      final resolvedKey = await resolveAscApiKey(
        context,
        apiKey,
        host: effectiveHost,
      );
      final ownedHttp = transport == null ? DartIoShipHttpClient() : null;
      try {
        final ascClient = AscApiClient(
          key: resolvedKey,
          transport: transport ?? ownedHttp!.send,
          signer: jwtSigner,
          baseUri: ascBaseUri,
          now: clock,
        );
        final provisioning = AppleProvisioningClient(ascClient);
        final currentTime = clock().toUtc();

        final liveCerts = await provisioning.listCertificates(context);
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
                identifier: cert.certificateType.apiValue,
                displayName: cert.name,
                serialNumber: cert.serialNumber.isEmpty
                    ? null
                    : cert.serialNumber,
                expiresAt: cert.expirationDate,
                extra: {'certificateType': cert.certificateType.apiValue},
              ),
              status: status,
              remaining: remaining,
            ),
          );
        }

        final liveProfiles = await provisioning.listProfiles(context);
        for (final profile in liveProfiles) {
          final (expiryStatus, remaining) = _evaluateExpiry(
            profile.expirationDate,
            currentTime,
            config.warnBeforeExpiry,
          );
          final status = !profile.isActive
              ? CertHealthStatus.expired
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
                  'profileType': profile.profileType.apiValue,
                  'profileState': profile.profileState,
                  'uuid': profile.uuid,
                },
              ),
              status: status,
              remaining: remaining,
            ),
          );
        }
      } finally {
        ownedHttp?.close();
      }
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
      '${report.expired.length} expired',
    );
    return report.hasIssues ? ExitCode.taskFailed : ExitCode.success;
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
}) async {
  if (context.isInterrupted) {
    context.log('device registration interrupted before starting');
    return ExitCode.taskFailed;
  }

  final effectiveHost = host ?? ShipHost.current();
  var registeredCount = 0;

  try {
    final entries = <AppleDeviceEntry>[...config.devices];
    final filePath =
        config.devicesFile ??
        (entries.isEmpty && context.args.length == 1
            ? context.args.first
            : null);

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

    final resolvedKey = await resolveAscApiKey(
      context,
      config.ascApiKey,
      host: effectiveHost,
    );

    final ownedHttp = transport == null ? DartIoShipHttpClient() : null;
    try {
      final ascClient = AscApiClient(
        key: resolvedKey,
        transport: transport ?? ownedHttp!.send,
        signer: jwtSigner,
        baseUri: ascBaseUri,
        now: now,
      );
      final provisioning = AppleProvisioningClient(ascClient);

      final existing = await provisioning.listDevices(context);
      final knownUdids = <String>{
        for (final device in existing) device.udid.trim().toLowerCase(),
      };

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
          context.log(
            'skipping already-registered device `${entry.name}` '
            '(${entry.udid})',
          );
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
          '${created.platform.apiValue})',
        );
      }

      context.log(
        'Apple devices summary: $registeredCount registered, '
        '$skippedCount already present (${entries.length} total)',
      );
      return ExitCode.success;
    } finally {
      ownedHttp?.close();
    }
  } on ShipException catch (error) {
    context.log('appleDevicesRegister error: ${error.message}');
    if (error.exitCode == ExitCode.missingTool) {
      return ExitCode.missingTool;
    }
    return registeredCount > 0 ? ExitCode.continuationFailed : error.exitCode;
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
  const _VaultEntry({required this.path, required this.metadata});

  final String path;
  final CertMetadata metadata;
}

final class _ResolvedAppleTarget {
  const _ResolvedAppleTarget({
    required this.target,
    required this.certPath,
    required this.p12Path,
    required this.profilePath,
  });

  final AppleCertSyncTarget target;
  final String certPath;
  final String? p12Path;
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

_VaultEntry? _findVaultCertificate(
  Map<String, CertMetadata> entries,
  AppleCertificateType type,
) {
  final expectedPrefix = 'apple/certs/${type.apiValue.toLowerCase()}/';
  final candidates = <_VaultEntry>[];
  for (final MapEntry(key: path, value: meta) in entries.entries) {
    if (meta.kind != VaultEntryKind.appleCertificate) {
      continue;
    }
    final metaType = meta.extra['certificateType'];
    if (metaType == type.apiValue ||
        (metaType == null && path.startsWith(expectedPrefix))) {
      candidates.add(_VaultEntry(path: path, metadata: meta));
    }
  }
  if (candidates.isEmpty) {
    return null;
  }
  // Prefer the entry with the furthest expiration date so renewed certificates
  // naturally take precedence over older entries.
  candidates.sort((a, b) {
    final aExp = a.metadata.expiresAt;
    final bExp = b.metadata.expiresAt;
    if (aExp == null && bExp == null) {
      return a.path.compareTo(b.path);
    }
    if (aExp == null) {
      return -1;
    }
    if (bExp == null) {
      return 1;
    }
    return bExp.compareTo(aExp);
  });
  return candidates.first;
}

_VaultEntry? _findVaultProfile(
  Map<String, CertMetadata> entries,
  AppleCertSyncTarget target,
) {
  final expectedPath = CertVault.appleProfilePath(
    target.profileType.apiValue.toLowerCase(),
    target.bundleId,
    extension: target.profileType.fileExtension,
  );
  if (entries[expectedPath] case final direct?) {
    return _VaultEntry(path: expectedPath, metadata: direct);
  }
  for (final MapEntry(key: path, value: meta) in entries.entries) {
    if (meta.kind != VaultEntryKind.appleProfile) {
      continue;
    }
    if (meta.identifier == target.bundleId &&
        meta.extra['profileType'] == target.profileType.apiValue) {
      return _VaultEntry(path: path, metadata: meta);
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
  CertHealthStatus.expiringSoon => 1,
  CertHealthStatus.valid => 2,
};

Directory _resolveSafeExportDir(VerbContext context, String rawPath) {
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
  final resolved = p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(rootNorm, trimmed));

  final inRoot = _isSameOrWithin(rootNorm, resolved);
  final inTemp = _isSameOrWithin(tempNorm, resolved);
  if (!inRoot && !inTemp) {
    throw ShipException(
      'refusing exportDirectory `$rawPath` outside repository root and system '
      'scratch directory',
      exitCode: ExitCode.invalidFile,
    );
  }
  final segments = p.split(resolved);
  if (segments.any((s) => s.toLowerCase() == '.git')) {
    throw ShipException(
      'refusing exportDirectory `$rawPath` inside `.git`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (FileSystemEntity.isLinkSync(resolved)) {
    throw ShipException(
      'refusing exportDirectory `$rawPath` pointing to a symbolic link',
      exitCode: ExitCode.invalidFile,
    );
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
  final realBase = _tryRealPath(base) ?? p.normalize(p.absolute(base));
  final resolvedCandidate = _resolveRealWithAncestors(candidate);
  return p.equals(realBase, resolvedCandidate) ||
      p.isWithin(realBase, resolvedCandidate);
}

String _resolveRealWithAncestors(String path) {
  final normalized = p.normalize(p.absolute(path));
  final direct = _tryRealPath(normalized);
  if (direct != null) {
    return direct;
  }
  final trailing = <String>[];
  var cursor = normalized;
  while (true) {
    final parent = p.dirname(cursor);
    if (parent == cursor) {
      return normalized;
    }
    trailing.add(p.basename(cursor));
    cursor = parent;
    final parentReal = _tryRealPath(cursor);
    if (parentReal != null) {
      return p.normalize(p.joinAll([parentReal, ...trailing.reversed]));
    }
  }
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
  if (stale.metadata.extra['p12Path'] case final p12Path?
      when p12Path.isNotEmpty) {
    await vault.deleteEntry(p12Path, includeMetadata: false);
    await vault.deleteEntry('$p12Path.pass', includeMetadata: false);
  }
}

String? _tryRealPath(String path) {
  try {
    return Directory(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    try {
      return File(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return null;
    }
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
  final exportedCertPaths = <String>{};

  for (final item in targets) {
    if (exportedCertPaths.add(item.certPath)) {
      final certBytes = await vault.readBytes(item.certPath);
      if (certBytes != null) {
        await _writeExportFile(
          context,
          exportDir,
          p.basename(item.certPath),
          certBytes,
          secret: false,
          host: host,
        );
      }
      if (item.p12Path case final p12Path?) {
        final p12Bytes = await vault.readBytes(p12Path);
        if (p12Bytes != null) {
          await _writeExportFile(
            context,
            exportDir,
            p.basename(p12Path),
            p12Bytes,
            secret: true,
            host: host,
          );
        }
      }
    }

    final profileBytes = await vault.readBytes(item.profilePath);
    if (profileBytes != null) {
      final profileTypePrefix = item.target.profileType.apiValue.toLowerCase();
      final exportName = '${profileTypePrefix}_${p.basename(item.profilePath)}';
      await _writeExportFile(
        context,
        exportDir,
        exportName,
        profileBytes,
        secret: false,
        host: host,
      );
    }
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
    final code = await context.run(['chmod', '0600', target.path]);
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

  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          current.write('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        current.write(ch);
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
