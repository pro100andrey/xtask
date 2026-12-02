/// Apple (iOS and macOS) build, inside-out code signing, DMG/PKG packaging,
/// notarization, stapling, and offline artifact verification.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'apple_config.dart';
import 'apple_signing.dart';
import 'asc_auth.dart';
import 'platform.dart';
import 'secret.dart';
import 'version.dart';
import 'zip.dart';

/// Archive format produced by [buildMacosDmg] / [appleBuildMacosDmg].
enum MacosArchiveFormat {
  /// Compressed disk image created with `hdiutil create` and signed with
  /// `codesign`.
  dmg,

  /// ZIP archive created with `ditto -c -k --keepParent` for direct
  /// distribution or `notarytool` submission.
  zip,
}

/// Summary produced by [verifyAppleArtifact].
final class AppleArtifactVerification {
  /// Creates an [AppleArtifactVerification].
  const AppleArtifactVerification({
    required this.artifactPath,
    this.appBundleName,
    this.bundleId,
    this.shortVersion,
    this.bundleVersion,
    this.hasEmbeddedProvisioningProfile = false,
    this.codesignVerified = false,
  });

  /// Resolved filesystem path of the verified artifact.
  final String artifactPath;

  /// Discovered `.app` bundle directory name (for `.ipa` and `.app`).
  final String? appBundleName;

  /// `CFBundleIdentifier` parsed from an XML `Info.plist`, if available.
  final String? bundleId;

  /// `CFBundleShortVersionString` parsed from an XML `Info.plist`, if
  /// available.
  final String? shortVersion;

  /// `CFBundleVersion` parsed from an XML `Info.plist`, if available.
  final String? bundleVersion;

  /// Whether `Payload/*.app/embedded.mobileprovision` was present (`.ipa`).
  final bool hasEmbeddedProvisioningProfile;

  /// Whether macOS code signature verification succeeded (`checkCodesign`).
  final bool codesignVerified;
}

const _nestedBundleExtensions = <String>{
  '.framework',
  '.appex',
  '.xpc',
  '.app',
  '.bundle',
  '.plugin',
};

const _nonExecutableResourceExtensions = <String>{
  '.plist',
  '.json',
  '.txt',
  '.md',
  '.strings',
  '.stringsdict',
  '.nib',
  '.xib',
  '.storyboardc',
  '.car',
  '.icns',
  '.png',
  '.jpg',
  '.jpeg',
  '.gif',
  '.svg',
  '.pdf',
  '.h',
  '.hpp',
  '.modulemap',
  '.swiftmodule',
  '.swiftdoc',
  '.swiftinterface',
  '.tbd',
  '.mobileprovision',
  '.provisionprofile',
  '.xml',
  '.yaml',
  '.yml',
};

final _ipaInfoPlistPattern = RegExp(r'^Payload/([^/]+\.app)/Info\.plist$');
final _safeNotarySubmissionId = RegExp(r'^[A-Za-z0-9-]+$');

/// Builds an iOS `.ipa` archive for [app], optionally installing signing
/// credentials via [withAppleSigning] when [AppleApp.signing] is configured.
///
/// Writes an Xcode 15.4+ `ExportOptions.plist` into a scratch directory and
/// invokes `flutter build ipa --release --export-options-plist=<path>` (or
/// `xcodebuild archive` + `xcodebuild -exportArchive` when [useXcodebuild] is
/// `true`).
Future<int> buildIosIpa(
  VerbContext context,
  AppleApp app, {
  AppVersion? version,
  BuildNumberSource? buildNumber,
  String? flavor,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  bool useXcodebuild = false,
  String configuration = 'Release',
  String? archivePath,
  String? exportPath,
  Map<String, String>? provisioningProfiles,
  String? signingStyle,
  bool stripSwiftSymbols = true,
  bool uploadSymbols = true,
  bool manageAppVersionAndBuildNumber = false,
  List<String> extraArgs = const [],
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) async {
  try {
    if (app.platform != ApplePlatform.ios) {
      throw ShipException(
        'buildIosIpa requires ApplePlatform.ios, got ${app.platform.name}',
        exitCode: ExitCode.invalidFile,
      );
    }
    final effectiveHost = host ?? ShipHost.current();
    if (!effectiveHost.isMacOS) {
      throw ShipException(
        'iOS IPA builds require macOS '
        '(current host: ${effectiveHost.operatingSystem})',
      );
    }

    final projectDirectory = _resolveProjectDirectory(context, app.projectDir);
    _validateFlutterBuildFlags(
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
    );

    final effectiveVersion = await _resolveOptionalVersion(
      context,
      directory: app.projectDir,
      version: version,
      buildNumber: buildNumber,
      host: effectiveHost,
    );
    final effectiveFlavor = _nonEmptyOrNull(flavor ?? app.flavor);
    final effectiveSigningStyle =
        signingStyle ??
        ((app.signing != null || (provisioningProfiles?.isNotEmpty ?? false))
            ? 'manual'
            : 'automatic');
    if (app.teamId.trim().isEmpty &&
        (app.signing?.teamId?.trim().isEmpty ?? true)) {
      throw const ShipException(
        'AppleApp.teamId must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (effectiveSigningStyle.trim().isEmpty) {
      throw const ShipException(
        'signingStyle must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }

    Future<int> runBuild(
      AppleSigningSession? session,
    ) => context.withScratchDir((scratch) async {
      final profileMap = _resolveExportProfiles(
        explicit: provisioningProfiles,
        session: session,
        bundleId: app.bundleId,
      );
      final exportOptionsXml = buildExportOptionsPlist(
        method: app.exportMethod,
        teamId: session?.teamId ?? app.teamId,
        provisioningProfiles: profileMap,
        signingStyle: effectiveSigningStyle,
        signingCertificate:
            session?.signingIdentity ?? app.signing?.signingIdentity,
        stripSwiftSymbols: stripSwiftSymbols,
        uploadSymbols: uploadSymbols,
        manageAppVersionAndBuildNumber: manageAppVersionAndBuildNumber,
      );
      final plistFile = File(p.join(scratch.path, 'ExportOptions.plist'))
        ..writeAsStringSync(exportOptionsXml, flush: true);

      if (!useXcodebuild) {
        final argv = <String>[
          'flutter',
          'build',
          'ipa',
          '--release',
          '--export-options-plist=${plistFile.path}',
          ..._flutterCommonBuildArgs(
            version: effectiveVersion,
            flavor: effectiveFlavor,
            obfuscate: obfuscate,
            splitDebugInfo: splitDebugInfo,
            dartDefines: dartDefines,
            dartDefineFromFile: dartDefineFromFile,
            extraArgs: extraArgs,
          ),
        ];
        return _runStep(
          context,
          argv,
          workingDirectory: app.projectDir,
          description: 'flutter build ipa',
        );
      }

      final scheme = _nonEmptyOrNull(app.scheme) ?? effectiveFlavor ?? 'Runner';
      final workspace =
          _nonEmptyOrNull(app.workspace) ?? 'ios/Runner.xcworkspace';
      final resolvedArchivePath = archivePath == null
          ? p.join(scratch.path, '$scheme.xcarchive')
          : _resolveWritablePath(context, archivePath);
      final resolvedExportPath = exportPath == null
          ? p.join(projectDirectory.path, 'build', 'ios', 'ipa')
          : _resolveWritablePath(context, exportPath);

      final effectiveTeamId = session?.teamId ?? app.teamId;
      final effectiveIdentity =
          session?.signingIdentity ?? app.signing?.signingIdentity;
      final xcodeSignStyle = effectiveSigningStyle == 'manual'
          ? 'Manual'
          : 'Automatic';
      final archiveArgv = <String>[
        'xcodebuild',
        if (workspace.endsWith('.xcodeproj')) ...[
          '-project',
          workspace,
        ] else ...[
          '-workspace',
          workspace,
        ],
        '-scheme',
        scheme,
        '-configuration',
        configuration,
        '-destination',
        'generic/platform=iOS',
        '-archivePath',
        resolvedArchivePath,
        if (effectiveVersion != null) ...[
          'MARKETING_VERSION=${effectiveVersion.iosShortVersion}',
          'CURRENT_PROJECT_VERSION=${effectiveVersion.iosBundleVersion}',
        ],
        if (app.signing != null) ...[
          'DEVELOPMENT_TEAM=$effectiveTeamId',
          'CODE_SIGN_STYLE=$xcodeSignStyle',
          if (effectiveIdentity != null && effectiveIdentity.trim().isNotEmpty)
            'CODE_SIGN_IDENTITY=${effectiveIdentity.trim()}',
        ],
        ...extraArgs,
        'archive',
      ];

      final archiveCode = await _runStep(
        context,
        archiveArgv,
        workingDirectory: app.projectDir,
        description: 'xcodebuild archive',
      );
      if (archiveCode != ExitCode.success) {
        return archiveCode;
      }

      final exportArgv = <String>[
        'xcodebuild',
        '-exportArchive',
        '-archivePath',
        resolvedArchivePath,
        '-exportPath',
        resolvedExportPath,
        '-exportOptionsPlist',
        plistFile.path,
      ];
      return _runStep(
        context,
        exportArgv,
        workingDirectory: app.projectDir,
        description: 'xcodebuild -exportArchive',
      );
    }, prefix: 'xtask_ios_ipa_');

    if (app.signing case final signing?) {
      return await withAppleSigning(
        context,
        signing,
        runBuild,
        ascApiKey: app.ascApiKey,
        host: effectiveHost,
        homeDirectory: homeDirectory,
        now: now,
      );
    }
    return await runBuild(null);
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
}

/// `do:` verb wrapping [buildIosIpa].
Verb appleBuildIpa(
  AppleApp app, {
  AppVersion? version,
  BuildNumberSource? buildNumber,
  String? flavor,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  bool useXcodebuild = false,
  String configuration = 'Release',
  String? archivePath,
  String? exportPath,
  Map<String, String>? provisioningProfiles,
  String? signingStyle,
  bool stripSwiftSymbols = true,
  bool uploadSymbols = true,
  bool manageAppVersionAndBuildNumber = false,
  List<String> extraArgs = const [],
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) =>
    (context) => buildIosIpa(
      context,
      app,
      version: version,
      buildNumber: buildNumber,
      flavor: flavor,
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
      useXcodebuild: useXcodebuild,
      configuration: configuration,
      archivePath: archivePath,
      exportPath: exportPath,
      provisioningProfiles: provisioningProfiles,
      signingStyle: signingStyle,
      stripSwiftSymbols: stripSwiftSymbols,
      uploadSymbols: uploadSymbols,
      manageAppVersionAndBuildNumber: manageAppVersionAndBuildNumber,
      extraArgs: extraArgs,
      host: host,
      homeDirectory: homeDirectory,
      now: now,
    );

/// Signs a macOS `.app` bundle strictly inside-out (deepest nested binaries
/// and sub-bundles first, outer `.app` bundle last) without ever passing
/// `--deep`.
///
/// Walks [appBundle] with `followLinks: false`, signs nested `.dylib`, `.so`,
/// helper binaries, `.framework`, `.appex`, `.xpc`, `.bundle`, `.plugin`, and
/// nested `.app` bundles deepest-first, and finally signs [appBundle] itself
/// with `--force --timestamp` (plus `--options runtime` when
/// [hardenedRuntime] is `true`, and optional `--entitlements` / `--keychain`).
Future<void> codesignInsideOut(
  VerbContext context,
  Directory appBundle, {
  required String identity,
  String? keychainPath,
  String? entitlementsPath,
  bool hardenedRuntime = true,
  ShipHost? host,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isMacOS) {
    throw ShipException(
      'macOS codesigning requires macOS '
      '(current host: ${effectiveHost.operatingSystem})',
    );
  }
  final trimmedIdentity = identity.trim();
  if (trimmedIdentity.isEmpty) {
    throw const ShipException(
      'codesign identity must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (!appBundle.existsSync()) {
    throw ShipException(
      'macOS app bundle `${appBundle.path}` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  final trimmedEntitlements = _nonEmptyOrNull(entitlementsPath);
  if (trimmedEntitlements != null && !File(trimmedEntitlements).existsSync()) {
    throw ShipException(
      'entitlements file `$trimmedEntitlements` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  final trimmedKeychain = _nonEmptyOrNull(keychainPath);

  final nestedTargets = _collectNestedSignTargets(appBundle);

  Future<void> signPath(String targetPath, {String? entitlements}) async {
    if (context.isInterrupted) {
      throw const ShipException('interrupted during codesign');
    }
    final argv = <String>[
      'codesign',
      '--force',
      '--sign',
      trimmedIdentity,
      '--timestamp',
      if (hardenedRuntime) ...['--options', 'runtime'],
      if (entitlements != null) ...['--entitlements', entitlements],
      if (trimmedKeychain != null) ...['--keychain', trimmedKeychain],
      targetPath,
    ];
    final result = await context.capture(argv);
    if (context.isInterrupted) {
      throw const ShipException('interrupted during codesign');
    }
    if (result.exitCode == ExitCode.missingTool) {
      throw const ShipException(
        'macOS `codesign` CLI not found on PATH',
        exitCode: ExitCode.missingTool,
      );
    }
    if (result.exitCode != ExitCode.success) {
      final detail = result.stderr.trim();
      throw ShipException(
        '`codesign` failed for `${p.basename(targetPath)}` '
        '(exit ${result.exitCode})${detail.isEmpty ? '' : ': $detail'}',
      );
    }
  }

  for (final target in nestedTargets) {
    await signPath(target.path);
  }
  await signPath(appBundle.path, entitlements: trimmedEntitlements);

  context.log(
    'signed ${nestedTargets.length} nested item(s) and '
    '${p.basename(appBundle.path)} inside-out',
  );
}

/// Builds a Mac App Store installer package (`.pkg`) by building the macOS
/// `.app` (unless [skipBuild] is `true`), optionally code-signing it
/// inside-out, and running
/// `productbuild --component <app> /Applications --sign <installerIdentity>`.
Future<int> buildMacosMasPkg(
  VerbContext context,
  AppleApp app, {
  required String outputPkgPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  String? appBundlePath,
  bool skipBuild = false,
  String? installerIdentity,
  String? signingIdentity,
  String? entitlementsPath,
  bool hardenedRuntime = true,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  List<String> extraBuildArgs = const [],
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) async {
  try {
    if (app.platform != ApplePlatform.macos) {
      throw ShipException(
        'buildMacosMasPkg requires ApplePlatform.macos, got '
        '${app.platform.name}',
        exitCode: ExitCode.invalidFile,
      );
    }
    final effectiveHost = host ?? ShipHost.current();
    if (!effectiveHost.isMacOS) {
      throw ShipException(
        'macOS .pkg builds require macOS '
        '(current host: ${effectiveHost.operatingSystem})',
      );
    }

    final projectDirectory = _resolveProjectDirectory(context, app.projectDir);
    final effectiveInstallerIdentity = _nonEmptyOrNull(
      installerIdentity ?? app.signing?.installerIdentity,
    );
    if (effectiveInstallerIdentity == null) {
      throw const ShipException(
        'macOS App Store .pkg requires an installerIdentity '
        '(for example "3rd Party Mac Developer Installer: ...")',
        exitCode: ExitCode.invalidFile,
      );
    }

    final resolvedOutputPkg = _resolveWritablePath(context, outputPkgPath);
    final resolvedEntitlements = entitlementsPath == null
        ? null
        : _resolveExistingFilePath(context, entitlementsPath, 'entitlements');

    if (!skipBuild) {
      _validateFlutterBuildFlags(
        obfuscate: obfuscate,
        splitDebugInfo: splitDebugInfo,
        dartDefines: dartDefines,
        dartDefineFromFile: dartDefineFromFile,
      );
    }

    final effectiveVersion = await _resolveOptionalVersion(
      context,
      directory: app.projectDir,
      version: version,
      buildNumber: buildNumber,
      host: effectiveHost,
    );

    Future<int> runBuild(AppleSigningSession? session) async {
      if (!skipBuild) {
        final buildArgv = <String>[
          'flutter',
          'build',
          'macos',
          '--release',
          ..._flutterCommonBuildArgs(
            version: effectiveVersion,
            flavor: _nonEmptyOrNull(app.flavor),
            obfuscate: obfuscate,
            splitDebugInfo: splitDebugInfo,
            dartDefines: dartDefines,
            dartDefineFromFile: dartDefineFromFile,
            extraArgs: extraBuildArgs,
          ),
        ];
        final buildCode = await _runStep(
          context,
          buildArgv,
          workingDirectory: app.projectDir,
          description: 'flutter build macos',
        );
        if (buildCode != ExitCode.success) {
          return buildCode;
        }
      }

      final appBundle = _locateMacosAppBundle(
        context,
        projectDirectory: projectDirectory,
        explicitPath: appBundlePath,
      );

      final effectiveSigningIdentity = _nonEmptyOrNull(
        signingIdentity ??
            session?.signingIdentity ??
            app.signing?.signingIdentity,
      );
      if (effectiveSigningIdentity != null) {
        await codesignInsideOut(
          context,
          appBundle,
          identity: effectiveSigningIdentity,
          keychainPath: session?.keychainPath,
          entitlementsPath: resolvedEntitlements,
          hardenedRuntime: hardenedRuntime,
          host: effectiveHost,
        );
      }

      File(resolvedOutputPkg).parent.createSync(recursive: true);
      final productbuildArgv = <String>[
        'productbuild',
        '--component',
        appBundle.path,
        '/Applications',
        '--sign',
        effectiveInstallerIdentity,
        if (session != null) ...['--keychain', session.keychainPath],
        resolvedOutputPkg,
      ];
      return _runStep(
        context,
        productbuildArgv,
        workingDirectory: app.projectDir,
        description: 'productbuild',
      );
    }

    if (app.signing case final signing?) {
      return await withAppleSigning(
        context,
        signing,
        runBuild,
        ascApiKey: app.ascApiKey,
        host: effectiveHost,
        homeDirectory: homeDirectory,
        now: now,
      );
    }
    return await runBuild(null);
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
}

/// `do:` verb wrapping [buildMacosMasPkg].
Verb appleBuildMacosPkg(
  AppleApp app, {
  required String outputPkgPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  String? appBundlePath,
  bool skipBuild = false,
  String? installerIdentity,
  String? signingIdentity,
  String? entitlementsPath,
  bool hardenedRuntime = true,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  List<String> extraBuildArgs = const [],
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) =>
    (context) => buildMacosMasPkg(
      context,
      app,
      outputPkgPath: outputPkgPath,
      version: version,
      buildNumber: buildNumber,
      appBundlePath: appBundlePath,
      skipBuild: skipBuild,
      installerIdentity: installerIdentity,
      signingIdentity: signingIdentity,
      entitlementsPath: entitlementsPath,
      hardenedRuntime: hardenedRuntime,
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
      extraBuildArgs: extraBuildArgs,
      host: host,
      homeDirectory: homeDirectory,
      now: now,
    );

/// Builds and signs a direct-distribution macOS `.dmg` (via `codesignInsideOut`
/// + `hdiutil create` + `codesign` on the `.dmg`) or `.zip` (via
/// `codesignInsideOut` + `ditto -c -k --keepParent`).
Future<int> buildMacosDmg(
  VerbContext context,
  AppleApp app, {
  required String outputPath,
  MacosArchiveFormat? format,
  String? volumeName,
  bool includeApplicationsSymlink = true,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  String? appBundlePath,
  bool skipBuild = false,
  String? signingIdentity,
  String? entitlementsPath,
  bool hardenedRuntime = true,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  List<String> extraBuildArgs = const [],
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) async {
  try {
    if (app.platform != ApplePlatform.macos) {
      throw ShipException(
        'buildMacosDmg requires ApplePlatform.macos, got ${app.platform.name}',
        exitCode: ExitCode.invalidFile,
      );
    }
    final effectiveHost = host ?? ShipHost.current();
    if (!effectiveHost.isMacOS) {
      throw ShipException(
        'macOS DMG/ZIP builds require macOS '
        '(current host: ${effectiveHost.operatingSystem})',
      );
    }

    final projectDirectory = _resolveProjectDirectory(context, app.projectDir);
    final effectiveFormat =
        format ??
        (outputPath.toLowerCase().endsWith('.zip')
            ? MacosArchiveFormat.zip
            : MacosArchiveFormat.dmg);
    final resolvedOutput = _resolveWritablePath(context, outputPath);
    final resolvedEntitlements = entitlementsPath == null
        ? null
        : _resolveExistingFilePath(context, entitlementsPath, 'entitlements');

    final effectiveSigningIdentity = _nonEmptyOrNull(
      signingIdentity ?? app.signing?.signingIdentity,
    );
    if (effectiveSigningIdentity == null) {
      throw const ShipException(
        'macOS DMG/ZIP build requires a signingIdentity '
        '(for example "Developer ID Application: ...")',
        exitCode: ExitCode.invalidFile,
      );
    }

    if (!skipBuild) {
      _validateFlutterBuildFlags(
        obfuscate: obfuscate,
        splitDebugInfo: splitDebugInfo,
        dartDefines: dartDefines,
        dartDefineFromFile: dartDefineFromFile,
      );
    }

    final effectiveVersion = await _resolveOptionalVersion(
      context,
      directory: app.projectDir,
      version: version,
      buildNumber: buildNumber,
      host: effectiveHost,
    );

    Future<int> runBuild(AppleSigningSession? session) async {
      if (!skipBuild) {
        final buildArgv = <String>[
          'flutter',
          'build',
          'macos',
          '--release',
          ..._flutterCommonBuildArgs(
            version: effectiveVersion,
            flavor: _nonEmptyOrNull(app.flavor),
            obfuscate: obfuscate,
            splitDebugInfo: splitDebugInfo,
            dartDefines: dartDefines,
            dartDefineFromFile: dartDefineFromFile,
            extraArgs: extraBuildArgs,
          ),
        ];
        final buildCode = await _runStep(
          context,
          buildArgv,
          workingDirectory: app.projectDir,
          description: 'flutter build macos',
        );
        if (buildCode != ExitCode.success) {
          return buildCode;
        }
      }

      final appBundle = _locateMacosAppBundle(
        context,
        projectDirectory: projectDirectory,
        explicitPath: appBundlePath,
      );

      await codesignInsideOut(
        context,
        appBundle,
        identity: effectiveSigningIdentity,
        keychainPath: session?.keychainPath,
        entitlementsPath: resolvedEntitlements,
        hardenedRuntime: hardenedRuntime,
        host: effectiveHost,
      );

      File(resolvedOutput).parent.createSync(recursive: true);

      switch (effectiveFormat) {
        case MacosArchiveFormat.zip:
          return _runStep(
            context,
            [
              'ditto',
              '-c',
              '-k',
              '--keepParent',
              appBundle.path,
              resolvedOutput,
            ],
            workingDirectory: app.projectDir,
            description: 'ditto zip archive',
          );

        case MacosArchiveFormat.dmg:
          final resolvedVolName =
              _nonEmptyOrNull(volumeName) ??
              p.basenameWithoutExtension(appBundle.path);
          return context.withScratchDir((scratch) async {
            final stageDir = Directory(p.join(scratch.path, 'dmg_stage'))
              ..createSync();
            final stagedAppPath = p.join(
              stageDir.path,
              p.basename(appBundle.path),
            );
            final copyCode = await _runStep(
              context,
              ['ditto', appBundle.path, stagedAppPath],
              workingDirectory: app.projectDir,
              description: 'ditto stage app for DMG',
            );
            if (copyCode != ExitCode.success) {
              return copyCode;
            }
            if (includeApplicationsSymlink) {
              try {
                Link(
                  p.join(stageDir.path, 'Applications'),
                ).createSync('/Applications');
              } on FileSystemException {
                // On non-POSIX test hosts without symlink privileges, proceed
                // without the convenience symlink.
              }
            }
            final hdiutilCode = await _runStep(
              context,
              [
                'hdiutil',
                'create',
                '-volname',
                resolvedVolName,
                '-srcfolder',
                stageDir.path,
                '-ov',
                '-format',
                'UDZO',
                resolvedOutput,
              ],
              workingDirectory: app.projectDir,
              description: 'hdiutil create',
            );
            if (hdiutilCode != ExitCode.success) {
              return hdiutilCode;
            }

            final signDmgArgv = <String>[
              'codesign',
              '--force',
              '--sign',
              effectiveSigningIdentity,
              '--timestamp',
              if (session != null) ...['--keychain', session.keychainPath],
              resolvedOutput,
            ];
            return _runStep(
              context,
              signDmgArgv,
              workingDirectory: app.projectDir,
              description: 'codesign DMG',
            );
          }, prefix: 'xtask_macos_dmg_');
      }
    }

    if (app.signing case final signing?) {
      return await withAppleSigning(
        context,
        signing,
        runBuild,
        ascApiKey: app.ascApiKey,
        host: effectiveHost,
        homeDirectory: homeDirectory,
        now: now,
      );
    }
    return await runBuild(null);
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
}

/// `do:` verb wrapping [buildMacosDmg].
Verb appleBuildMacosDmg(
  AppleApp app, {
  required String outputPath,
  MacosArchiveFormat? format,
  String? volumeName,
  bool includeApplicationsSymlink = true,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  String? appBundlePath,
  bool skipBuild = false,
  String? signingIdentity,
  String? entitlementsPath,
  bool hardenedRuntime = true,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  List<String> extraBuildArgs = const [],
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) =>
    (context) => buildMacosDmg(
      context,
      app,
      outputPath: outputPath,
      format: format,
      volumeName: volumeName,
      includeApplicationsSymlink: includeApplicationsSymlink,
      version: version,
      buildNumber: buildNumber,
      appBundlePath: appBundlePath,
      skipBuild: skipBuild,
      signingIdentity: signingIdentity,
      entitlementsPath: entitlementsPath,
      hardenedRuntime: hardenedRuntime,
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
      extraBuildArgs: extraBuildArgs,
      host: host,
      homeDirectory: homeDirectory,
      now: now,
    );

/// Submits a macOS artifact (`.dmg`, `.pkg`, or `.zip`) to Apple's Notary
/// service via `xcrun notarytool submit --wait --output-format json`, fetches
/// diagnostic logs on `Invalid` status, staples and validates via
/// `xcrun stapler` when [NotarizationOptions.staple] is `true`, and optionally
/// runs `spctl --assess` when [NotarizationOptions.assess] is `true`.
///
/// If notarization succeeds (`Accepted`) and a subsequent staple, validate, or
/// Gatekeeper assessment step fails, returns [ExitCode.continuationFailed]
/// (`4`) so callers know the artifact was notarized on Apple's servers.
Future<int> notarizeMacos(
  VerbContext context,
  String artifactPath,
  NotarizationOptions options, {
  String? stapleTargetPath,
  ShipHost? host,
}) async {
  try {
    final effectiveHost = host ?? ShipHost.current();
    if (!effectiveHost.isMacOS) {
      throw ShipException(
        'macOS notarization requires macOS '
        '(current host: ${effectiveHost.operatingSystem})',
      );
    }

    final resolvedArtifact = _resolveExistingArtifactPath(
      context,
      artifactPath,
    );
    final resolvedStapleTarget = stapleTargetPath == null
        ? resolvedArtifact
        : _resolveExistingArtifactPath(context, stapleTargetPath);

    final trimmedProfile = _nonEmptyOrNull(options.keychainProfile);
    if (options.ascApiKey == null && trimmedProfile == null) {
      throw const ShipException(
        'notarization requires either NotarizationOptions.ascApiKey or '
        'NotarizationOptions.keychainProfile',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (trimmedProfile != null && trimmedProfile.startsWith('-')) {
      throw ShipException(
        'invalid notarytool keychain profile `$trimmedProfile`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (options.timeout != null && options.timeout! <= Duration.zero) {
      throw const ShipException(
        'notarization timeout must be positive',
        exitCode: ExitCode.invalidFile,
      );
    }

    return await context.withScratchDir((scratch) async {
      final secretsToRedact = <String>[];
      final List<String> authArgs;
      if (options.ascApiKey case final apiKey?) {
        final resolvedKey = await resolveAscApiKey(
          context,
          apiKey,
          host: effectiveHost,
        );
        emitCiMask(context, resolvedKey.privateKeyPem, host: effectiveHost);
        secretsToRedact.add(resolvedKey.privateKeyPem);
        final p8File = await resolvedKey.materializeP8(
          context,
          scratch,
          host: effectiveHost,
        );
        authArgs = <String>[
          '--key',
          p8File.path,
          '--key-id',
          resolvedKey.keyId,
          '--issuer',
          resolvedKey.issuerId,
        ];
      } else {
        authArgs = <String>['--keychain-profile', trimmedProfile!];
      }

      final submitArgv = <String>[
        'xcrun',
        'notarytool',
        'submit',
        resolvedArtifact,
        ...authArgs,
        '--wait',
        if (options.timeout case final timeout?) ...[
          '--timeout',
          '${_formatNotaryTimeoutSeconds(timeout)}s',
        ],
        '--output-format',
        'json',
      ];

      final submitResult = await context.capture(
        submitArgv,
        timeout: options.timeout,
      );
      if (context.isInterrupted) {
        context.log('interrupted during macOS notarization');
        return ExitCode.taskFailed;
      }
      if (submitResult.exitCode == ExitCode.missingTool) {
        context.log('macOS `xcrun` CLI not found on PATH');
        return ExitCode.missingTool;
      }

      final parsed = _tryDecodeJsonMap(submitResult.stdout);
      final submissionId = _nonEmptyOrNull(
        parsed?['id'] is String ? parsed!['id']! as String : null,
      );
      final status = _nonEmptyOrNull(
        parsed?['status'] is String ? parsed!['status']! as String : null,
      );
      final message = _nonEmptyOrNull(
        parsed?['message'] is String ? parsed!['message']! as String : null,
      );

      if (status != null && status.toLowerCase() != 'accepted') {
        context.log(
          'notarization failed with status `$status`'
          '${submissionId == null ? '' : ' (id: $submissionId)'}'
          '${message == null ? '' : ': $message'}',
        );
        if (submissionId != null &&
            _safeNotarySubmissionId.hasMatch(submissionId)) {
          await _logNotaryDiagnostics(
            context,
            submissionId: submissionId,
            authArgs: authArgs,
            secretsToRedact: secretsToRedact,
          );
        }
        return ExitCode.taskFailed;
      }

      if (submitResult.exitCode != ExitCode.success || status == null) {
        final stderrText = _redact(submitResult.stderr.trim(), secretsToRedact);
        context.log(
          '`xcrun notarytool submit` failed (exit ${submitResult.exitCode})'
          '${stderrText.isEmpty ? '' : ': $stderrText'}',
        );
        return ExitCode.taskFailed;
      }

      // Notarization is Accepted on Apple's servers; any subsequent failure
      // must return ExitCode.continuationFailed (4).
      context.log(
        'notarization Accepted'
        '${submissionId == null ? '' : ' (id: $submissionId)'}',
      );

      if (options.staple) {
        final stapleCode = await _runContinuationStep(
          context,
          ['xcrun', 'stapler', 'staple', resolvedStapleTarget],
          description: 'xcrun stapler staple',
          submissionId: submissionId,
        );
        if (stapleCode != ExitCode.success) {
          return stapleCode;
        }

        final validateCode = await _runContinuationStep(
          context,
          ['xcrun', 'stapler', 'validate', resolvedStapleTarget],
          description: 'xcrun stapler validate',
          submissionId: submissionId,
        );
        if (validateCode != ExitCode.success) {
          return validateCode;
        }
      }

      if (options.assess) {
        final assessArgv = _spctlAssessArgv(resolvedStapleTarget);
        final assessResult = await context.capture(assessArgv);
        if (context.isInterrupted ||
            assessResult.exitCode != ExitCode.success) {
          final detail = assessResult.stderr.trim();
          context.log(
            'notarization Accepted'
            '${submissionId == null ? '' : ' (id: $submissionId)'}, '
            'but `spctl --assess` failed (exit ${assessResult.exitCode})'
            '${detail.isEmpty ? '' : ': $detail'}',
          );
          return ExitCode.continuationFailed;
        }
      }

      return ExitCode.success;
    }, prefix: 'xtask_notarize_');
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
}

/// `do:` verb wrapping [notarizeMacos].
Verb appleNotarize(
  String artifactPath,
  NotarizationOptions options, {
  String? stapleTargetPath,
  ShipHost? host,
}) =>
    (context) => notarizeMacos(
      context,
      artifactPath,
      options,
      stapleTargetPath: stapleTargetPath,
      host: host,
    );

/// Verifies an Apple distribution artifact (`.ipa`, `.pkg`, `.dmg`, or `.app`).
///
/// For `.ipa` files, inspects the archive offline with [ZipReader], requiring
/// both `Payload/*.app/Info.plist` and `Payload/*.app/embedded.mobileprovision`
/// to exist, and checks [expectedBundleId] and [expectedVersion] whenever
/// `Info.plist` is an XML property list.
///
/// When [checkCodesign] is `true`, additionally verifies code signatures on
/// macOS using `codesign --verify --strict --verbose=2` (or
/// `pkgutil --check-signature` for `.pkg`).
Future<AppleArtifactVerification> verifyAppleArtifact(
  VerbContext context,
  String artifactPath, {
  String? expectedBundleId,
  AppVersion? expectedVersion,
  bool checkCodesign = false,
  ShipHost? host,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  if (expectedVersion != null) {
    try {
      expectedVersion
        ..iosShortVersion
        ..iosBundleVersion;
    } on FormatException catch (error) {
      throw ShipException(
        'invalid expected Apple version `$expectedVersion`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  final resolvedPath = _resolveExistingArtifactPath(context, artifactPath);
  final lower = resolvedPath.toLowerCase();

  String? appBundleName;
  String? bundleId;
  String? shortVersion;
  String? bundleVersion;
  var hasEmbeddedProfile = false;

  if (lower.endsWith('.ipa')) {
    final file = File(resolvedPath);
    if (!file.existsSync() || file.lengthSync() == 0) {
      throw ShipException(
        'IPA artifact `$artifactPath` is missing or empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final ZipReader reader;
    try {
      reader = ZipReader.fromFile(file);
    } on ZipException catch (error) {
      throw ShipException(
        'invalid IPA archive `$artifactPath`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    } on FileSystemException catch (error) {
      throw ShipException(
        'cannot read IPA archive `$artifactPath`: '
        '${error.osError?.message ?? error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }

    String? infoPlistEntryName;
    for (final header in reader.listEntries()) {
      final match = _ipaInfoPlistPattern.firstMatch(header.name);
      if (match != null) {
        appBundleName = match.group(1);
        infoPlistEntryName = header.name;
        break;
      }
    }
    if (appBundleName == null || infoPlistEntryName == null) {
      throw ShipException(
        'IPA archive `$artifactPath` is missing Payload/*.app/Info.plist',
        exitCode: ExitCode.invalidFile,
      );
    }

    final profileEntryName = 'Payload/$appBundleName/embedded.mobileprovision';
    if (!reader.containsEntry(profileEntryName)) {
      throw ShipException(
        'IPA archive `$artifactPath` is missing $profileEntryName',
        exitCode: ExitCode.invalidFile,
      );
    }
    hasEmbeddedProfile = true;

    final ZipEntry? infoEntry;
    try {
      reader.readEntry(profileEntryName);
      infoEntry = reader.readEntry(infoPlistEntryName);
    } on ZipException catch (error) {
      throw ShipException(
        'invalid IPA archive `$artifactPath`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (infoEntry != null) {
      final parsedPlist = _tryParseXmlPlistStrings(infoEntry.bytes);
      if (parsedPlist != null) {
        bundleId = parsedPlist['CFBundleIdentifier'];
        shortVersion = parsedPlist['CFBundleShortVersionString'];
        bundleVersion = parsedPlist['CFBundleVersion'];
        _assertExpectedPlistValues(
          artifactPath: artifactPath,
          bundleId: bundleId,
          shortVersion: shortVersion,
          bundleVersion: bundleVersion,
          expectedBundleId: expectedBundleId,
          expectedVersion: expectedVersion,
        );
      }
    }
  } else if (lower.endsWith('.app')) {
    final dir = Directory(resolvedPath);
    if (!dir.existsSync()) {
      throw ShipException(
        'app bundle `$artifactPath` does not exist',
        exitCode: ExitCode.invalidFile,
      );
    }
    appBundleName = p.basename(resolvedPath);
    final macPlist = File(p.join(resolvedPath, 'Contents', 'Info.plist'));
    final iosPlist = File(p.join(resolvedPath, 'Info.plist'));
    final infoPlistFile = macPlist.existsSync() ? macPlist : iosPlist;
    if (!infoPlistFile.existsSync()) {
      throw ShipException(
        'app bundle `$artifactPath` is missing Info.plist',
        exitCode: ExitCode.invalidFile,
      );
    }
    final parsedPlist = _tryParseXmlPlistStrings(
      infoPlistFile.readAsBytesSync(),
    );
    if (parsedPlist != null) {
      bundleId = parsedPlist['CFBundleIdentifier'];
      shortVersion = parsedPlist['CFBundleShortVersionString'];
      bundleVersion = parsedPlist['CFBundleVersion'];
      _assertExpectedPlistValues(
        artifactPath: artifactPath,
        bundleId: bundleId,
        shortVersion: shortVersion,
        bundleVersion: bundleVersion,
        expectedBundleId: expectedBundleId,
        expectedVersion: expectedVersion,
      );
    }
  } else {
    final file = File(resolvedPath);
    if (!file.existsSync() || file.lengthSync() == 0) {
      throw ShipException(
        'Apple artifact `$artifactPath` is missing or empty',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  var codesignVerified = false;
  if (checkCodesign) {
    if (!effectiveHost.isMacOS) {
      throw ShipException(
        'code signature verification requires macOS '
        '(current host: ${effectiveHost.operatingSystem})',
      );
    }
    if (lower.endsWith('.pkg')) {
      await _verifyCapturedCommand(
        context,
        ['pkgutil', '--check-signature', resolvedPath],
        toolName: 'pkgutil',
        description: 'verify .pkg signature',
      );
    } else if (lower.endsWith('.ipa')) {
      await context.withScratchDir((scratch) async {
        await _verifyCapturedCommand(
          context,
          ['ditto', '-x', '-k', resolvedPath, scratch.path],
          toolName: 'ditto',
          description: 'extract .ipa for signature check',
        );
        final extractedApp = p.join(scratch.path, 'Payload', appBundleName);
        await _verifyCapturedCommand(
          context,
          ['codesign', '--verify', '--strict', '--verbose=2', extractedApp],
          toolName: 'codesign',
          description: 'verify .ipa app signature',
        );
      }, prefix: 'xtask_verify_ipa_');
    } else {
      await _verifyCapturedCommand(
        context,
        ['codesign', '--verify', '--strict', '--verbose=2', resolvedPath],
        toolName: 'codesign',
        description: 'verify code signature',
      );
    }
    codesignVerified = true;
  }

  return AppleArtifactVerification(
    artifactPath: resolvedPath,
    appBundleName: appBundleName,
    bundleId: bundleId,
    shortVersion: shortVersion,
    bundleVersion: bundleVersion,
    hasEmbeddedProvisioningProfile: hasEmbeddedProfile,
    codesignVerified: codesignVerified,
  );
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

final class _SignTarget {
  const _SignTarget({
    required this.path,
    required this.relativePath,
    required this.depth,
    required this.isBundleDir,
  });

  final String path;
  final String relativePath;
  final int depth;
  final bool isBundleDir;
}

List<_SignTarget> _collectNestedSignTargets(Directory appBundle) {
  final rootPath = p.normalize(appBundle.path);
  final mainBundleStem = p.basenameWithoutExtension(rootPath);
  final targets = <_SignTarget>[];

  void walk(Directory dir) {
    final children = dir.listSync(followLinks: false)
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final entity in children) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        continue;
      }
      final rel = p.relative(entity.path, from: rootPath);
      final segments = p.split(rel);
      final depth = segments.length;
      final base = p.basename(entity.path);
      final ext = p.extension(base).toLowerCase();

      if (type == FileSystemEntityType.directory) {
        final childDir = Directory(entity.path);
        walk(childDir);
        if (_nestedBundleExtensions.contains(ext)) {
          targets.add(
            _SignTarget(
              path: entity.path,
              relativePath: rel,
              depth: depth,
              isBundleDir: true,
            ),
          );
        }
      } else if (type == FileSystemEntityType.file) {
        if (_isNestedSignableFile(
          segments: segments,
          base: base,
          ext: ext,
          mainBundleStem: mainBundleStem,
        )) {
          targets.add(
            _SignTarget(
              path: entity.path,
              relativePath: rel,
              depth: depth,
              isBundleDir: false,
            ),
          );
        }
      }
    }
  }

  walk(appBundle);

  // Deepest first; at the same depth, sign standalone files before bundles,
  // then sort lexicographically for deterministic invocation order.
  targets.sort((a, b) {
    final byDepth = b.depth.compareTo(a.depth);
    if (byDepth != 0) {
      return byDepth;
    }
    if (a.isBundleDir != b.isBundleDir) {
      return a.isBundleDir ? 1 : -1;
    }
    return a.relativePath.compareTo(b.relativePath);
  });
  return targets;
}

bool _isNestedSignableFile({
  required List<String> segments,
  required String base,
  required String ext,
  required String mainBundleStem,
}) {
  if (ext == '.dylib' || ext == '.so') {
    return true;
  }
  if (segments.length < 2 || _nonExecutableResourceExtensions.contains(ext)) {
    return false;
  }
  final parentDir = segments[segments.length - 2];
  if (parentDir == 'Helpers') {
    return true;
  }
  // Auxiliary helper executables sitting directly inside the outer app's
  // Contents/MacOS/ directory (excluding the main executable, which is signed
  // with the outer .app bundle).
  if (segments.length == 3 &&
      segments[0] == 'Contents' &&
      segments[1] == 'MacOS' &&
      base != mainBundleStem) {
    return true;
  }
  return false;
}

Map<String, String> _resolveExportProfiles({
  required Map<String, String>? explicit,
  required AppleSigningSession? session,
  required String bundleId,
}) {
  if (explicit != null && explicit.isNotEmpty) {
    return explicit;
  }
  if (session == null || session.profiles.isEmpty) {
    return const {};
  }
  final resolved = <String, String>{};
  ProvisioningProfileInfo? wildcardMatch;
  for (final profile in session.profiles) {
    final pattern = profile.bundleIdPattern;
    if (pattern != null && pattern.isNotEmpty && !pattern.contains('*')) {
      resolved[pattern] = profile.name;
    } else if (profile.matchesBundleId(bundleId)) {
      wildcardMatch ??= profile;
    }
  }
  if (!resolved.containsKey(bundleId) && wildcardMatch != null) {
    resolved[bundleId] = wildcardMatch.name;
  }
  return resolved;
}

Directory _resolveProjectDirectory(VerbContext context, String projectDir) {
  final Directory dir;
  try {
    dir = Directory(p.normalize(context.directory(projectDir).path));
  } on Object catch (error) {
    throw ShipException(
      'invalid project directory `$projectDir`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (!dir.existsSync()) {
    throw ShipException(
      'project directory `$projectDir` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return dir;
}

Directory _locateMacosAppBundle(
  VerbContext context, {
  required Directory projectDirectory,
  required String? explicitPath,
}) {
  if (explicitPath != null) {
    final resolved = _resolveExistingArtifactPath(context, explicitPath);
    final dir = Directory(resolved);
    if (!dir.existsSync()) {
      throw ShipException(
        'macOS .app bundle `$explicitPath` does not exist',
        exitCode: ExitCode.invalidFile,
      );
    }
    return dir;
  }

  final releaseDir = Directory(
    p.join(
      projectDirectory.path,
      'build',
      'macos',
      'Build',
      'Products',
      'Release',
    ),
  );
  if (!releaseDir.existsSync()) {
    throw ShipException(
      'macOS Release output directory `${releaseDir.path}` does not exist; '
      'build the app first or pass `appBundlePath`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final apps =
      releaseDir
          .listSync(followLinks: false)
          .whereType<Directory>()
          .where((entry) => entry.path.toLowerCase().endsWith('.app'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  if (apps.isEmpty) {
    throw ShipException(
      'no `.app` bundle found in `${releaseDir.path}`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (apps.length > 1) {
    throw ShipException(
      'multiple `.app` bundles found in `${releaseDir.path}` '
      '(${apps.map((d) => p.basename(d.path)).join(', ')}); pass '
      '`appBundlePath` explicitly',
      exitCode: ExitCode.invalidFile,
    );
  }
  return apps.first;
}

Future<AppVersion?> _resolveOptionalVersion(
  VerbContext context, {
  required String directory,
  required AppVersion? version,
  required BuildNumberSource? buildNumber,
  required ShipHost host,
}) async {
  final AppVersion? resolved;
  if (version != null) {
    resolved = version;
  } else if (buildNumber != null) {
    resolved = await resolveAppVersion(
      context,
      directory: directory,
      buildNumber: buildNumber,
      host: host,
    );
  } else {
    resolved = null;
  }
  if (resolved != null) {
    try {
      // Validate Apple version constraints upfront.
      resolved
        ..iosShortVersion
        ..iosBundleVersion;
    } on FormatException catch (error) {
      throw ShipException(
        'invalid Apple version `$resolved`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  return resolved;
}

void _validateFlutterBuildFlags({
  required bool obfuscate,
  required String? splitDebugInfo,
  required Map<String, String> dartDefines,
  required List<String> dartDefineFromFile,
}) {
  if (obfuscate && _nonEmptyOrNull(splitDebugInfo) == null) {
    throw const ShipException(
      '`obfuscate: true` requires a non-empty `splitDebugInfo` directory',
      exitCode: ExitCode.invalidFile,
    );
  }
  for (final key in dartDefines.keys) {
    if (key.trim().isEmpty || key.contains('=') || key.contains('\x00')) {
      throw ShipException(
        'invalid dart-define key `$key`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  for (final file in dartDefineFromFile) {
    if (file.trim().isEmpty) {
      throw const ShipException(
        'dartDefineFromFile path must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

List<String> _flutterCommonBuildArgs({
  required AppVersion? version,
  required String? flavor,
  required bool obfuscate,
  required String? splitDebugInfo,
  required Map<String, String> dartDefines,
  required List<String> dartDefineFromFile,
  required List<String> extraArgs,
}) {
  final sortedDefineKeys = dartDefines.keys.toList()..sort();
  return <String>[
    if (version != null) ...[
      '--build-name=${version.iosShortVersion}',
      '--build-number=${version.iosBundleVersion}',
    ],
    if (flavor != null) ...['--flavor', flavor],
    if (obfuscate) '--obfuscate',
    if (_nonEmptyOrNull(splitDebugInfo) case final debugDir?)
      '--split-debug-info=$debugDir',
    for (final key in sortedDefineKeys)
      '--dart-define=$key=${dartDefines[key]}',
    for (final file in dartDefineFromFile)
      '--dart-define-from-file=${file.trim()}',
    ...extraArgs,
  ];
}

Future<int> _runStep(
  VerbContext context,
  List<String> argv, {
  required String workingDirectory,
  required String description,
}) async {
  if (context.isInterrupted) {
    context.log('interrupted before $description');
    return ExitCode.taskFailed;
  }
  final code = await context.run(argv, workingDirectory: workingDirectory);
  if (context.isInterrupted) {
    context.log('interrupted during $description');
    return ExitCode.taskFailed;
  }
  if (code == ExitCode.missingTool) {
    context.log('`${argv.first}` not found on PATH while running $description');
    return ExitCode.missingTool;
  }
  if (code != ExitCode.success) {
    context.log('$description failed (exit $code)');
    return ExitCode.taskFailed;
  }
  return ExitCode.success;
}

Future<int> _runContinuationStep(
  VerbContext context,
  List<String> argv, {
  required String description,
  required String? submissionId,
}) async {
  if (context.isInterrupted) {
    context.log(
      'notarization Accepted'
      '${submissionId == null ? '' : ' (id: $submissionId)'}, '
      'interrupted before $description',
    );
    return ExitCode.continuationFailed;
  }
  final code = await context.run(argv);
  if (context.isInterrupted || code != ExitCode.success) {
    context.log(
      'notarization Accepted'
      '${submissionId == null ? '' : ' (id: $submissionId)'}, '
      'but `$description` failed (exit $code)',
    );
    return ExitCode.continuationFailed;
  }
  return ExitCode.success;
}

Future<void> _logNotaryDiagnostics(
  VerbContext context, {
  required String submissionId,
  required List<String> authArgs,
  required List<String> secretsToRedact,
}) async {
  final logResult = await context.capture([
    'xcrun',
    'notarytool',
    'log',
    submissionId,
    ...authArgs,
  ]);
  if (logResult.exitCode != ExitCode.success) {
    final detail = _redact(logResult.stderr.trim(), secretsToRedact);
    context.log(
      'could not fetch notarytool log for `$submissionId` '
      '(exit ${logResult.exitCode})${detail.isEmpty ? '' : ': $detail'}',
    );
    return;
  }
  final decoded = _tryDecodeJsonMap(logResult.stdout);
  final issues = decoded?['issues'];
  if (issues is List<Object?> && issues.isNotEmpty) {
    context.log('notarytool issues for `$submissionId`:');
    for (final issue in issues) {
      if (issue is! Map<String, Object?>) {
        continue;
      }
      final severity = issue['severity'] ?? 'error';
      final path = issue['path'] ?? '';
      final msg = issue['message'] ?? '';
      context.log(
        _redact(
          '  [$severity] $path: $msg'.trimRight(),
          secretsToRedact,
        ),
      );
    }
    return;
  }
  final raw = _redact(logResult.stdout.trim(), secretsToRedact);
  if (raw.isNotEmpty) {
    context.log('notarytool log ($submissionId): $raw');
  }
}

List<String> _spctlAssessArgv(String targetPath) {
  final lower = targetPath.toLowerCase();
  if (lower.endsWith('.pkg')) {
    return ['spctl', '--assess', '-vvv', '--type', 'install', targetPath];
  }
  if (lower.endsWith('.dmg')) {
    return [
      'spctl',
      '--assess',
      '-vvv',
      '--type',
      'open',
      '--context',
      'context:primary-signature',
      targetPath,
    ];
  }
  return ['spctl', '--assess', '-vvv', '--type', 'execute', targetPath];
}

Future<void> _verifyCapturedCommand(
  VerbContext context,
  List<String> argv, {
  required String toolName,
  required String description,
}) async {
  if (context.isInterrupted) {
    throw ShipException('interrupted while attempting to $description');
  }
  final result = await context.capture(argv);
  if (context.isInterrupted) {
    throw ShipException('interrupted while attempting to $description');
  }
  if (result.exitCode == ExitCode.missingTool) {
    throw ShipException(
      'macOS `$toolName` CLI not found on PATH',
      exitCode: ExitCode.missingTool,
    );
  }
  if (result.exitCode != ExitCode.success) {
    final detail = result.stderr.trim();
    throw ShipException(
      'failed to $description (exit ${result.exitCode})'
      '${detail.isEmpty ? '' : ': $detail'}',
    );
  }
}

Map<String, String>? _tryParseXmlPlistStrings(List<int> bytes) {
  if (bytes.length >= 6 &&
      bytes[0] == 0x62 && // b
      bytes[1] == 0x70 && // p
      bytes[2] == 0x6c && // l
      bytes[3] == 0x69 && // i
      bytes[4] == 0x73 && // s
      bytes[5] == 0x74) {
    // Binary plist (`bplist00`): skip XML string extraction.
    return null;
  }
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    return null;
  }
  final trimmed = text.startsWith('\uFEFF')
      ? text.substring(1).trimLeft()
      : text.trimLeft();
  if (!trimmed.startsWith('<?xml') && !trimmed.startsWith('<plist')) {
    return null;
  }

  final values = <String, String>{};
  final pairPattern = RegExp(
    r'<key>([^<]+)</key>\s*<string>([^<]*)</string>',
    dotAll: true,
  );
  for (final match in pairPattern.allMatches(trimmed)) {
    final key = _unescapeXml(match.group(1)!).trim();
    final value = _unescapeXml(match.group(2)!);
    values.putIfAbsent(key, () => value);
  }
  return values;
}

void _assertExpectedPlistValues({
  required String artifactPath,
  required String? bundleId,
  required String? shortVersion,
  required String? bundleVersion,
  required String? expectedBundleId,
  required AppVersion? expectedVersion,
}) {
  if (expectedBundleId != null &&
      bundleId != null &&
      bundleId != expectedBundleId) {
    throw ShipException(
      'artifact `$artifactPath` has CFBundleIdentifier `$bundleId`, '
      'expected `$expectedBundleId`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (expectedVersion != null) {
    final String expectedShort;
    final String expectedBuild;
    try {
      expectedShort = expectedVersion.iosShortVersion;
      expectedBuild = expectedVersion.iosBundleVersion;
    } on FormatException catch (error) {
      throw ShipException(
        'invalid expected Apple version `$expectedVersion`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (shortVersion != null && shortVersion != expectedShort) {
      throw ShipException(
        'artifact `$artifactPath` has CFBundleShortVersionString '
        '`$shortVersion`, expected `$expectedShort`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (bundleVersion != null && bundleVersion != expectedBuild) {
      throw ShipException(
        'artifact `$artifactPath` has CFBundleVersion `$bundleVersion`, '
        'expected `$expectedBuild`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

int _formatNotaryTimeoutSeconds(Duration timeout) =>
    timeout.inMilliseconds <= 0 ? 1 : (timeout.inMilliseconds + 999) ~/ 1000;

final _xmlEntityPattern = RegExp('&(lt|gt|quot|apos|amp);');

String _unescapeXml(String input) => input.replaceAllMapped(
  _xmlEntityPattern,
  (match) => switch (match.group(1)) {
    'lt' => '<',
    'gt' => '>',
    'quot' => '"',
    'apos' => "'",
    'amp' => '&',
    _ => match.group(0)!,
  },
);

String _resolveWritablePath(VerbContext context, String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) {
    throw const ShipException(
      'output path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (p.isAbsolute(trimmed)) {
    return p.normalize(trimmed);
  }
  try {
    return p.normalize(context.file(trimmed).path);
  } on Object catch (error) {
    throw ShipException(
      'invalid path `$rawPath`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
}

String _resolveExistingFilePath(
  VerbContext context,
  String rawPath,
  String label,
) {
  final resolved = _resolveWritablePath(context, rawPath);
  if (!File(resolved).existsSync()) {
    throw ShipException(
      '$label file `$rawPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return resolved;
}

String _resolveExistingArtifactPath(VerbContext context, String rawPath) {
  final resolved = _resolveWritablePath(context, rawPath);
  final type = FileSystemEntity.typeSync(resolved);
  if (type == FileSystemEntityType.notFound) {
    throw ShipException(
      'artifact `$rawPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return resolved;
}

Map<String, Object?>? _tryDecodeJsonMap(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  try {
    final decoded = jsonDecode(trimmed);
    return decoded is Map<String, Object?> ? decoded : null;
  } on FormatException {
    return null;
  }
}

String? _nonEmptyOrNull(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

String _redact(String text, List<String> secrets) {
  var sanitized = text;
  for (final secret in secrets) {
    if (secret.isNotEmpty && sanitized.contains(secret)) {
      sanitized = sanitized.replaceAll(secret, '<redacted>');
    }
  }
  return sanitized;
}
