/// `certsSync` against App Store Connect.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:xtask/xtask.dart';

import '../apple/openssl.dart';
import '../apple/provisioning.dart';
import '../common/errors.dart';
import '../common/http_transport.dart';
import '../common/platform.dart';
import '../common/redaction.dart';
import '../common/secret.dart';
import '../crypto/password.dart';
import '../vault/git_backend.dart';
import '../vault/metadata.dart';
import '../vault/vault.dart';
import 'config.dart';
import 'entries.dart';

/// One `certsSync` run against App Store Connect: what it has read, and what
/// it has changed.
final class AppleCertSync {
  AppleCertSync(
    this._context,
    this._vault,
    this._provisioning,
    this._config, {
    required this._currentTime,
    required this._host,
  });

  final VerbContext _context;
  final CertVault _vault;
  final AppleProvisioningClient _provisioning;
  final CertSyncConfig _config;
  final DateTime _currentTime;
  final ShipHost _host;

  /// How many resources created at Apple have not been taken back.
  var ascMutations = 0;

  /// Whether anything has been committed and pushed to the vault.
  var vaultPushed = false;

  /// Whether a failure from now on leaves something behind.
  bool get hasChanged => vaultPushed || ascMutations > 0;

  // What [preflight] reads, kept up with what the run changes.
  late final Map<String, CertMetadata> _appleMeta;
  late final List<VaultEntry> _certEntries;
  late final String? _configuredTeam;
  late final String? _runTeam;
  final _liveCerts = <AppleCertificateType, List<AscCertificate>>{};
  final _liveProfiles = <AppleProfileType, List<AscProfile>>{};
  final _liveDevices = <AppleDevicePlatform, List<AscDevice>>{};
  final _bundleIds = <String, AscBundleId>{};
  final _reusableCerts = <AppleCertificateType, VaultEntry?>{};
  final _activeCerts = <AppleCertificateType, VaultEntry>{};
  final _healthyProfiles = <int, VaultEntry>{};

  /// Brings every target up to date and answers with where each one's files
  /// are in the vault.
  Future<List<ResolvedAppleTarget>> run() async {
    await preflight();
    final resolvedTargets = <ResolvedAppleTarget>[];
    for (var i = 0; i < _config.appleTargets.length; i++) {
      if (_context.isInterrupted) {
        throw const ShipException('certificate sync interrupted');
      }
      final target = _config.appleTargets[i];
      // The certificate first: the profile has to name it.
      final certificate = await ensureCertificate(target);
      resolvedTargets.add(
        ResolvedAppleTarget(
          target: target,
          certificate: AppleVaultCertificate.fromEntry(certificate),
          profilePath: switch (target) {
            AppleCertSyncTarget() => await ensureProfile(
              i,
              target,
              certificate,
            ),
            AppleInstallerSyncTarget() => null,
          },
        ),
      );
    }
    return resolvedTargets;
  }

  /// Reads the vault and App Store Connect and settles what can be refused,
  /// before any certificate is created or profile deleted.
  Future<void> preflight() async {
    _appleMeta = await _vault.listMetadata(platform: VaultPlatform.apple);
    _certEntries = await loadVaultCertificates(_vault, _appleMeta);

    for (final target in _config.appleTargets) {
      _liveCerts[target.certificateType] ??= await _provisioning
          .listCertificates(_context, type: target.certificateType);
    }

    // The key is of one team, which its certificates name.
    final configured = _configuredTeam = _config.appleTargets
        .map((target) => trimmedTeamId(target.teamId))
        .nonNulls
        .firstOrNull;
    final keyTeams = {
      for (final certs in _liveCerts.values)
        for (final cert in certs)
          if (cert.certificateBytes case final der?) ?certificateTeamId(der),
    };
    if (configured != null && keyTeams.any((team) => team != configured)) {
      throw ShipException(
        'targets name `teamId` `$configured`, but the certificates of this '
        'App Store Connect API key are of team '
        '${keyTeams.map((team) => '`$team`').join(', ')}; fix `teamId` or use '
        "that team's key",
        exitCode: ExitCode.invalidFile,
      );
    }
    _runTeam = configured ?? (keyTeams.length == 1 ? keyTeams.single : null);

    final targetsNeedingProfile = <AppleCertSyncTarget>[];
    for (var i = 0; i < _config.appleTargets.length; i++) {
      if (_context.isInterrupted) {
        throw const ShipException('certificate sync interrupted');
      }
      final target = _config.appleTargets[i];

      if (!_reusableCerts.containsKey(target.certificateType)) {
        final liveCertById = {
          for (final cert in _liveCerts[target.certificateType]!) cert.id: cert,
        };
        final existingVaultCert = _ownCertificates(
          target.certificateType,
          _runTeam,
        ).firstOrNull;
        VaultEntry? reusableCert;
        final liveCert = existingVaultCert == null
            ? null
            : liveCertById[existingVaultCert.metadata.id];
        if (existingVaultCert != null &&
            liveCert != null &&
            !isExpired(existingVaultCert.metadata.expiresAt, _currentTime) &&
            !isExpired(liveCert.expirationDate, _currentTime)) {
          final certificate = AppleVaultCertificate.fromEntry(
            existingVaultCert,
          );
          if ((await certificate.missingBlobs(_vault)).isEmpty) {
            reusableCert = existingVaultCert;
          }
        }
        _reusableCerts[target.certificateType] = reusableCert;
      }
      if (target is! AppleCertSyncTarget) {
        continue;
      }

      final liveProfiles = _liveProfiles[target.profileType] ??=
          List<AscProfile>.of(
            await _provisioning.listProfiles(
              _context,
              profileType: target.profileType,
            ),
          );
      final liveProfilesById = {
        for (final profile in liveProfiles) profile.id: profile,
      };

      final reusableCert = _reusableCerts[target.certificateType];
      final team = reusableCert?.teamId ?? _runTeam;
      _refuseForeignProfilePath(target, team);
      final existingProfile = findVaultProfile(
        _appleMeta,
        target,
        isForeign: (meta) => _isForeignProfile(meta, team),
      );
      var profileHealthy = false;
      if (reusableCert != null && existingProfile != null) {
        final liveMatch = liveProfilesById[existingProfile.metadata.id];
        final boundCertId = existingProfile.metadata.extra['certificateId'];
        final profileBytes = await _vault.readBytes(existingProfile.path);
        if (liveMatch != null &&
            liveMatch.isActive &&
            liveMatch.name == target.profileName &&
            existingProfile.metadata.displayName == target.profileName &&
            boundCertId == reusableCert.metadata.id &&
            profileBytes != null &&
            profileBytes.isNotEmpty &&
            !isExpired(existingProfile.metadata.expiresAt, _currentTime) &&
            !isExpired(liveMatch.expirationDate, _currentTime)) {
          profileHealthy = true;
          _healthyProfiles[i] = existingProfile;
        }
      }

      if (!profileHealthy) {
        targetsNeedingProfile.add(target);
      }
    }

    for (final target in targetsNeedingProfile) {
      if (_context.isInterrupted) {
        throw const ShipException('certificate sync interrupted');
      }
      _bundleIds[target.bundleId] ??= await _provisioning.requireBundleId(
        _context,
        target.bundleId,
      );

      if (target.profileType.requiresDevices) {
        final platform = target.profileType.devicePlatform;
        final devices = _liveDevices[platform] ??= await _provisioning
            .listDevices(_context, platform: platform);
        final hasEnabledDevice = devices.any((device) => device.isEnabled);
        if (!hasEnabledDevice) {
          throw ShipException(
            'no enabled ${platform.apiValue} devices are registered in App '
            'Store Connect for ${target.profileType.apiValue} profile '
            '`${target.profileName}` — register at least one device via '
            '`appleDevicesRegister` before syncing',
            exitCode: ExitCode.invalidFile,
          );
        }
      }
    }
  }

  /// The certificate of [target]: the one of this run, the saved one that is
  /// still good, or a new one, stored and pushed.
  Future<VaultEntry> ensureCertificate(AppleSyncTarget target) async {
    var activeCert = _activeCerts[target.certificateType];
    if (activeCert == null) {
      final reusableCert = _reusableCerts[target.certificateType];
      if (reusableCert != null) {
        activeCert = reusableCert;
        _context.log(
          'reusing valid ${target.certificateType.apiValue} certificate '
          '`${reusableCert.metadata.id}`',
        );
      } else {
        _context.log(
          'creating new ${target.certificateType.apiValue} certificate via '
          'App Store Connect',
        );
        activeCert = await _createAndStoreCertificate(target);
        _appleMeta[activeCert.path] = activeCert.metadata;
        _certEntries.add(activeCert);
      }
      // Said here, once the team of the run is as known as it gets.
      final team = activeCert.teamId ?? _runTeam;
      for (final entry in certificatesOfType(
        _certEntries,
        target.certificateType,
      )) {
        if (entry.path != activeCert.path && !_isOwn(entry, team)) {
          _context.log(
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
      _activeCerts[target.certificateType] = activeCert;
    }
    return activeCert;
  }

  /// The path of an active profile of [target] that names [activeCert]; a new
  /// one is stored and pushed before the old ones are deleted.
  Future<String> ensureProfile(
    int index,
    AppleCertSyncTarget target,
    VaultEntry activeCert,
  ) async {
    var activeProfile = _healthyProfiles[index];
    if (activeProfile != null) {
      _context.log(
        'reusing active ${target.profileType.apiValue} profile '
        '`${activeProfile.metadata.displayName}`',
      );
    } else {
      final team = activeCert.teamId ?? _runTeam;
      _refuseForeignProfilePath(target, team);
      final staleProfile = findVaultProfile(
        _appleMeta,
        target,
        isForeign: (meta) => _isForeignProfile(meta, team),
      );
      _context.log(
        'creating/repairing ${target.profileType.apiValue} profile '
        '`${target.profileName}` for `${target.bundleId}`',
      );
      final bundle = _bundleIds[target.bundleId]!;
      final liveProfiles = _liveProfiles[target.profileType]!;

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
        final devices = _liveDevices[platform]!;
        deviceIds = [
          for (final device in devices)
            if (device.isEnabled) device.id,
        ];
      }

      final AscProfile createdProfile;
      try {
        createdProfile = await _provisioning.createProfile(
          _context,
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
      ascMutations++;
      liveProfiles.add(createdProfile);

      final profileBytes = createdProfile.profileBytes;
      final profilePath = vaultProfilePath(target);
      final certificateId = activeCert.metadata.id;
      activeProfile = await _withRollback<VaultEntry>(
        _context,
        resource: 'profile `${createdProfile.id}`',
        verb: 'delete',
        done: 'deleted',
        recovery:
            "Look in the history of the vault branch for this run's change of "
            '`$profilePath`, and only if it is not there delete profile '
            '`${createdProfile.id}` in App Store Connect by hand',
        undo: () => _provisioning.deleteProfile(_context, createdProfile.id),
        onUndone: () {
          liveProfiles.removeWhere(
            (profile) => profile.id == createdProfile.id,
          );
          ascMutations--;
        },
        store: () async {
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
              'certificateId': certificateId,
            },
          );
          await _vault.writeBytes(profilePath, profileBytes);
          await _vault.writeMetadata(profilePath, profileMeta);
          if (staleProfile != null && staleProfile.path != profilePath) {
            await _vault.deleteEntry(staleProfile.path);
            _appleMeta.remove(staleProfile.path);
          }
          final entry = VaultEntry(
            path: profilePath,
            metadata: profileMeta,
            teamId: team,
          );
          _appleMeta[profilePath] = profileMeta;
          await _pushVault('profile `${createdProfile.id}`');
          return entry;
        },
      );

      for (final existing in matchingProfiles) {
        await _provisioning.deleteProfile(_context, existing.id);
        liveProfiles.removeWhere((profile) => profile.id == existing.id);
      }
    }
    return activeProfile.path;
  }

  /// Whether [entry] may be reused, replaced and deleted by this run.
  bool _isOwn(VaultEntry entry, String? team) {
    if (entry.teamId != null && team != null) {
      return entry.teamId == team;
    }
    return _liveCerts.values.any(
      (certs) => certs.any((cert) => cert.id == entry.metadata.id),
    );
  }

  List<VaultEntry> _ownCertificates(
    AppleCertificateType type,
    String? team,
  ) => [
    for (final entry in certificatesOfType(_certEntries, type))
      if (_isOwn(entry, team)) entry,
  ];

  bool _isForeignProfile(CertMetadata profile, String? team) =>
      isOtherTeam(savedProfileTeam(profile, _certEntries), team) &&
      !_liveProfiles.values.any(
        (profiles) => profiles.any((live) => live.id == profile.id),
      );

  /// Teams share a profile path, so one must not write over the other's.
  void _refuseForeignProfilePath(AppleCertSyncTarget target, String? team) {
    final path = vaultProfilePath(target);
    final saved = _appleMeta[path];
    if (saved != null && _isForeignProfile(saved, team)) {
      throw ShipException(
        '`$path` holds a profile of team '
        '`${savedProfileTeam(saved, _certEntries)}`, and this sync is for team '
        '`$team`; keep each team in its own vault or vault branch, or delete '
        'that entry from the vault if it is stale',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  // Every ASC mutation is pushed before the next one: a certificate's private
  // key exists only in this clone until then.
  Future<void> _pushVault(String what) async {
    await _vault.backend.commitAndPush(_config.commitMessage);
    vaultPushed = true;
    _context.log('committed and pushed $what to vault');
  }

  Future<VaultEntry> _createAndStoreCertificate(
    AppleSyncTarget target,
  ) => _context.withScratchDir((scratchDir) async {
    // Resolve export password before creating a certificate in ASC so invalid
    // secret configuration fails locally without burning Apple cert quota.
    final generatedP12Password = _config.p12ExportPassword == null;
    final p12Password = generatedP12Password
        ? generateSecurePassword()
        : await resolveSecretString(
            _context,
            _config.p12ExportPassword!,
            host: _host,
          );
    emitCiMask(_context, p12Password, host: _host);

    final csrResult = await generateRsaCsr(
      _context,
      scratchDir,
      commonName:
          target.commonName ?? 'xtask_ship ${target.certificateType.apiValue}',
      email: target.email,
      host: _host,
    );
    final secretsToRedact = <String>[p12Password, csrResult.privateKeyPem];

    final createdCert = await _provisioning.createCertificate(
      _context,
      type: target.certificateType,
      csrPem: csrResult.csrPem,
    );
    ascMutations++;
    _context.log(
      'created App Store Connect ${target.certificateType.apiValue} '
      'certificate `${createdCert.id}`',
    );

    final typeKey = target.certificateType.apiValue.toLowerCase();
    final certPath = CertVault.appleCertPath(typeKey, createdCert.id);

    // The key exists only in this process until it is pushed; any failure
    // before that leaves a certificate in ASC nobody can use, and Apple caps
    // certificates per team, so take it back.
    return _withRollback(
      _context,
      resource: 'certificate `${createdCert.id}`',
      verb: 'revoke',
      done: 'revoked',
      recovery:
          'Look for `$certPath` in the vault, and only if it is not there '
          'revoke the certificate in App Store Connect by hand',
      secrets: secretsToRedact,
      undo: () => _provisioning.revokeCertificate(_context, createdCert.id),
      onUndone: () => ascMutations--,
      store: () async {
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
            _configuredTeam != null &&
            issuedTo != _configuredTeam) {
          throw ShipException(
            'App Store Connect issued the certificate to team `$issuedTo`, but '
            'the target names `$_configuredTeam`; fix `teamId` or use that '
            "team's key",
          );
        }

        final p12Bytes = await buildPkcs12(
          _context,
          scratchDir,
          certificateDer: certDer,
          privateKeyPem: csrResult.privateKeyPem,
          exportPassword: p12Password,
          friendlyName: createdCert.name,
          host: _host,
        );

        final keyPath = CertVault.appleKeyPath(typeKey, createdCert.id);
        final p12Path = CertVault.appleP12Path(typeKey, createdCert.id);
        final p12PassPath = generatedP12Password ? '$p12Path.pass' : null;

        await _vault.writeBytes(certPath, certDer);
        await _vault.writeBytes(
          keyPath,
          Uint8List.fromList(utf8.encode(csrResult.privateKeyPem)),
        );
        await _vault.writeBytes(p12Path, p12Bytes);
        if (p12PassPath != null) {
          await _vault.writeBytes(
            p12PassPath,
            Uint8List.fromList(utf8.encode(p12Password)),
          );
        }

        final teamId = issuedTo ?? _configuredTeam ?? _runTeam;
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
        await _vault.writeMetadata(certPath, metadata);
        final entry = VaultEntry(
          path: certPath,
          metadata: metadata,
          teamId: teamId,
        );
        final team = entry.teamId ?? _runTeam;
        for (final stale in _ownCertificates(target.certificateType, team)) {
          if (stale.path != entry.path) {
            await _deleteStaleCertificateEntry(_vault, stale);
            _appleMeta.remove(stale.path);
          }
        }
        await _pushVault('certificate `${entry.metadata.id}`');
        return entry;
      },
    );
  }, prefix: 'xtask_cert_');
}

/// Runs [store] for the [resource] just created at Apple, and takes the
/// resource back with [undo] when that fails. What it throws names the
/// resource, and says by which [recovery] to finish by hand where the run
/// cannot.
Future<T> _withRollback<T>(
  VerbContext context, {
  required String resource,
  required String verb,
  required String done,
  required String recovery,
  required Future<T> Function() store,
  required Future<void> Function() undo,
  required void Function() onUndone,
  List<String> secrets = const [],
}) async {
  String reasonOf(Object error) => redactSecrets(
    error is ShipException ? error.message : '$error',
    secrets,
  );

  try {
    return await store();
  } on Object catch (error) {
    final reason = reasonOf(error);
    // Undoing would break what did reach the vault.
    if (error is VaultPushOutcomeUnknownException) {
      throw ShipException(
        '$resource: $reason. $recovery',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    try {
      await undo();
    } on Object catch (undoError) {
      throw ShipException(
        'failed to store $resource ($reason) and could not $verb it '
        '(${reasonOf(undoError)}); $verb $resource in App Store Connect by '
        'hand',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    onUndone();
    context.log('$done $resource after failure');
    throw ShipException(
      '$reason; $resource was $done, nothing was left in App Store Connect',
      exitCode: error is ShipException && error.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
      cause: error,
    );
  }
}

Future<void> _deleteStaleCertificateEntry(
  CertVault vault,
  VaultEntry stale,
) async {
  final certificate = AppleVaultCertificate.fromEntry(stale);
  await vault.deleteEntry(certificate.path);
  if (certificate.keyPath case final keyPath? when keyPath.isNotEmpty) {
    await vault.deleteEntry(keyPath, includeMetadata: false);
  }
  if (certificate.p12PassPath case final p12PassPath?
      when p12PassPath.isNotEmpty) {
    await vault.deleteEntry(p12PassPath, includeMetadata: false);
  }
  if (certificate.p12Path case final p12Path? when p12Path.isNotEmpty) {
    await vault.deleteEntry(p12Path, includeMetadata: false);
    await vault.deleteEntry('$p12Path.pass', includeMetadata: false);
  }
}
