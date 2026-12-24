/// The signing session: what is set up for one signed build and given back
/// after it.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../apple_config.dart';
import '../crypto.dart';
import '../platform.dart';
import '../secret.dart';
import 'keychain.dart';
import 'provisioning_profile.dart';

/// Active signing resources created by [withAppleSigning] and torn down
/// automatically when its callback exits.
final class AppleSigningSession {
  /// Creates an [AppleSigningSession].
  AppleSigningSession({
    required this.keychainPath,
    required List<String> installedProfilePaths,
    required List<ProvisioningProfileInfo> profiles,
    this.teamId,
    this.signingIdentity,
    this.installerIdentity,
  }) : installedProfilePaths = List.unmodifiable(installedProfilePaths),
       profiles = List.unmodifiable(profiles);

  /// Path to the ephemeral keychain created inside the scratch directory.
  final String keychainPath;

  /// Effective Apple Developer Team ID (from config or parsed profiles).
  final String? teamId;

  /// Newly created provisioning profile paths installed for this session (only
  /// files created by [withAppleSigning], never pre-existing user profiles).
  final List<String> installedProfilePaths;

  /// Decoded metadata for each provisioning profile configured in this session.
  final List<ProvisioningProfileInfo> profiles;

  /// Optional code signing identity from [AppleSigningConfig.signingIdentity].
  final String? signingIdentity;

  /// Optional macOS installer signing identity from
  /// [AppleSigningConfig.installerIdentity].
  final String? installerIdentity;

  @override
  String toString() =>
      'AppleSigningSession(keychainPath: $keychainPath, teamId: $teamId, '
      'installedProfiles: ${installedProfilePaths.length})';
}

/// Sets up an ephemeral macOS signing keychain, imports certificates and
/// provisioning profiles, runs [body], and tears everything down in `finally`,
/// whatever [body] did.
///
/// Note: macOS `security` takes keychain and `.p12` passwords on `argv` and
/// mutates the user-global keychain search list, so overlapping runs under the
/// same macOS user account are not concurrency-safe.
///
/// Refuses immediately off macOS (`ShipException` with
/// [ExitCode.invalidFile]).
///
/// Cleanup in `finally` always runs even on exception or interruption:
/// - restores the original user keychain search list;
/// - deletes the ephemeral keychain;
/// - removes ONLY provisioning profile files newly created by this session
///   (pre-existing developer profiles are never overwritten or deleted);
/// - deletes the temporary scratch directory holding the `.p12` and WWDR
///   certificates.
///
/// A keychain command that fails or runs out of time is logged as a warning
/// naming the command to run by hand; it does not replace what [body] returned
/// or threw.
Future<T> withAppleSigning<T>(
  VerbContext context,
  AppleSigningConfig config,
  Future<T> Function(AppleSigningSession session) body, {
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) => Future.sync(() {
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isMacOS) {
    throw ShipException(
      'Apple signing requires macOS '
      '(current host: ${effectiveHost.operatingSystem})',
      exitCode: ExitCode.invalidFile,
    );
  }

  if ((config.installerCertificateP12 == null) !=
      (config.installerCertificatePassword == null)) {
    throw const ShipException(
      'AppleSigningConfig.installerCertificateP12 and '
      'installerCertificatePassword must both be provided together',
      exitCode: ExitCode.invalidFile,
    );
  }

  var resolvedHome = homeDirectory;
  if (resolvedHome == null && config.provisioningProfiles.isNotEmpty) {
    final homeEnv = effectiveHost.envValue('HOME', env: context.env)?.trim();
    if (homeEnv == null || homeEnv.isEmpty) {
      throw const ShipException(
        'HOME environment variable is not set; cannot locate macOS '
        'Provisioning Profiles directories',
        exitCode: ExitCode.invalidFile,
      );
    }
    resolvedHome = Directory(homeEnv);
  }

  return context.withScratchDir((scratchDir) async {
    final secretsToRedact = <String>[];

    // Secrets are resolved before the keychain is touched, so a missing one
    // leaves the machine as it was.
    final p12Password = await resolveSecretString(
      context,
      config.certificatePassword,
      host: effectiveHost,
    );
    emitCiMask(context, p12Password, host: effectiveHost);
    secretsToRedact.add(p12Password);

    final p12File = await materializeSecretFile(
      context,
      config.certificateP12,
      scratchDir,
      'signing_cert.p12',
      host: effectiveHost,
    );

    File? installerP12File;
    String? installerP12Password;
    if (config.installerCertificateP12 case final installerP12?) {
      installerP12Password = await resolveSecretString(
        context,
        config.installerCertificatePassword!,
        host: effectiveHost,
      );
      emitCiMask(context, installerP12Password, host: effectiveHost);
      secretsToRedact.add(installerP12Password);
      installerP12File = await materializeSecretFile(
        context,
        installerP12,
        scratchDir,
        'installer_cert.p12',
        host: effectiveHost,
      );
    }

    final wwdrFiles = <File>[];
    for (var i = 0; i < config.wwdrCertificates.length; i++) {
      wwdrFiles.add(
        await materializeSecretFile(
          context,
          config.wwdrCertificates[i],
          scratchDir,
          'wwdr_$i.cer',
          host: effectiveHost,
        ),
      );
    }

    // Profiles are checked before anything changes, for the same reason.
    final currentNow = (now ?? DateTime.now)().toUtc();
    final stagedProfiles =
        <({ProvisioningProfileInfo info, Uint8List bytes, String ext})>[];
    for (var i = 0; i < config.provisioningProfiles.length; i++) {
      final source = config.provisioningProfiles[i];
      final tempFile = await materializeSecretFile(
        context,
        source,
        scratchDir,
        'profile_$i.provision',
        host: effectiveHost,
      );
      final info = await inspectProvisioningProfile(context, tempFile);
      if (!safeProfileUuid.hasMatch(info.uuid)) {
        throw ShipException(
          'provisioning profile "${info.name}" has unsafe UUID `${info.uuid}`',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (info.isExpiredAt(currentNow)) {
        throw ShipException(
          'provisioning profile "${info.name}" (${info.uuid}) expired on '
          '${info.expirationDate.toIso8601String()}',
          exitCode: ExitCode.invalidFile,
        );
      }
      final ext = resolveProfileExtension(source, info);
      stagedProfiles.add((
        info: info,
        bytes: tempFile.readAsBytesSync(),
        ext: ext,
      ));
    }

    // The run's own keychain: created, unlocked, and first in the search list.
    ensureToolAvailable(
      context,
      'security',
      installHint: 'requires macOS `security` CLI',
    );

    final keychainPassword = generateSecurePassword();
    emitCiMask(context, keychainPassword, host: effectiveHost);
    secretsToRedact.add(keychainPassword);

    final keychainPath = p.join(scratchDir.path, 'xtask_signing.keychain-db');
    var keychainCreated = false;
    List<String>? originalKeychains;
    var searchListModified = false;
    final newlyInstalledProfiles = <String>[];

    Future<Captured> runSecurity(
      List<String> args, {
      required String action,
    }) async {
      final result = await context.capture(['security', ...args]);
      if (context.isInterrupted) {
        throw ShipException('interrupted while $action');
      }
      if (result.exitCode == ExitCode.missingTool) {
        throw const ShipException(
          'macOS `security` CLI not found on PATH',
          exitCode: ExitCode.missingTool,
        );
      }
      if (result.exitCode != ExitCode.success) {
        final detail = redactSecrets(result.stderr.trim(), secretsToRedact);
        throw ShipException(
          'failed to $action (exit ${result.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}',
        );
      }
      return result;
    }

    try {
      await runSecurity([
        'create-keychain',
        '-p',
        keychainPassword,
        keychainPath,
      ], action: 'create ephemeral keychain');
      keychainCreated = true;

      await runSecurity([
        'set-keychain-settings',
        keychainPath,
      ], action: 'configure ephemeral keychain settings');

      await runSecurity([
        'unlock-keychain',
        '-p',
        keychainPassword,
        keychainPath,
      ], action: 'unlock ephemeral keychain');

      await runSecurity([
        'import',
        p12File.path,
        '-k',
        keychainPath,
        '-P',
        p12Password,
        '-f',
        'pkcs12',
        ...securityImportTrustedTools,
      ], action: 'import signing certificate into ephemeral keychain');

      if (installerP12File != null) {
        await runSecurity([
          'import',
          installerP12File.path,
          '-k',
          keychainPath,
          '-P',
          installerP12Password!,
          '-f',
          'pkcs12',
          ...securityImportTrustedTools,
        ], action: 'import installer certificate into ephemeral keychain');
      }

      for (final wwdrFile in wwdrFiles) {
        await runSecurity([
          'import',
          wwdrFile.path,
          '-k',
          keychainPath,
          ...securityImportTrustedTools,
        ], action: 'import WWDR certificate into ephemeral keychain');
      }

      await runSecurity([
        'set-key-partition-list',
        '-S',
        'apple-tool:,apple:,codesign:',
        '-s',
        '-k',
        keychainPassword,
        keychainPath,
      ], action: 'set ephemeral keychain partition list');

      final listResult = await runSecurity([
        'list-keychains',
        '-d',
        'user',
      ], action: 'read user keychain search list');
      originalKeychains = parseKeychainSearchList(
        listResult.stdout,
      ).where((kc) => kc != keychainPath).toList();

      searchListModified = true;
      await runSecurity([
        'list-keychains',
        '-d',
        'user',
        '-s',
        keychainPath,
        ...originalKeychains,
      ], action: 'prepend ephemeral keychain to user search list');

      // Xcode 16 reads profiles from a new directory, older Xcode from the
      // old one. Only files created here are recorded, so teardown removes
      // nothing that was there before.
      if (stagedProfiles.isNotEmpty) {
        final homePath = resolvedHome!.path;
        final targetDirs = <String>[
          p.join(
            homePath,
            'Library',
            'Developer',
            'Xcode',
            'UserData',
            'Provisioning Profiles',
          ),
          p.join(homePath, 'Library', 'MobileDevice', 'Provisioning Profiles'),
        ];

        for (final staged in stagedProfiles) {
          final fileName = '${staged.info.uuid}.${staged.ext}';
          for (final dirPath in targetDirs) {
            Directory(dirPath).createSync(recursive: true);
            final targetPath = p.join(dirPath, fileName);
            if (FileSystemEntity.typeSync(targetPath, followLinks: false) !=
                FileSystemEntityType.notFound) {
              // Pre-existing profile — leave untouched and never record for
              // deletion.
              continue;
            }
            final targetFile = File(targetPath);
            try {
              targetFile.createSync(exclusive: true);
            } on PathExistsException {
              continue;
            }
            newlyInstalledProfiles.add(targetPath);
            targetFile.writeAsBytesSync(staged.bytes, flush: true);
          }
        }
      }

      final profiles = [for (final staged in stagedProfiles) staged.info];
      final resolvedTeamId =
          config.teamId ??
          profiles
              .expand((profile) => profile.teamIds)
              .cast<String?>()
              .firstWhere(
                (id) => id != null && id.isNotEmpty,
                orElse: () => null,
              );

      final session = AppleSigningSession(
        keychainPath: keychainPath,
        teamId: resolvedTeamId,
        installedProfilePaths: newlyInstalledProfiles,
        profiles: profiles,
        signingIdentity: config.signingIdentity,
        installerIdentity: config.installerIdentity,
      );

      return await body(session);
    } finally {
      // Unconditional teardown: every cleanup step runs independently even on
      // exceptions or Ctrl-C / SIGTERM interruption (through `cleanup`, which
      // still starts a program then, so the keychain cannot be left behind).
      // A keychain left behind stays first in the developer's search list, so
      // a command that did not go through is named for them to run.
      Future<void> teardown(List<String> argv, String consequence) async {
        String failure;
        try {
          final result = await context.cleanup(argv);
          if (result.exitCode == ExitCode.success) {
            return;
          }
          final detail = result.stderr.trim();
          failure =
              'exit ${result.exitCode}${detail.isEmpty ? '' : ': $detail'}';
        } on Object catch (error) {
          failure = '$error';
        }
        context.log(
          'warning: $consequence (${redactSecrets(failure, secretsToRedact)}); '
          'run `${argv.map(_shellQuote).join(' ')}` by hand',
        );
      }

      if (searchListModified && originalKeychains != null) {
        await teardown([
          'security',
          'list-keychains',
          '-d',
          'user',
          '-s',
          ...originalKeychains,
        ], 'the user keychain search list was not restored');
      }
      if (keychainCreated || File(keychainPath).existsSync()) {
        await teardown([
          'security',
          'delete-keychain',
          keychainPath,
        ], 'the temporary signing keychain was not deleted');
      }
      for (final installedPath in newlyInstalledProfiles) {
        try {
          final file = File(installedPath);
          if (file.existsSync()) {
            file.deleteSync();
          }
        } on FileSystemException {
          // Best-effort removal of newly installed provisioning profile.
        }
      }
    }
  }, prefix: 'xtask_apple_sign_');
});

/// [argument] as a POSIX shell takes it literally.
String _shellQuote(String argument) => _plainShellWord.hasMatch(argument)
    ? argument
    : "'${argument.replaceAll("'", r"'\''")}'";

final _plainShellWord = RegExp(r'^[A-Za-z0-9_@%+=:,./-]+$');
