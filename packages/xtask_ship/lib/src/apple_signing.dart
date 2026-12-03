/// Ephemeral macOS keychain lifecycle, provisioning-profile inspection and
/// installation, and `ExportOptions.plist` generation.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'apple_config.dart';
import 'asc_auth.dart';
import 'crypto.dart';
import 'platform.dart';
import 'plist.dart';
import 'secret.dart';

final _safeProfileUuid = RegExp(r'^[A-Za-z0-9-]+$');

const _securityImportTrustedTools = <String>[
  '-T',
  '/usr/bin/codesign',
  '-T',
  '/usr/bin/security',
  '-T',
  '/usr/bin/productsign',
  '-T',
  '/usr/bin/productbuild',
  '-T',
  '/usr/bin/pkgbuild',
];

/// Decoded metadata from an Apple `.mobileprovision` or `.provisionprofile`
/// file.
final class ProvisioningProfileInfo {
  /// Creates a [ProvisioningProfileInfo].
  ProvisioningProfileInfo({
    required this.uuid,
    required this.name,
    required List<String> teamIds,
    required this.expirationDate,
    this.bundleIdPattern,
    Map<String, Object?> entitlements = const {},
    List<String> platforms = const [],
  }) : teamIds = List.unmodifiable(teamIds),
       entitlements = Map.unmodifiable(entitlements),
       platforms = List.unmodifiable(platforms);

  /// Profile UUID used as the installed filename (`<uuid>.<ext>`).
  final String uuid;

  /// Human-readable profile name from the plist `Name` key.
  final String name;

  /// Apple Developer Team IDs listed under `TeamIdentifier`.
  final List<String> teamIds;

  /// Bundle identifier pattern extracted from `Entitlements` (with any
  /// `<TeamID>.` prefix stripped), for example `com.example.app` or
  /// `com.example.*`.
  final String? bundleIdPattern;

  /// Expiration timestamp in UTC.
  final DateTime expirationDate;

  /// Raw `Entitlements` dictionary from the provisioning profile.
  final Map<String, Object?> entitlements;

  /// Target platforms declared in the plist `Platform` array (if any).
  final List<String> platforms;

  /// Whether this profile is expired at [instant] (inclusive of exact expiry).
  bool isExpiredAt(DateTime instant) =>
      !expirationDate.isAfter(instant.toUtc());

  /// Whether [bundleIdPattern] matches [bundleId] (exact or wildcard `*`).
  bool matchesBundleId(String bundleId) {
    final pattern = bundleIdPattern;
    if (pattern == null || pattern.isEmpty || bundleId.isEmpty) {
      return false;
    }
    if (pattern == '*') {
      return true;
    }
    if (pattern.endsWith('*')) {
      final prefix = pattern.substring(0, pattern.length - 1);
      return bundleId.startsWith(prefix);
    }
    return pattern == bundleId;
  }

  /// Default provisioning profile file extension (`provisionprofile` for macOS
  /// profiles, `mobileprovision` for iOS/iPadOS profiles).
  String get fileExtension {
    final isMacPlatform = platforms.any((entry) {
      final lower = entry.toLowerCase();
      return lower == 'osx' || lower == 'macos';
    });
    if (isMacPlatform) {
      return 'provisionprofile';
    }
    if (entitlements.containsKey('com.apple.application-identifier') &&
        !entitlements.containsKey('application-identifier')) {
      return 'provisionprofile';
    }
    return 'mobileprovision';
  }

  @override
  String toString() =>
      'ProvisioningProfileInfo(uuid: $uuid, name: $name, '
      'bundleIdPattern: $bundleIdPattern, '
      'expires: ${expirationDate.toIso8601String()})';
}

/// Parses an XML property list produced by `security cms -D -i <profile>`
/// directly via pure-Dart [parsePlistXml] (supporting `<date>` and `<data>`
/// values that `plutil -convert json` rejects).
///
/// Throws a [FormatException] when [xml] is malformed, does not decode to a
/// dictionary, or is missing required fields (`UUID`, `Name`,
/// `ExpirationDate`).
ProvisioningProfileInfo parseProvisioningProfilePlist(String xml) {
  final Object? decoded;
  try {
    decoded = parsePlistXml(xml);
  } on FormatException catch (error) {
    throw FormatException(
      'provisioning profile plist is malformed: ${error.message}',
    );
  }
  if (decoded is! Map<String, Object?>) {
    throw const FormatException(
      'provisioning profile plist must decode to a dictionary',
    );
  }
  return _parseProvisioningProfileMap(decoded);
}

/// Parses a JSON representation of a decoded Apple provisioning profile plist.
///
/// Throws a [FormatException] when [json] is not a JSON object or is missing
/// required fields (`UUID`, `Name`, `ExpirationDate`).
ProvisioningProfileInfo parseProvisioningProfileJson(String json) {
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException catch (error) {
    throw FormatException(
      'provisioning profile JSON is malformed: ${error.message}',
    );
  }
  if (decoded is! Map<String, Object?>) {
    throw const FormatException(
      'provisioning profile JSON must decode to an object',
    );
  }
  return _parseProvisioningProfileMap(decoded);
}

ProvisioningProfileInfo _parseProvisioningProfileMap(
  Map<String, Object?> decoded,
) {
  final uuid = _requireNonEmptyString(decoded, 'UUID');
  final name = _requireNonEmptyString(decoded, 'Name');

  final rawExpiration = decoded['ExpirationDate'];
  final DateTime expirationDate;
  if (rawExpiration is DateTime) {
    expirationDate = rawExpiration.toUtc();
  } else if (rawExpiration is String && rawExpiration.trim().isNotEmpty) {
    final trimmedExpiration = rawExpiration.trim();
    try {
      expirationDate = DateTime.parse(trimmedExpiration).toUtc();
    } on FormatException {
      throw FormatException(
        'provisioning profile has invalid ExpirationDate `$trimmedExpiration`',
      );
    }
  } else {
    throw const FormatException(
      'provisioning profile missing required `ExpirationDate`',
    );
  }

  final teamIds = _stringList(decoded['TeamIdentifier']);
  final appIdPrefixes = _stringList(decoded['ApplicationIdentifierPrefix']);
  final platforms = _stringList(decoded['Platform']);

  final rawEntitlements = decoded['Entitlements'];
  final entitlements = rawEntitlements is Map<String, Object?>
      ? Map<String, Object?>.unmodifiable(rawEntitlements)
      : const <String, Object?>{};

  final rawAppId =
      entitlements['application-identifier'] ??
      entitlements['com.apple.application-identifier'];
  String? bundleIdPattern;
  if (rawAppId is String && rawAppId.trim().isNotEmpty) {
    bundleIdPattern = _stripApplicationIdentifierPrefix(
      rawAppId.trim(),
      [...appIdPrefixes, ...teamIds],
    );
  }

  return ProvisioningProfileInfo(
    uuid: uuid,
    name: name,
    teamIds: teamIds,
    bundleIdPattern: bundleIdPattern,
    expirationDate: expirationDate,
    entitlements: entitlements,
    platforms: platforms,
  );
}

/// Inspects a signed `.mobileprovision` / `.provisionprofile` [profileFile]
/// using `security cms -D -i <file>` and parses the resulting XML plist
/// directly with [parseProvisioningProfilePlist] (no `plutil` conversion or
/// shell invocation).
///
/// Preserves [ExitCode.missingTool] (`3`) if `security` is absent.
Future<ProvisioningProfileInfo> inspectProvisioningProfile(
  VerbContext context,
  File profileFile,
) async {
  if (!profileFile.existsSync()) {
    throw ShipException(
      'provisioning profile `${profileFile.path}` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }

  ensureToolAvailable(
    context,
    'security',
    installHint: 'requires macOS `security` CLI',
  );

  final cmsResult = await context.capture([
    'security',
    'cms',
    '-D',
    '-i',
    profileFile.path,
  ]);
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted while decoding provisioning profile',
    );
  }
  if (cmsResult.exitCode == ExitCode.missingTool) {
    throw const ShipException(
      'macOS `security` CLI not found on PATH',
      exitCode: ExitCode.missingTool,
    );
  }
  if (cmsResult.exitCode != ExitCode.success) {
    final detail = cmsResult.stderr.trim();
    throw ShipException(
      'failed to decode provisioning profile via `security cms -D` '
      '(exit ${cmsResult.exitCode})${detail.isEmpty ? '' : ': $detail'}',
      exitCode: ExitCode.invalidFile,
    );
  }

  try {
    return parseProvisioningProfilePlist(cmsResult.stdout);
  } on FormatException catch (error) {
    throw ShipException(
      'invalid provisioning profile `${p.basename(profileFile.path)}`: '
      '${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
}

/// Active signing resources created by [withAppleSigning] and torn down
/// automatically when its callback exits.
final class AppleSigningSession {
  /// Creates an [AppleSigningSession].
  AppleSigningSession({
    required this.keychainPath,
    required List<String> installedProfilePaths,
    required List<ProvisioningProfileInfo> profiles,
    this.teamId,
    this.p8KeyFile,
    this.ascKeyId,
    this.ascIssuerId,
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

  /// Optional scratch `.p8` file materialized when `ascApiKey` was supplied.
  final File? p8KeyFile;

  /// App Store Connect API Key ID paired with [p8KeyFile], if any.
  final String? ascKeyId;

  /// App Store Connect API Issuer ID paired with [p8KeyFile], if any.
  final String? ascIssuerId;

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
/// provisioning profiles, optionally materializes an App Store Connect `.p8`
/// key, runs [body], and tears everything down in `finally`, whatever [body]
/// did.
///
/// Refuses immediately off macOS (`ShipException` with
/// [ExitCode.invalidFile]).
///
/// Cleanup in `finally` always runs even on exception or interruption:
/// - restores the original user keychain search list;
/// - deletes the ephemeral keychain;
/// - removes ONLY provisioning profile files newly created by this session
///   (pre-existing developer profiles are never overwritten or deleted);
/// - deletes the temporary scratch directory holding `.p12`, WWDR certs, and
///   `.p8` files.
Future<T> withAppleSigning<T>(
  VerbContext context,
  AppleSigningConfig config,
  Future<T> Function(AppleSigningSession session) body, {
  AscApiKey? ascApiKey,
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
  InterruptTeardownRunner? interruptTeardown,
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

    File? p8KeyFile;
    String? ascKeyId;
    String? ascIssuerId;
    if (ascApiKey != null) {
      final resolvedKey = await resolveAscApiKey(
        context,
        ascApiKey,
        host: effectiveHost,
      );
      emitCiMask(context, resolvedKey.privateKeyPem, host: effectiveHost);
      secretsToRedact.add(resolvedKey.privateKeyPem);
      p8KeyFile = await resolvedKey.materializeP8(
        context,
        scratchDir,
        host: effectiveHost,
      );
      ascKeyId = resolvedKey.keyId;
      ascIssuerId = resolvedKey.issuerId;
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
      if (!_safeProfileUuid.hasMatch(info.uuid)) {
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
      final ext = _resolveProfileExtension(source, info);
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
        ..._securityImportTrustedTools,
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
          ..._securityImportTrustedTools,
        ], action: 'import installer certificate into ephemeral keychain');
      }

      for (final wwdrFile in wwdrFiles) {
        await runSecurity([
          'import',
          wwdrFile.path,
          '-k',
          keychainPath,
          ..._securityImportTrustedTools,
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
        p8KeyFile: p8KeyFile,
        ascKeyId: ascKeyId,
        ascIssuerId: ascIssuerId,
        signingIdentity: config.signingIdentity,
        installerIdentity: config.installerIdentity,
      );

      return await body(session);
    } finally {
      // Unconditional teardown: every cleanup step runs independently even on
      // exceptions or Ctrl-C / SIGTERM interruption (using runTeardownCommand
      // so interrupted VerbContext short-circuits cannot leak the keychain).
      if (searchListModified && originalKeychains != null) {
        try {
          await runTeardownCommand(
            context,
            [
              'security',
              'list-keychains',
              '-d',
              'user',
              '-s',
              ...originalKeychains,
            ],
            interruptTeardown: interruptTeardown,
          );
        } on Object {
          // Best-effort restore of user keychain search list.
        }
      }
      if (keychainCreated || File(keychainPath).existsSync()) {
        try {
          await runTeardownCommand(
            context,
            ['security', 'delete-keychain', keychainPath],
            interruptTeardown: interruptTeardown,
          );
        } on Object {
          // Best-effort deletion of ephemeral keychain.
        }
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

/// Parses the output of `security list-keychains -d user` into a list of
/// unquoted keychain file paths.
List<String> parseKeychainSearchList(String output) {
  final result = <String>[];
  final seen = <String>{};
  for (final rawLine in LineSplitter.split(output)) {
    var line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    if (line.length >= 2 && line.startsWith('"') && line.endsWith('"')) {
      line = line.substring(1, line.length - 1);
    }
    if (line.isNotEmpty && seen.add(line)) {
      result.add(line);
    }
  }
  return result;
}

/// Generates an Xcode 15.4+ `ExportOptions.plist` XML document with strict XML
/// entity escaping.
///
/// Emits `<key>destination</key><string>export</string>`, omits manual-only
/// keys (`provisioningProfiles`, `signingCertificate`) when [signingStyle] is
/// `'automatic'`, and fails pre-flight with [ExitCode.invalidFile] when
/// [signingStyle] is `'manual'` and [provisioningProfiles] is empty.
String buildExportOptionsPlist({
  required AppleExportMethod method,
  required String teamId,
  Map<String, String> provisioningProfiles = const {},
  String signingStyle = 'manual',
  String? signingCertificate,
  bool stripSwiftSymbols = true,
  bool uploadSymbols = true,
  bool manageAppVersionAndBuildNumber = false,
}) {
  final trimmedTeamId = teamId.trim();
  if (trimmedTeamId.isEmpty) {
    throw ArgumentError.value(teamId, 'teamId', 'must not be empty');
  }
  final trimmedStyle = signingStyle.trim();
  if (trimmedStyle.isEmpty) {
    throw ArgumentError.value(
      signingStyle,
      'signingStyle',
      'must not be empty',
    );
  }
  final lowerStyle = trimmedStyle.toLowerCase();
  final isAutomatic = lowerStyle == 'automatic';
  if (lowerStyle == 'manual' && provisioningProfiles.isEmpty) {
    throw const ShipException(
      'ExportOptions.plist with manual signingStyle requires at least one '
      'provisioningProfiles entry',
      exitCode: ExitCode.invalidFile,
    );
  }

  final escapedMethod = escapeXmlStrict(
    _xcode154ExportMethod(method),
    fieldName: 'method',
  );
  final escapedStyle = escapeXmlStrict(trimmedStyle, fieldName: 'signingStyle');
  final escapedTeamId = escapeXmlStrict(trimmedTeamId, fieldName: 'teamId');

  final buf = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln(
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
      '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    )
    ..writeln('<plist version="1.0">')
    ..writeln('<dict>')
    ..writeln('  <key>destination</key>')
    ..writeln('  <string>export</string>')
    ..writeln('  <key>manageAppVersionAndBuildNumber</key>')
    ..writeln('  ${manageAppVersionAndBuildNumber ? '<true/>' : '<false/>'}')
    ..writeln('  <key>method</key>')
    ..writeln('  <string>$escapedMethod</string>');

  if (!isAutomatic) {
    if (provisioningProfiles.isNotEmpty) {
      final sortedKeys = provisioningProfiles.keys.toList()..sort();
      buf
        ..writeln('  <key>provisioningProfiles</key>')
        ..writeln('  <dict>');
      for (final bundleId in sortedKeys) {
        final profileValue = provisioningProfiles[bundleId]!;
        final escapedBundle = escapeXmlStrict(
          bundleId,
          fieldName: 'provisioningProfiles key',
        );
        final escapedProfile = escapeXmlStrict(
          profileValue,
          fieldName: 'provisioningProfiles[$bundleId]',
        );
        buf
          ..writeln('    <key>$escapedBundle</key>')
          ..writeln('    <string>$escapedProfile</string>');
      }
      buf.writeln('  </dict>');
    }

    if (signingCertificate != null && signingCertificate.trim().isNotEmpty) {
      final escapedCert = escapeXmlStrict(
        signingCertificate.trim(),
        fieldName: 'signingCertificate',
      );
      buf
        ..writeln('  <key>signingCertificate</key>')
        ..writeln('  <string>$escapedCert</string>');
    }
  }

  buf
    ..writeln('  <key>signingStyle</key>')
    ..writeln('  <string>$escapedStyle</string>')
    ..writeln('  <key>stripSwiftSymbols</key>')
    ..writeln('  ${stripSwiftSymbols ? '<true/>' : '<false/>'}')
    ..writeln('  <key>teamID</key>')
    ..writeln('  <string>$escapedTeamId</string>')
    ..writeln('  <key>uploadSymbols</key>')
    ..writeln('  ${uploadSymbols ? '<true/>' : '<false/>'}')
    ..writeln('</dict>')
    ..writeln('</plist>');

  return buf.toString();
}

/// `method` value for Xcode 15.4+, where `ad-hoc` is `release-testing` and
/// `development` is `debugging` (the old names are deprecated aliases).
///
/// Source: `flutter_tools` `build_ios.dart`
/// (`_getVersionAppropriateExportMethod`) applies this mapping for Xcode >=
/// 15.4; Apple's distribution UI names the same options "Release Testing" and
/// "Debugging".
String _xcode154ExportMethod(AppleExportMethod method) => switch (method) {
  AppleExportMethod.adHoc => 'release-testing',
  AppleExportMethod.development => 'debugging',
  _ => method.plistValue,
};

String _requireNonEmptyString(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('provisioning profile missing required `$key`');
  }
  return value.trim();
}

List<String> _stringList(Object? value) {
  if (value is! List<Object?>) {
    return const [];
  }
  return [
    for (final item in value)
      if (item is String && item.trim().isNotEmpty) item.trim(),
  ];
}

String _stripApplicationIdentifierPrefix(String raw, List<String> prefixes) {
  for (final prefix in prefixes) {
    final token = '$prefix.';
    if (prefix.isNotEmpty && raw.startsWith(token)) {
      return raw.substring(token.length);
    }
  }
  return raw;
}

String _resolveProfileExtension(
  SecretSource source,
  ProvisioningProfileInfo info,
) {
  if (source case FileSecret(:final path)) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.provisionprofile')) {
      return 'provisionprofile';
    }
    if (lower.endsWith('.mobileprovision')) {
      return 'mobileprovision';
    }
  }
  return info.fileExtension;
}
