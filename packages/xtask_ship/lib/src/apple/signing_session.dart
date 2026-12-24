/// The signing session: what is set up for one signed build and given back
/// after it.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/platform.dart';
import '../common/secret.dart';
import 'config.dart';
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
    List<Uint8List> profileBytes = const [],
  }) : profileBytes = List.unmodifiable(profileBytes),
       installedProfilePaths = List.unmodifiable(installedProfilePaths),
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

  /// The files of [profiles], in the same order.
  final List<Uint8List> profileBytes;

  /// Optional code signing identity from [AppleSigningConfig.signingIdentity].
  final String? signingIdentity;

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
    // Everything that can be refused is, before the keychain is touched: a
    // missing secret or a bad profile leaves the machine as it was.
    final material = await _SigningMaterial.resolve(
      context,
      config,
      scratchDir,
      host: effectiveHost,
      now: (now ?? DateTime.now)().toUtc(),
    );

    final keychain = EphemeralKeychain.inDirectory(
      context,
      scratchDir,
      host: effectiveHost,
      secretsToRedact: material.secrets,
    );
    final installation = ProfileInstallation();
    try {
      await keychain.create(
        certificate: material.certificate,
        installerCertificate: material.installerCertificate,
        wwdrCertificates: material.wwdrCertificates,
      );
      if (material.profiles.isNotEmpty) {
        installation.install(resolvedHome!, material.profiles);
      }

      final profiles = [for (final staged in material.profiles) staged.info];
      final resolvedTeamId =
          config.teamId ??
          profiles
              .expand((profile) => profile.teamIds)
              .cast<String?>()
              .firstWhere(
                (id) => id != null && id.isNotEmpty,
                orElse: () => null,
              );

      return await body(
        AppleSigningSession(
          keychainPath: keychain.path,
          teamId: resolvedTeamId,
          installedProfilePaths: installation.installedPaths,
          profiles: profiles,
          profileBytes: [for (final staged in material.profiles) staged.bytes],
          signingIdentity: config.signingIdentity,
        ),
      );
    } finally {
      // Neither step depends on the other, or on how far the setup got.
      await keychain.dispose();
      installation.remove();
    }
  }, prefix: 'xtask_apple_sign_');
});

/// What a signing session puts on the machine, resolved into files of the
/// scratch directory and checked.
final class _SigningMaterial {
  _SigningMaterial._({
    required this.certificate,
    required this.installerCertificate,
    required this.wwdrCertificates,
    required this.profiles,
    required this.secrets,
  });

  final SigningCertificate certificate;
  final SigningCertificate? installerCertificate;
  final List<File> wwdrCertificates;
  final List<StagedProfile> profiles;

  /// The passwords, which nothing printed may hold.
  final List<String> secrets;

  static Future<_SigningMaterial> resolve(
    VerbContext context,
    AppleSigningConfig config,
    Directory scratchDir, {
    required ShipHost host,
    required DateTime now,
  }) async {
    final secrets = <String>[];
    Future<SigningCertificate> certificate(
      SecretSource p12,
      SecretSource password,
      String fileName,
    ) async {
      final resolved = await resolveSecretString(context, password, host: host);
      emitCiMask(context, resolved, host: host);
      secrets.add(resolved);
      final file = await materializeSecretFile(
        context,
        p12,
        scratchDir,
        fileName,
        host: host,
      );
      return (file: file, password: resolved);
    }

    final signing = await certificate(
      config.certificateP12,
      config.certificatePassword,
      'signing_cert.p12',
    );
    final installer = switch (config.installerCertificateP12) {
      null => null,
      final p12 => await certificate(
        p12,
        config.installerCertificatePassword!,
        'installer_cert.p12',
      ),
    };

    final wwdrFiles = <File>[];
    for (var i = 0; i < config.wwdrCertificates.length; i++) {
      wwdrFiles.add(
        await materializeSecretFile(
          context,
          config.wwdrCertificates[i],
          scratchDir,
          'wwdr_$i.cer',
          host: host,
        ),
      );
    }

    final profiles = <StagedProfile>[];
    for (var i = 0; i < config.provisioningProfiles.length; i++) {
      final source = config.provisioningProfiles[i];
      final tempFile = await materializeSecretFile(
        context,
        source,
        scratchDir,
        'profile_$i.provision',
        host: host,
      );
      final info = await inspectProvisioningProfile(context, tempFile);
      if (!safeProfileUuid.hasMatch(info.uuid)) {
        throw ShipException(
          'provisioning profile "${info.name}" has unsafe UUID `${info.uuid}`',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (info.isExpiredAt(now)) {
        throw ShipException(
          'provisioning profile "${info.name}" (${info.uuid}) expired on '
          '${info.expirationDate.toIso8601String()}',
          exitCode: ExitCode.invalidFile,
        );
      }
      profiles.add((
        info: info,
        bytes: tempFile.readAsBytesSync(),
        ext: resolveProfileExtension(source, info),
      ));
    }

    return _SigningMaterial._(
      certificate: signing,
      installerCertificate: installer,
      wwdrCertificates: wwdrFiles,
      profiles: profiles,
      secrets: secrets,
    );
  }
}
