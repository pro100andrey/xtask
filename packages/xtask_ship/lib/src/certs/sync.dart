/// `certsSync`: the readonly check and the export.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../apple_provisioning.dart';
import '../asc_auth.dart';
import '../cert_vault.dart';
import '../crypto.dart';
import '../http_transport.dart';
import '../platform.dart';
import '../secret.dart';
import 'apple_sync.dart';
import 'config.dart';
import 'entries.dart';
import 'shared.dart';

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

    return await withVaultBackend(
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

            final result = await syncMutableApple(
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
  final resolvedTargets = <ResolvedAppleTarget>[];
  final certEntries = await loadVaultCertificates(vault, appleMeta);
  final reportedPaths = <String>{};

  for (final target in config.appleTargets) {
    if (context.isInterrupted) {
      context.log('readonly certificate sync interrupted');
      return ExitCode.taskFailed;
    }

    final team = trimmedTeamId(target.teamId);
    final (:certificate, :issue, :passedOver) = readonlyCertificate(
      certEntries,
      target,
    );
    final certMatch = certificate;
    for (final entry in passedOver) {
      if (reportedPaths.add(entry.path)) {
        context.log(
          leftEntry(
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
      if (isExpired(certMatch.metadata.expiresAt, currentTime)) {
        issues.add(
          'expired ${target.certificateType.apiValue} certificate '
          '`${certMatch.metadata.id}` '
          '(${certMatch.metadata.expiresAt!.toIso8601String()})',
        );
      } else if (isExpiringSoon(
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
    final profileMatch = findVaultProfile(
      appleMeta,
      target,
      isForeign: (meta) =>
          isOtherTeam(savedProfileTeam(meta, certEntries), profileTeam),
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
      } else if (isExpired(profileMatch.metadata.expiresAt, currentTime)) {
        issues.add(
          'expired ${target.profileType.apiValue} profile '
          '`${profileMatch.metadata.displayName}` '
          '(${profileMatch.metadata.expiresAt!.toIso8601String()})',
        );
      } else if (isExpiringSoon(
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
        ResolvedAppleTarget(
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
  validateTargets(targets);

  final teams = targets.map((target) => trimmedTeamId(target.teamId)).nonNulls;
  if (!config.readonly && teams.toSet().length > 1) {
    refuse(
      'targets name the teams ${teams.toSet().map((t) => '`$t`').join(', ')}, '
      'and one `ascApiKey` is of one team; sync each team with its own key',
    );
  }
}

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

  final inRoot = isSameOrWithin(rootNorm, resolved);
  final inTemp = isSameOrWithin(tempNorm, resolved);
  final inRunnerTemp =
      runnerTempNorm != null && isSameOrWithin(runnerTempNorm, resolved);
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

Future<void> _exportResolvedTargets(
  VerbContext context,
  CertVault vault,
  List<ResolvedAppleTarget> targets,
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
