/// `certsSync` against App Store Connect.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../apple_provisioning.dart';
import '../cert_vault.dart';
import '../crypto.dart';
import '../http_transport.dart';
import '../platform.dart';
import '../secret.dart';
import 'config.dart';
import 'entries.dart';

Future<({bool mutatedVault, List<ResolvedAppleTarget> resolvedTargets})>
syncMutableApple(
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
  final reusableCertByType = <AppleCertificateType, VaultEntry?>{};
  final activeCertByType = <AppleCertificateType, VaultEntry>{};
  final certEntries = await loadVaultCertificates(vault, appleMeta);
  final resolvedTargets = <ResolvedAppleTarget>[];
  var mutatedVault = false;

  // Phase 1 (read-only pre-flight): inspect vault + live ASC state and resolve
  // every Bundle ID and required device list BEFORE creating any ASC
  // certificate or deleting any ASC profile.
  final healthyProfileByIndex = <int, VaultEntry>{};
  final targetsNeedingProfile = <AppleCertSyncTarget>[];

  for (final target in config.appleTargets) {
    liveCertsByType[target.certificateType] ??= await provisioning
        .listCertificates(context, type: target.certificateType);
  }

  // The key is of one team, which its certificates name.
  final configuredTeam = config.appleTargets
      .map((target) => trimmedTeamId(target.teamId))
      .nonNulls
      .firstOrNull;
  final keyTeams = {
    for (final certs in liveCertsByType.values)
      for (final cert in certs)
        if (cert.certificateBytes case final der?) ?certificateTeamId(der),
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
  bool isOwn(VaultEntry entry, String? team) {
    if (entry.teamId != null && team != null) {
      return entry.teamId == team;
    }
    return liveCertsByType.values.any(
      (certs) => certs.any((cert) => cert.id == entry.metadata.id),
    );
  }

  List<VaultEntry> ownCertificates(
    AppleCertificateType type,
    String? team,
  ) => [
    for (final entry in certificatesOfType(certEntries, type))
      if (isOwn(entry, team)) entry,
  ];

  bool isForeignProfile(CertMetadata profile, String? team) =>
      isOtherTeam(savedProfileTeam(profile, certEntries), team) &&
      !liveProfilesByType.values.any(
        (profiles) => profiles.any((live) => live.id == profile.id),
      );

  // Teams share a profile path, so one must not write over the other's.
  void refuseForeignProfilePath(AppleCertSyncTarget target, String? team) {
    final path = vaultProfilePath(target);
    final saved = appleMeta[path];
    if (saved != null && isForeignProfile(saved, team)) {
      throw ShipException(
        '`$path` holds a profile of team '
        '`${savedProfileTeam(saved, certEntries)}`, and this sync is for team '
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
      VaultEntry? reusableCert;
      final liveCert = existingVaultCert == null
          ? null
          : liveCertById[existingVaultCert.metadata.id];
      if (existingVaultCert != null &&
          liveCert != null &&
          !isExpired(existingVaultCert.metadata.expiresAt, currentTime) &&
          !isExpired(liveCert.expirationDate, currentTime)) {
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
    final existingProfile = findVaultProfile(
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
          !isExpired(existingProfile.metadata.expiresAt, currentTime) &&
          !isExpired(liveMatch.expirationDate, currentTime)) {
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
      for (final entry in certificatesOfType(
        certEntries,
        target.certificateType,
      )) {
        if (entry.path != activeCert.path && !isOwn(entry, team)) {
          context.log(
            leftEntry(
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
      final staleProfile = findVaultProfile(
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
      final profilePath = vaultProfilePath(target);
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
        activeProfile = VaultEntry(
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
      ResolvedAppleTarget(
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

Future<VaultEntry> _createAndStoreAppleCertificate(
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
  required Future<void> Function(VaultEntry entry) persist,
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
    final issuedTo = certificateTeamId(certDer);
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
    final entry = VaultEntry(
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

Future<void> _deleteStaleCertificateEntry(
  CertVault vault,
  VaultEntry stale,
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
