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
    this.appleTargets = const [],
    this.auditWholeTeam = false,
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
    this.appleTargets = const [],
    this.auditWholeTeam = false,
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
    this.appleTargets = const [],
    this.auditWholeTeam = false,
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

  // Created ASC resources not yet revoked. A revoked certificate leaves
  // nothing behind, so it must not turn the exit code into 4.
  var ascMutations = 0;
  bool mutatedRemoteAsc() => ascMutations > 0;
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
  final resolvedTargets = <_ResolvedAppleTarget>[];
  var mutatedVault = false;

  // Phase 1 (read-only pre-flight): inspect vault + live ASC state and resolve
  // every Bundle ID and required device list BEFORE creating any ASC
  // certificate or deleting any ASC profile.
  final healthyProfileByIndex = <int, _VaultEntry>{};
  final targetsNeedingProfile = <AppleCertSyncTarget>[];

  for (var i = 0; i < config.appleTargets.length; i++) {
    if (context.isInterrupted) {
      throw const ShipException('certificate sync interrupted');
    }
    final target = config.appleTargets[i];

    if (!reusableCertByType.containsKey(target.certificateType)) {
      final liveCerts = liveCertsByType[target.certificateType] ??=
          await provisioning.listCertificates(
            context,
            type: target.certificateType,
          );
      final liveCertById = {for (final cert in liveCerts) cert.id: cert};
      final existingVaultCert = _findVaultCertificate(
        appleMeta,
        target.certificateType,
      );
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
    final existingProfile = _findVaultProfile(appleMeta, target);
    var profileHealthy = false;
    if (reusableCert != null && existingProfile != null) {
      final liveMatch = liveProfilesById[existingProfile.metadata.id];
      final boundCertId = existingProfile.metadata.extra['certificateId'];
      final profileBytes = await vault.readBytes(existingProfile.path);
      if (liveMatch != null &&
          liveMatch.isActive &&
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
        final staleVaultCerts = _findAllVaultCertificates(
          appleMeta,
          target.certificateType,
        );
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
          onRemoteAscReverted: onRemoteAscReverted,
          persist: (entry) async {
            for (final stale in staleVaultCerts) {
              if (stale.path != entry.path) {
                await _deleteStaleCertificateEntry(vault, stale);
                appleMeta.remove(stale.path);
              }
            }
            await pushVault('certificate `${entry.metadata.id}`');
          },
        );
        appleMeta[activeCert.path] = activeCert.metadata;
        mutatedVault = true;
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
      final staleProfile = _findVaultProfile(appleMeta, target);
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
      try {
        if (profileBytes == null || profileBytes.isEmpty) {
          throw ShipException(
            'App Store Connect returned empty profileContent for created '
            'profile `${createdProfile.id}`',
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
        if (staleProfile != null && staleProfile.path != profilePath) {
          await vault.deleteEntry(staleProfile.path);
          appleMeta.remove(staleProfile.path);
        }
        activeProfile = _VaultEntry(path: profilePath, metadata: profileMeta);
        appleMeta[profilePath] = profileMeta;
        mutatedVault = true;
        await pushVault('profile `${createdProfile.id}`');
      } on Object catch (error) {
        final reason = error is ShipException ? error.message : '$error';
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
        'p12PassPath': ?p12PassPath,
      },
    );
    await vault.writeMetadata(certPath, metadata);
    final entry = _VaultEntry(path: certPath, metadata: metadata);
    await persist(entry);
    return entry;
  } on Object catch (error) {
    final reason = redactSecrets(
      error is ShipException ? error.message : '$error',
      secretsToRedact,
    );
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
      '${report.expired.length} expired, '
      '${report.invalid.length} invalid',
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
      final existingByUdid = <String, AscDevice>{
        for (final device in existing) device.udid.trim().toLowerCase(): device,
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
              'with status `${existingDevice.status}` and will not be included '
              'in provisioning profiles until re-enabled',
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
    } finally {
      ownedHttp?.close();
    }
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
  const _VaultEntry({required this.path, required this.metadata});

  final String path;
  final CertMetadata metadata;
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

List<_VaultEntry> _findAllVaultCertificates(
  Map<String, CertMetadata> entries,
  AppleCertificateType type,
) {
  final expectedPrefix = 'apple/certs/${type.apiValue.toLowerCase()}/';
  return [
    for (final MapEntry(key: path, value: meta) in entries.entries)
      if (meta.kind == VaultEntryKind.appleCertificate &&
          (meta.extra['certificateType'] == type.apiValue ||
              (meta.extra['certificateType'] == null &&
                  path.startsWith(expectedPrefix))))
        _VaultEntry(path: path, metadata: meta),
  ];
}

_VaultEntry? _findVaultCertificate(
  Map<String, CertMetadata> entries,
  AppleCertificateType type,
) {
  final candidates = _findAllVaultCertificates(entries, type);
  if (candidates.isEmpty) {
    return null;
  }
  // Prefer the entry with the furthest known expiration date so renewed
  // certificates naturally take precedence over older or undated entries.
  candidates.sort((a, b) {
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
  var cursor = resolved;
  while (true) {
    if (FileSystemEntity.isLinkSync(cursor)) {
      throw ShipException(
        'refusing exportDirectory `$rawPath` pointing to a symbolic link',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (p.equals(cursor, matchingBase)) {
      break;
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
      if (item.p12PassPath case final p12PassPath?) {
        final p12PassBytes = await vault.readBytes(p12PassPath);
        if (p12PassBytes != null && p12PassBytes.isNotEmpty) {
          emitCiMask(
            context,
            utf8.decode(p12PassBytes, allowMalformed: true),
            host: host,
          );
          await _writeExportFile(
            context,
            exportDir,
            p.basename(p12PassPath),
            p12PassBytes,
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
    final code = await context.run(['chmod', '0600', '--', target.path]);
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
