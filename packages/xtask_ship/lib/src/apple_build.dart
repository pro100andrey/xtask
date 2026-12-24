/// Apple (iOS and macOS) build, inside-out code signing, DMG/PKG packaging,
/// notarization, stapling, and offline artifact verification.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'apple_config.dart';
import 'apple_signing.dart';
import 'asc_auth.dart';
import 'platform.dart';
import 'plist.dart';
import 'polling.dart';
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
    this.usesNonExemptEncryption,
    this.hasEmbeddedProvisioningProfile = false,
    this.codesignVerified = false,
  });

  /// Resolved filesystem path of the verified artifact.
  final String artifactPath;

  /// Discovered `.app` bundle directory name (for `.ipa` and `.app`).
  final String? appBundleName;

  /// `CFBundleIdentifier` parsed from `Info.plist` (XML or binary `bplist00`),
  /// if available.
  final String? bundleId;

  /// `CFBundleShortVersionString` parsed from `Info.plist` (XML or binary
  /// `bplist00`), if available.
  final String? shortVersion;

  /// `CFBundleVersion` parsed from `Info.plist` (XML or binary `bplist00`), if
  /// available.
  final String? bundleVersion;

  /// `ITSAppUsesNonExemptEncryption` from `Info.plist` when it is a boolean,
  /// read for `.ipa` artifacts only; `null` when absent (or not an `.ipa`).
  final bool? usesNonExemptEncryption;

  /// Whether `Payload/*.app/embedded.mobileprovision` was present (`.ipa`).
  final bool hasEmbeddedProvisioningProfile;

  /// Whether macOS code signature verification succeeded (`checkCodesign`).
  final bool codesignVerified;
}

const _entitlementPreservingBundleExtensions = <String>{
  '.appex',
  '.xpc',
  '.app',
};

const _otherCodeBundleExtensions = <String>{
  '.appex',
  '.xpc',
  '.app',
  '.plugin',
};

/// 4-byte big-endian magic headers identifying Mach-O and Universal (Fat)
/// binaries on Apple platforms.
const _machOMagicNumbers = <int>{
  0xFEEDFACE, // MH_MAGIC (32-bit big-endian)
  0xCEFAEDFE, // MH_CIGAM (32-bit little-endian)
  0xFEEDFACF, // MH_MAGIC_64 (64-bit big-endian)
  0xCFFAEDFE, // MH_CIGAM_64 (64-bit little-endian)
  0xCAFEBABE, // FAT_MAGIC (Universal big-endian)
  0xBEBAFECA, // FAT_CIGAM (Universal little-endian)
  0xCAFEBABF, // FAT_MAGIC_64 (Universal 64-bit big-endian)
  0xBFBAFECA, // FAT_CIGAM_64 (Universal 64-bit little-endian)
};

const _notaryCaptureTimeoutBuffer = Duration(minutes: 5);
const _staplerTicketNotFoundExitCode = 65;
const _defaultStaplerRetryWaits = <Duration>[
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 20),
];

final _ipaInfoPlistPattern = RegExp(r'^Payload/([^/]+\.app)/Info\.plist$');
final _zipInfoPlistPattern = RegExp(
  r'^((?:[^/]+/)*[^/]+\.app)/(?:Contents/)?Info\.plist$',
);
final _safeNotarySubmissionId = RegExp(r'^[A-Za-z0-9-]+$');

/// Builds an iOS `.ipa` archive for [app], optionally installing signing
/// credentials via [withAppleSigning] when [AppleApp.signing] is configured.
///
/// Writes an Xcode 15.4+ `ExportOptions.plist` into a scratch directory and
/// invokes `flutter build ipa --release --export-options-plist=<path>` (or
/// `flutter build ios --config-only`, `xcodebuild archive` and
/// `xcodebuild -exportArchive` when [useXcodebuild] is `true`).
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
        exitCode: ExitCode.invalidFile,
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
    final effectiveFlavor = _validateOptionalFlavor(flavor ?? app.flavor);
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
    final isAutomatic =
        effectiveSigningStyle.trim().toLowerCase() == 'automatic';
    final isManual = effectiveSigningStyle.trim().toLowerCase() == 'manual';
    if (isManual &&
        (provisioningProfiles == null || provisioningProfiles.isEmpty) &&
        (app.signing?.provisioningProfiles.isEmpty ?? true)) {
      throw const ShipException(
        'manual iOS signing requires provisioning profiles (pass '
        '`provisioningProfiles` or configure '
        '`AppleSigningConfig.provisioningProfiles`)',
        exitCode: ExitCode.invalidFile,
      );
    }

    Future<int> runBuild(
      AppleSigningSession? session,
    ) => context.withScratchDir((scratch) async {
      final profileMap = isAutomatic
          ? const <String, String>{}
          : _resolveExportProfiles(
              explicit: provisioningProfiles,
              session: session,
              bundleId: app.bundleId,
            );
      final exportOptionsXml = buildExportOptionsPlist(
        method: app.exportMethod,
        teamId: session?.teamId ?? app.teamId,
        provisioningProfiles: profileMap,
        signingStyle: effectiveSigningStyle,
        signingCertificate: isAutomatic
            ? null
            : (session?.signingIdentity ?? app.signing?.signingIdentity),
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

      final scheme =
          _validateOptionalFlavor(app.scheme) ?? effectiveFlavor ?? 'Runner';
      final workspace =
          _nonEmptyOrNull(app.workspace) ?? 'ios/Runner.xcworkspace';
      if (workspace.startsWith('-') ||
          workspace.contains('\x00') ||
          workspace.contains('\r') ||
          workspace.contains('\n')) {
        throw ShipException(
          'invalid Apple workspace `$workspace`',
          exitCode: ExitCode.invalidFile,
        );
      }
      final resolvedArchivePath = archivePath == null
          ? p.join(scratch.path, '$scheme.xcarchive')
          : _resolveWritablePath(context, archivePath);
      final resolvedExportPath = exportPath == null
          ? p.join(projectDirectory.path, 'build', 'ios', 'ipa')
          : _resolveWritablePath(context, exportPath);

      // `xcodebuild` takes dart defines, obfuscation, split debug info and the
      // flavor only from `ios/Flutter/Generated.xcconfig`, which would
      // otherwise hold what the last `flutter` run left there. `extraArgs` are
      // `xcodebuild`'s in this mode, so `flutter` is not given them.
      final configureCode = await _runStep(
        context,
        <String>[
          'flutter',
          'build',
          'ios',
          '--config-only',
          _flutterBuildModeFlag(configuration),
          '--no-codesign',
          ..._flutterCommonBuildArgs(
            version: effectiveVersion,
            flavor: effectiveFlavor,
            obfuscate: obfuscate,
            splitDebugInfo: splitDebugInfo,
            dartDefines: dartDefines,
            dartDefineFromFile: dartDefineFromFile,
            extraArgs: const [],
          ),
        ],
        workingDirectory: app.projectDir,
        description: 'flutter build ios --config-only',
      );
      if (configureCode != ExitCode.success) {
        return configureCode;
      }

      final effectiveTeamId = session?.teamId ?? app.teamId;

      var authKeyPath = session?.p8KeyFile?.path;
      var authKeyId = session?.ascKeyId;
      var authKeyIssuerId = session?.ascIssuerId;
      if (isAutomatic && authKeyPath == null && app.ascApiKey != null) {
        final resolvedKey = await resolveAscApiKey(
          context,
          app.ascApiKey!,
          host: effectiveHost,
        );
        emitCiMask(context, resolvedKey.privateKeyPem, host: effectiveHost);
        final p8File = await resolvedKey.materializeP8(
          context,
          scratch,
          host: effectiveHost,
        );
        authKeyPath = p8File.path;
        authKeyId = resolvedKey.keyId;
        authKeyIssuerId = resolvedKey.issuerId;
      }

      final autoAuthArgs = <String>[
        if (isAutomatic) ...[
          '-allowProvisioningUpdates',
          if (authKeyPath != null &&
              authKeyId != null &&
              authKeyIssuerId != null) ...[
            '-authenticationKeyPath',
            authKeyPath,
            '-authenticationKeyID',
            authKeyId,
            '-authenticationKeyIssuerID',
            authKeyIssuerId,
          ],
        ],
      ];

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
        ...autoAuthArgs,
        if (effectiveVersion != null) ...[
          'MARKETING_VERSION=${effectiveVersion.iosShortVersion}',
          'CURRENT_PROJECT_VERSION=${effectiveVersion.iosBundleVersion}',
          // The Flutter Xcode template derives the plist version from these.
          'FLUTTER_BUILD_NAME=${effectiveVersion.iosShortVersion}',
          'FLUTTER_BUILD_NUMBER=${effectiveVersion.iosBundleVersion}',
        ],
        if (app.signing != null) 'DEVELOPMENT_TEAM=$effectiveTeamId',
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
        if (isManual) {
          // The archive step does not apply signing overrides; the project
          // itself decides which identity and profile are used.
          context.log(
            'manual signing is not injected into the archive: the Xcode '
            'project must be configured for manual signing (signing style, '
            'team, profile and identity set on the Runner target)',
          );
        }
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
        ...autoAuthArgs,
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
        host: host,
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

/// Signs a macOS `.app` bundle inside-out (deepest nested Mach-O
/// binaries, framework versions, and sub-bundles first, outer `.app` bundle
/// last) without ever passing `--deep`.
///
/// Walks [appBundle] with `followLinks: false`:
/// - detects standalone Mach-O and Universal binaries by inspecting their
///   4-byte magic header (ignoring shell scripts, `.pak`, `.DS_Store`, and
///   non-Mach-O resource files);
/// - resolves each bundle's main executable from `Info.plist`
///   (`CFBundleExecutable`, falling back to the bundle stem) so it is signed
///   with its owning bundle rather than separately;
/// - signs non-symlink framework version directories (`Versions/A`, etc.)
///   before signing their enclosing `.framework` wrapper;
/// - skips resource-only `*.bundle` directories that contain neither a
///   `CFBundleExecutable` nor a Mach-O binary;
/// - applies explicit [nestedEntitlements] overrides (keyed by relative POSIX
///   path inside [appBundle] or basename) and passes
///   `--preserve-metadata=entitlements` when re-signing nested `.appex`,
///   `.xpc`, and `.app` bundles without an explicit override;
/// - finally signs [appBundle] itself with `--force --timestamp` (plus
///   `--options runtime` when [hardenedRuntime] is `true`, and optional
///   `--keychain`), using `--entitlements` for [entitlementsPath] or
///   `--preserve-metadata=entitlements` when none is given.
Future<void> codesignInsideOut(
  VerbContext context,
  Directory appBundle, {
  required String identity,
  String? keychainPath,
  String? entitlementsPath,
  Map<String, String> nestedEntitlements = const {},
  bool hardenedRuntime = true,
  ShipHost? host,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isMacOS) {
    throw ShipException(
      'macOS codesigning requires macOS '
      '(current host: ${effectiveHost.operatingSystem})',
      exitCode: ExitCode.invalidFile,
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
  final normalizedNestedEntitlements = <String, String>{};
  for (final MapEntry(:key, :value) in nestedEntitlements.entries) {
    final normalizedKey = _nonEmptyOrNull(key)?.replaceAll(r'\', '/');
    if (normalizedKey == null) {
      throw const ShipException(
        'nestedEntitlements key must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final trimmedPath = _nonEmptyOrNull(value);
    if (trimmedPath == null || !File(trimmedPath).existsSync()) {
      throw ShipException(
        'nested entitlements file `$value` for `$key` does not exist',
        exitCode: ExitCode.invalidFile,
      );
    }
    normalizedNestedEntitlements[normalizedKey] = trimmedPath;
  }
  final trimmedKeychain = _nonEmptyOrNull(keychainPath);

  ensureToolAvailable(
    context,
    'codesign',
    installHint: 'requires macOS `codesign` CLI',
  );

  final nestedTargets = _collectNestedSignTargets(appBundle);

  Future<void> signPath(
    String targetPath, {
    String? entitlements,
    bool preserveEntitlements = false,
  }) async {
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
      if (entitlements != null) ...[
        '--entitlements',
        entitlements,
      ] else if (preserveEntitlements)
        '--preserve-metadata=entitlements',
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
    final posixRel = p.posix.joinAll(p.split(target.relativePath));
    final overrideEntitlements =
        normalizedNestedEntitlements[posixRel] ??
        normalizedNestedEntitlements[p.basename(target.path)];
    await signPath(
      target.path,
      entitlements: overrideEntitlements,
      preserveEntitlements:
          overrideEntitlements == null && target.preserveEntitlements,
    );
  }
  await signPath(
    appBundle.path,
    entitlements: trimmedEntitlements,
    preserveEntitlements: trimmedEntitlements == null,
  );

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
  String? flavor,
  String? appBundlePath,
  bool skipBuild = false,
  String? installerIdentity,
  String? signingIdentity,
  String? entitlementsPath,
  Map<String, String> nestedEntitlements = const {},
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
        exitCode: ExitCode.invalidFile,
      );
    }

    final projectDirectory = _resolveProjectDirectory(context, app.projectDir);
    final effectiveFlavor = _validateOptionalFlavor(flavor ?? app.flavor);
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
    final resolvedNestedEntitlements = _resolveNestedEntitlementsMap(
      context,
      nestedEntitlements,
    );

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
            flavor: effectiveFlavor,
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
        flavor: effectiveFlavor,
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
          nestedEntitlements: resolvedNestedEntitlements,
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
        host: host,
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
  String? flavor,
  String? appBundlePath,
  bool skipBuild = false,
  String? installerIdentity,
  String? signingIdentity,
  String? entitlementsPath,
  Map<String, String> nestedEntitlements = const {},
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
      flavor: flavor,
      appBundlePath: appBundlePath,
      skipBuild: skipBuild,
      installerIdentity: installerIdentity,
      signingIdentity: signingIdentity,
      entitlementsPath: entitlementsPath,
      nestedEntitlements: nestedEntitlements,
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
  String? flavor,
  String? appBundlePath,
  bool skipBuild = false,
  String? signingIdentity,
  String? entitlementsPath,
  Map<String, String> nestedEntitlements = const {},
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
        exitCode: ExitCode.invalidFile,
      );
    }

    final projectDirectory = _resolveProjectDirectory(context, app.projectDir);
    final effectiveFlavor = _validateOptionalFlavor(flavor ?? app.flavor);
    final trimmedOutputPath = outputPath.trim();
    final effectiveFormat =
        format ??
        (trimmedOutputPath.toLowerCase().endsWith('.zip')
            ? MacosArchiveFormat.zip
            : MacosArchiveFormat.dmg);
    if (effectiveFormat == MacosArchiveFormat.dmg &&
        !trimmedOutputPath.toLowerCase().endsWith('.dmg')) {
      throw ShipException(
        'macOS DMG outputPath must end with `.dmg`, got `$outputPath`',
        exitCode: ExitCode.invalidFile,
      );
    }
    final resolvedOutput = _resolveWritablePath(context, outputPath);
    final resolvedEntitlements = entitlementsPath == null
        ? null
        : _resolveExistingFilePath(context, entitlementsPath, 'entitlements');
    final resolvedNestedEntitlements = _resolveNestedEntitlementsMap(
      context,
      nestedEntitlements,
    );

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
            flavor: effectiveFlavor,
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
        flavor: effectiveFlavor,
      );

      await codesignInsideOut(
        context,
        appBundle,
        identity: effectiveSigningIdentity,
        keychainPath: session?.keychainPath,
        entitlementsPath: resolvedEntitlements,
        nestedEntitlements: resolvedNestedEntitlements,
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
        host: host,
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
  String? flavor,
  String? appBundlePath,
  bool skipBuild = false,
  String? signingIdentity,
  String? entitlementsPath,
  Map<String, String> nestedEntitlements = const {},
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
      flavor: flavor,
      appBundlePath: appBundlePath,
      skipBuild: skipBuild,
      signingIdentity: signingIdentity,
      entitlementsPath: entitlementsPath,
      nestedEntitlements: nestedEntitlements,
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
/// Refuses pre-flight with [ExitCode.invalidFile] if
/// [NotarizationOptions.staple] or [NotarizationOptions.assess] is enabled and
/// the resolved staple target ends with `.zip` (pass [stapleTargetPath]
/// pointing to the `.app` bundle or disable both).
///
/// If notarization succeeds (`Accepted`) and a subsequent staple, validate, or
/// Gatekeeper assessment step fails (or throws), returns
/// [ExitCode.continuationFailed] (`4`) so callers know the artifact was
/// notarized on Apple's servers.
Future<int> notarizeMacos(
  VerbContext context,
  String artifactPath,
  NotarizationOptions options, {
  String? stapleTargetPath,
  Future<void> Function(Duration delay)? sleep,
  ShipHost? host,
}) async {
  try {
    final effectiveHost = host ?? ShipHost.current();
    if (!effectiveHost.isMacOS) {
      throw ShipException(
        'macOS notarization requires macOS '
        '(current host: ${effectiveHost.operatingSystem})',
        exitCode: ExitCode.invalidFile,
      );
    }

    final resolvedArtifact = _resolveExistingArtifactPath(
      context,
      artifactPath,
    );
    final resolvedStapleTarget = stapleTargetPath == null
        ? resolvedArtifact
        : _resolveExistingArtifactPath(context, stapleTargetPath);

    if (FileSystemEntity.isDirectorySync(resolvedArtifact)) {
      throw ShipException(
        '`notarytool` cannot submit a directory (`$resolvedArtifact`); '
        'pass a `.zip`, `.dmg` or `.pkg` and use `stapleTargetPath` for the '
        '`.app` to staple',
        exitCode: ExitCode.invalidFile,
      );
    }

    if ((options.staple || options.assess) &&
        resolvedStapleTarget.toLowerCase().endsWith('.zip')) {
      throw ShipException(
        'cannot staple or assess a `.zip` archive (`$resolvedStapleTarget`); '
        'pass `stapleTargetPath` pointing to the `.app` bundle or set '
        '`staple: false, assess: false`',
        exitCode: ExitCode.invalidFile,
      );
    }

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

    ensureToolAvailable(
      context,
      'xcrun',
      installHint: 'requires Xcode Command Line Tools',
    );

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

      final captureTimeout = options.timeout == null
          ? null
          : options.timeout! + _notaryCaptureTimeoutBuffer;
      final submitResult = await context.capture(
        submitArgv,
        timeout: captureTimeout,
      );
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
      final summary =
          _nonEmptyOrNull(
            parsed?['statusSummary'] is String
                ? parsed!['statusSummary']! as String
                : null,
          ) ??
          _nonEmptyOrNull(
            parsed?['message'] is String ? parsed!['message']! as String : null,
          );
      if (context.isInterrupted) {
        if (submitResult.exitCode == ExitCode.success &&
            status?.toLowerCase() == 'accepted') {
          context.log(
            'interrupted right after macOS notarization was Accepted'
            '${submissionId == null ? '' : ' (id: $submissionId)'}; '
            'stapling/assessment did not run',
          );
          return ExitCode.continuationFailed;
        }
        context.log('interrupted during macOS notarization');
        return ExitCode.taskFailed;
      }

      if (status != null && status.toLowerCase() != 'accepted') {
        context.log(
          'notarization failed with status `$status`'
          '${submissionId == null ? '' : ' (id: $submissionId)'}'
          '${summary == null ? '' : ': $summary'}',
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
        final stderrText = redactSecrets(
          submitResult.stderr.trim(),
          secretsToRedact,
        );
        context.log(
          '`xcrun notarytool submit` failed (exit ${submitResult.exitCode})'
          '${stderrText.isEmpty ? '' : ': $stderrText'}',
        );
        return ExitCode.taskFailed;
      }

      // Notarization is Accepted on Apple's servers; any subsequent failure or
      // thrown exception MUST return ExitCode.continuationFailed (4).
      context.log(
        'notarization Accepted'
        '${submissionId == null ? '' : ' (id: $submissionId)'}',
      );

      try {
        if (options.staple) {
          final stapleCode = await _stapleWithExit65Retries(
            context,
            targetPath: resolvedStapleTarget,
            submissionId: submissionId,
            sleep: sleep,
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
            final detail = redactSecrets(
              assessResult.stderr.trim(),
              secretsToRedact,
            );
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
      } on Object catch (error) {
        final sanitized = redactSecrets('$error', secretsToRedact);
        context.log(
          'notarization Accepted'
          '${submissionId == null ? '' : ' (id: $submissionId)'}, '
          'but post-notarization step failed: $sanitized',
        );
        return ExitCode.continuationFailed;
      }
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
  Future<void> Function(Duration delay)? sleep,
  ShipHost? host,
}) =>
    (context) => notarizeMacos(
      context,
      artifactPath,
      options,
      stapleTargetPath: stapleTargetPath,
      sleep: sleep,
      host: host,
    );

/// Verifies an Apple distribution artifact (`.ipa`, `.pkg`, `.dmg`, `.zip`, or
/// `.app`).
///
/// For `.ipa` files, inspects the archive offline with [ZipReader], requiring
/// both `Payload/*.app/Info.plist` and `Payload/*.app/embedded.mobileprovision`
/// to exist, parses `Info.plist` (both UTF-8 XML and binary `bplist00`) via
/// [parsePlistBytes], and enforces [expectedBundleId] and [expectedVersion]
/// when supplied.
///
/// When [checkCodesign] is `true`, additionally verifies code signatures on
/// macOS using `codesign --verify --deep --strict --verbose=2` for `.app`
/// bundles (including extracted `.ipa` and `.zip` `.app` bundles),
/// `codesign --verify --strict --verbose=2` for `.dmg`, or
/// `pkgutil --check-signature` for `.pkg`.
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
  bool? usesNonExemptEncryption;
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
      reader = ZipReader.fromFile(file, refuseCaseCollisions: true);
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
    final ipaApps = <String>{};
    for (final header in reader.listEntries()) {
      final match = _ipaInfoPlistPattern.firstMatch(header.name);
      if (match != null) {
        final bundle = match.group(1)!;
        if (ipaApps.add(bundle)) {
          appBundleName ??= bundle;
          infoPlistEntryName ??= header.name;
        }
      }
    }
    if (ipaApps.length > 1) {
      throw ShipException(
        'IPA archive `$artifactPath` contains multiple `.app` bundles '
        '(${ipaApps.join(', ')})',
        exitCode: ExitCode.invalidFile,
      );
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
    if (infoEntry == null) {
      throw ShipException(
        'IPA archive `$artifactPath` is missing $infoPlistEntryName',
        exitCode: ExitCode.invalidFile,
      );
    }
    final parsedPlist = _parseInfoPlist(
      infoEntry.bytes,
      artifactPath: artifactPath,
    );
    bundleId = _plistStringValue(parsedPlist, 'CFBundleIdentifier');
    shortVersion = _plistStringValue(parsedPlist, 'CFBundleShortVersionString');
    bundleVersion = _plistStringValue(parsedPlist, 'CFBundleVersion');
    final encryption = parsedPlist['ITSAppUsesNonExemptEncryption'];
    usesNonExemptEncryption = encryption is bool ? encryption : null;
    _assertExpectedPlistValues(
      artifactPath: artifactPath,
      bundleId: bundleId,
      shortVersion: shortVersion,
      bundleVersion: bundleVersion,
      expectedBundleId: expectedBundleId,
      expectedVersion: expectedVersion,
    );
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
    final parsedPlist = _parseInfoPlist(
      infoPlistFile.readAsBytesSync(),
      artifactPath: artifactPath,
    );
    bundleId = _plistStringValue(parsedPlist, 'CFBundleIdentifier');
    shortVersion = _plistStringValue(parsedPlist, 'CFBundleShortVersionString');
    bundleVersion = _plistStringValue(parsedPlist, 'CFBundleVersion');
    _assertExpectedPlistValues(
      artifactPath: artifactPath,
      bundleId: bundleId,
      shortVersion: shortVersion,
      bundleVersion: bundleVersion,
      expectedBundleId: expectedBundleId,
      expectedVersion: expectedVersion,
    );
  } else if (lower.endsWith('.zip')) {
    final file = File(resolvedPath);
    if (!file.existsSync() || file.lengthSync() == 0) {
      throw ShipException(
        'ZIP artifact `$artifactPath` is missing or empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final ZipReader reader;
    try {
      reader = ZipReader.fromFile(file, refuseCaseCollisions: true);
    } on ZipException catch (error) {
      throw ShipException(
        'invalid ZIP archive `$artifactPath`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    } on FileSystemException catch (error) {
      throw ShipException(
        'cannot read ZIP archive `$artifactPath`: '
        '${error.osError?.message ?? error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (expectedBundleId != null || expectedVersion != null) {
      String? infoEntryName;
      final zipApps = <String>{};
      for (final header in reader.listEntries()) {
        if (header.name.startsWith('__MACOSX/')) {
          continue;
        }
        final match = _zipInfoPlistPattern.firstMatch(header.name);
        if (match != null) {
          final appPath = match.group(1)!;
          final parentDir = p.posix.dirname(appPath);
          // Skip nested helper bundles inside an outer `.app/`.
          if (parentDir.toLowerCase().contains('.app/') ||
              parentDir.toLowerCase().endsWith('.app')) {
            continue;
          }
          if (zipApps.add(appPath)) {
            appBundleName ??= p.posix.basename(appPath);
            infoEntryName ??= header.name;
          }
        }
      }
      if (zipApps.length > 1) {
        throw ShipException(
          'ZIP archive `$artifactPath` contains multiple `.app` bundles '
          '(${zipApps.map(p.posix.basename).join(', ')})',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (infoEntryName == null) {
        throw ShipException(
          'ZIP archive `$artifactPath` is missing *.app/Info.plist',
          exitCode: ExitCode.invalidFile,
        );
      }
      final ZipEntry? infoEntry;
      try {
        infoEntry = reader.readEntry(infoEntryName);
      } on ZipException catch (error) {
        throw ShipException(
          'invalid ZIP archive `$artifactPath`: ${error.message}',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (infoEntry == null) {
        throw ShipException(
          'ZIP archive `$artifactPath` is missing $infoEntryName',
          exitCode: ExitCode.invalidFile,
        );
      }
      final parsedPlist = _parseInfoPlist(
        infoEntry.bytes,
        artifactPath: artifactPath,
      );
      bundleId = _plistStringValue(parsedPlist, 'CFBundleIdentifier');
      shortVersion = _plistStringValue(
        parsedPlist,
        'CFBundleShortVersionString',
      );
      bundleVersion = _plistStringValue(parsedPlist, 'CFBundleVersion');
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
        exitCode: ExitCode.invalidFile,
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
          [
            'codesign',
            '--verify',
            '--deep',
            '--strict',
            '--verbose=2',
            extractedApp,
          ],
          toolName: 'codesign',
          description: 'verify .ipa app signature',
        );
      }, prefix: 'xtask_verify_ipa_');
    } else if (lower.endsWith('.zip')) {
      await context.withScratchDir((scratch) async {
        await _verifyCapturedCommand(
          context,
          ['ditto', '-x', '-k', resolvedPath, scratch.path],
          toolName: 'ditto',
          description: 'extract .zip for signature check',
        );
        final extractedApp = _locateExtractedZipApp(
          scratch: scratch,
          artifactPath: artifactPath,
        );
        appBundleName ??= p.basename(extractedApp);
        await _verifyCapturedCommand(
          context,
          [
            'codesign',
            '--verify',
            '--deep',
            '--strict',
            '--verbose=2',
            extractedApp,
          ],
          toolName: 'codesign',
          description: 'verify .zip app signature',
        );
      }, prefix: 'xtask_verify_zip_');
    } else if (lower.endsWith('.app')) {
      await _verifyCapturedCommand(
        context,
        [
          'codesign',
          '--verify',
          '--deep',
          '--strict',
          '--verbose=2',
          resolvedPath,
        ],
        toolName: 'codesign',
        description: 'verify .app code signature',
      );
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
    usesNonExemptEncryption: usesNonExemptEncryption,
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
    this.preserveEntitlements = false,
  });

  final String path;
  final String relativePath;
  final int depth;
  final bool isBundleDir;
  final bool preserveEntitlements;
}

List<_SignTarget> _collectNestedSignTargets(Directory appBundle) {
  final rootPath = p.normalize(appBundle.path);
  final targets = <_SignTarget>[];

  void addTarget(
    String targetPath, {
    required bool isBundleDir,
    bool preserveEntitlements = false,
  }) {
    final rel = p.relative(targetPath, from: rootPath);
    targets.add(
      _SignTarget(
        path: targetPath,
        relativePath: rel,
        depth: p.split(rel).length,
        isBundleDir: isBundleDir,
        preserveEntitlements: preserveEntitlements,
      ),
    );
  }

  void walk(Directory dir, {required String? mainExecutablePath}) {
    final children = dir.listSync(followLinks: false)
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final entity in children) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        continue;
      }
      final base = p.basename(entity.path);
      final ext = p.extension(base).toLowerCase();

      if (type == FileSystemEntityType.directory) {
        final childDir = Directory(entity.path);
        if (ext == '.framework') {
          _walkFramework(childDir, walk: walk, addTarget: addTarget);
        } else if (ext == '.bundle') {
          if (_isCodeBundle(childDir)) {
            final bundleMainExec = _resolveBundleMainExecutablePath(childDir);
            walk(childDir, mainExecutablePath: bundleMainExec);
            addTarget(childDir.path, isBundleDir: true);
          }
        } else if (_otherCodeBundleExtensions.contains(ext)) {
          final bundleMainExec = _resolveBundleMainExecutablePath(childDir);
          walk(childDir, mainExecutablePath: bundleMainExec);
          addTarget(
            childDir.path,
            isBundleDir: true,
            preserveEntitlements: _entitlementPreservingBundleExtensions
                .contains(ext),
          );
        } else {
          walk(childDir, mainExecutablePath: mainExecutablePath);
        }
      } else if (type == FileSystemEntityType.file) {
        final normalizedPath = p.normalize(entity.path);
        if (mainExecutablePath != null &&
            normalizedPath == mainExecutablePath) {
          continue;
        }
        if (_isMachOBinary(File(entity.path))) {
          addTarget(entity.path, isBundleDir: false);
        }
      }
    }
  }

  final outerMainExec = _resolveBundleMainExecutablePath(appBundle);
  walk(appBundle, mainExecutablePath: outerMainExec);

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

void _walkFramework(
  Directory frameworkDir, {
  required void Function(Directory dir, {required String? mainExecutablePath})
  walk,
  required void Function(
    String targetPath, {
    required bool isBundleDir,
    bool preserveEntitlements,
  })
  addTarget,
}) {
  final versionsPath = p.join(frameworkDir.path, 'Versions');
  final versionsType = FileSystemEntity.typeSync(
    versionsPath,
    followLinks: false,
  );
  if (versionsType == FileSystemEntityType.directory) {
    final children = frameworkDir.listSync(followLinks: false)
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final entity in children) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        continue;
      }
      if (p.normalize(entity.path) == p.normalize(versionsPath) &&
          type == FileSystemEntityType.directory) {
        final versionEntries = Directory(versionsPath).listSync(
          followLinks: false,
        )..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
        for (final versionEntity in versionEntries) {
          final vType = FileSystemEntity.typeSync(
            versionEntity.path,
            followLinks: false,
          );
          if (vType == FileSystemEntityType.directory) {
            final versionDir = Directory(versionEntity.path);
            final versionMainExec = _resolveFrameworkMainExecutablePath(
              versionDir,
              frameworkDir: frameworkDir,
            );
            walk(versionDir, mainExecutablePath: versionMainExec);
            addTarget(versionDir.path, isBundleDir: true);
          } else if (vType == FileSystemEntityType.file &&
              _isMachOBinary(File(versionEntity.path))) {
            addTarget(versionEntity.path, isBundleDir: false);
          }
        }
      } else if (type == FileSystemEntityType.directory) {
        walk(Directory(entity.path), mainExecutablePath: null);
      } else if (type == FileSystemEntityType.file &&
          _isMachOBinary(File(entity.path))) {
        addTarget(entity.path, isBundleDir: false);
      }
    }
  } else {
    final mainExec = _resolveFrameworkMainExecutablePath(
      frameworkDir,
      frameworkDir: frameworkDir,
    );
    walk(frameworkDir, mainExecutablePath: mainExec);
  }
  addTarget(frameworkDir.path, isBundleDir: true);
}

bool _isMachOBinary(File file) {
  RandomAccessFile? raf;
  try {
    raf = file.openSync();
    if (raf.lengthSync() < 4) {
      return false;
    }
    final header = Uint8List(4);
    if (raf.readIntoSync(header, 0, 4) < 4) {
      return false;
    }
    final magic =
        (header[0] << 24) | (header[1] << 16) | (header[2] << 8) | header[3];
    if (magic == 0xCAFEBABE || magic == 0xBEBAFECA) {
      // Java `.class` files share the fat magic; a fat header counts
      // architectures (a handful), a class file has a version here (45+).
      if (raf.readIntoSync(header, 0, 4) < 4) {
        return false;
      }
      final count =
          (header[0] << 24) | (header[1] << 16) | (header[2] << 8) | header[3];
      final countLittle =
          (header[3] << 24) | (header[2] << 16) | (header[1] << 8) | header[0];
      final n = magic == 0xCAFEBABE ? count : countLittle;
      return n >= 1 && n < 45;
    }
    return _machOMagicNumbers.contains(magic);
  } on FileSystemException {
    return false;
  } finally {
    raf?.closeSync();
  }
}

bool _isCodeBundle(Directory bundleDir) {
  if (_readBundleExecutableFromPlist(bundleDir) != null) {
    return true;
  }
  return _directoryContainsMachO(bundleDir);
}

bool _directoryContainsMachO(Directory dir) {
  for (final entity in dir.listSync(followLinks: false)) {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      continue;
    }
    if (type == FileSystemEntityType.file &&
        _isMachOBinary(File(entity.path))) {
      return true;
    }
    if (type == FileSystemEntityType.directory &&
        _directoryContainsMachO(Directory(entity.path))) {
      return true;
    }
  }
  return false;
}

String? _readBundleExecutableFromPlist(Directory bundleDir) {
  for (final candidate in [
    File(p.join(bundleDir.path, 'Contents', 'Info.plist')),
    File(p.join(bundleDir.path, 'Resources', 'Info.plist')),
    File(p.join(bundleDir.path, 'Info.plist')),
  ]) {
    if (!candidate.existsSync()) {
      continue;
    }
    final exec = _tryReadExecutableKey(candidate);
    if (exec != null) {
      return exec;
    }
  }
  return null;
}

String? _tryReadExecutableKey(File infoPlistFile) {
  try {
    final parsed = parsePlistBytes(infoPlistFile.readAsBytesSync());
    if (parsed is! Map<String, Object?>) {
      return null;
    }
    final exec = _plistStringValue(parsed, 'CFBundleExecutable');
    if (exec == null ||
        exec == '.' ||
        exec == '..' ||
        exec.contains('/') ||
        exec.contains(r'\') ||
        exec.contains('\x00')) {
      return null;
    }
    return exec;
  } on Object {
    return null;
  }
}

String _resolveBundleMainExecutablePath(Directory bundleDir) {
  final stem = p.basenameWithoutExtension(bundleDir.path);
  final contentsPlist = File(p.join(bundleDir.path, 'Contents', 'Info.plist'));
  if (contentsPlist.existsSync()) {
    final exec = _tryReadExecutableKey(contentsPlist) ?? stem;
    return p.normalize(p.join(bundleDir.path, 'Contents', 'MacOS', exec));
  }
  final rootPlist = File(p.join(bundleDir.path, 'Info.plist'));
  if (rootPlist.existsSync()) {
    final exec = _tryReadExecutableKey(rootPlist) ?? stem;
    final macosCandidate = p.normalize(
      p.join(bundleDir.path, 'Contents', 'MacOS', exec),
    );
    if (File(macosCandidate).existsSync()) {
      return macosCandidate;
    }
    return p.normalize(p.join(bundleDir.path, exec));
  }
  if (Directory(p.join(bundleDir.path, 'Contents')).existsSync()) {
    return p.normalize(p.join(bundleDir.path, 'Contents', 'MacOS', stem));
  }
  return p.normalize(p.join(bundleDir.path, stem));
}

String _resolveFrameworkMainExecutablePath(
  Directory containerDir, {
  required Directory frameworkDir,
}) {
  final stem = p.basenameWithoutExtension(frameworkDir.path);
  for (final candidate in [
    File(p.join(containerDir.path, 'Resources', 'Info.plist')),
    File(p.join(containerDir.path, 'Info.plist')),
  ]) {
    if (candidate.existsSync()) {
      final exec = _tryReadExecutableKey(candidate);
      if (exec != null) {
        return p.normalize(p.join(containerDir.path, exec));
      }
    }
  }
  return p.normalize(p.join(containerDir.path, stem));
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
  String? flavor,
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

  final trimmedFlavor = _nonEmptyOrNull(flavor);
  final productsConfigDir = trimmedFlavor == null
      ? 'Release'
      : 'Release-$trimmedFlavor';
  final releaseDir = Directory(
    p.join(
      projectDirectory.path,
      'build',
      'macos',
      'Build',
      'Products',
      productsConfigDir,
    ),
  );
  if (!releaseDir.existsSync()) {
    throw ShipException(
      'macOS $productsConfigDir output directory `${releaseDir.path}` does not '
      'exist; build the app first or pass `appBundlePath`',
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

String? _validateOptionalFlavor(String? flavor) {
  final trimmed = _nonEmptyOrNull(flavor);
  if (trimmed == null) {
    return null;
  }
  if (trimmed == '.' ||
      trimmed == '..' ||
      trimmed.contains('/') ||
      trimmed.contains(r'\') ||
      trimmed.contains('..') ||
      trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n') ||
      trimmed.startsWith('-')) {
    throw ShipException(
      'invalid Apple flavor `$flavor`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed;
}

Map<String, String> _resolveNestedEntitlementsMap(
  VerbContext context,
  Map<String, String> nestedEntitlements,
) {
  if (nestedEntitlements.isEmpty) {
    return const {};
  }
  final resolved = <String, String>{};
  for (final MapEntry(:key, :value) in nestedEntitlements.entries) {
    final trimmedKey = _nonEmptyOrNull(key);
    if (trimmedKey == null) {
      throw const ShipException(
        'nestedEntitlements key must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    resolved[trimmedKey] = _resolveExistingFilePath(
      context,
      value,
      'nested entitlements',
    );
  }
  return resolved;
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

/// The `flutter build` mode of an Xcode [configuration], read from its name the
/// way Flutter's Xcode build phase reads it.
String _flutterBuildModeFlag(String configuration) {
  final name = configuration.toLowerCase();
  if (name.contains('debug')) {
    return '--debug';
  }
  return name.contains('profile') ? '--profile' : '--release';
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
  ensureToolAvailable(
    context,
    argv.first,
    workingDirectory: workingDirectory,
  );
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

Future<int> _stapleWithExit65Retries(
  VerbContext context, {
  required String targetPath,
  required String? submissionId,
  required Future<void> Function(Duration delay)? sleep,
}) async {
  final argv = <String>['xcrun', 'stapler', 'staple', targetPath];
  for (
    var attempt = 0;
    attempt <= _defaultStaplerRetryWaits.length;
    attempt++
  ) {
    if (context.isInterrupted) {
      context.log(
        'notarization Accepted'
        '${submissionId == null ? '' : ' (id: $submissionId)'}, '
        'interrupted before xcrun stapler staple',
      );
      return ExitCode.continuationFailed;
    }
    final code = await context.run(argv);
    if (context.isInterrupted) {
      context.log(
        'notarization Accepted'
        '${submissionId == null ? '' : ' (id: $submissionId)'}, '
        'interrupted during xcrun stapler staple',
      );
      return ExitCode.continuationFailed;
    }
    if (code == ExitCode.success) {
      return ExitCode.success;
    }
    if (code == _staplerTicketNotFoundExitCode &&
        attempt < _defaultStaplerRetryWaits.length) {
      final delay = _defaultStaplerRetryWaits[attempt];
      context.log(
        'notarization Accepted'
        '${submissionId == null ? '' : ' (id: $submissionId)'}, '
        '`xcrun stapler staple` returned exit 65 (ticket propagating); '
        'retrying (${attempt + 1}/${_defaultStaplerRetryWaits.length})...',
      );
      await cancellableDelay(context, delay, sleep: sleep);
      continue;
    }
    context.log(
      'notarization Accepted'
      '${submissionId == null ? '' : ' (id: $submissionId)'}, '
      'but `xcrun stapler staple` failed (exit $code)',
    );
    return ExitCode.continuationFailed;
  }
  return ExitCode.continuationFailed;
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
    final detail = redactSecrets(logResult.stderr.trim(), secretsToRedact);
    context.log(
      'could not fetch notarytool log for `$submissionId` '
      '(exit ${logResult.exitCode})${detail.isEmpty ? '' : ': $detail'}',
    );
    return;
  }
  final decoded = _tryDecodeJsonMap(logResult.stdout);
  // `statusSummary` is a field of the notary log, not of the `submit` output
  // (Apple "Customizing the notarization workflow").
  if (decoded?['statusSummary'] case final String summary
      when summary.trim().isNotEmpty) {
    final text = redactSecrets(summary.trim(), secretsToRedact);
    context.log('notarytool log for `$submissionId`: $text');
  }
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
        redactSecrets(
          '  [$severity] $path: $msg'.trimRight(),
          secretsToRedact,
        ),
      );
    }
    return;
  }
  final raw = redactSecrets(logResult.stdout.trim(), secretsToRedact);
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
  ensureToolAvailable(context, toolName);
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

String _locateExtractedZipApp({
  required Directory scratch,
  required String artifactPath,
}) {
  final diskApps = <String>[];
  void scanDir(Directory dir) {
    final children = dir.listSync(followLinks: false)
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final entity in children) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type != FileSystemEntityType.directory) {
        continue;
      }
      final base = p.basename(entity.path);
      if (base == '__MACOSX') {
        continue;
      }
      if (base.toLowerCase().endsWith('.app')) {
        diskApps.add(entity.path);
      } else {
        scanDir(Directory(entity.path));
      }
    }
  }

  scanDir(scratch);
  if (diskApps.length == 1) {
    return diskApps.single;
  }
  if (diskApps.length > 1) {
    throw ShipException(
      'ZIP archive `$artifactPath` contains multiple `.app` bundles '
      '(${diskApps.map(p.basename).join(', ')})',
      exitCode: ExitCode.invalidFile,
    );
  }

  throw ShipException(
    'ZIP archive `$artifactPath` does not contain a `.app` bundle to verify',
    exitCode: ExitCode.invalidFile,
  );
}

Map<String, Object?> _parseInfoPlist(
  Uint8List bytes, {
  required String artifactPath,
}) {
  final Object? decoded;
  try {
    decoded = parsePlistBytes(bytes);
  } on FormatException catch (error) {
    throw ShipException(
      'invalid Info.plist in `$artifactPath`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (decoded is! Map<String, Object?>) {
    throw ShipException(
      'Info.plist in `$artifactPath` must decode to a dictionary',
      exitCode: ExitCode.invalidFile,
    );
  }
  return decoded;
}

String? _plistStringValue(Map<String, Object?> dict, String key) {
  final value = dict[key];
  if (value is String) {
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  return null;
}

void _assertExpectedPlistValues({
  required String artifactPath,
  required String? bundleId,
  required String? shortVersion,
  required String? bundleVersion,
  required String? expectedBundleId,
  required AppVersion? expectedVersion,
}) {
  if (expectedBundleId != null) {
    if (bundleId == null) {
      throw ShipException(
        'artifact `$artifactPath` Info.plist is missing CFBundleIdentifier '
        '(expected `$expectedBundleId`)',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (bundleId != expectedBundleId) {
      throw ShipException(
        'artifact `$artifactPath` has CFBundleIdentifier `$bundleId`, '
        'expected `$expectedBundleId`',
        exitCode: ExitCode.invalidFile,
      );
    }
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
    if (shortVersion == null) {
      throw ShipException(
        'artifact `$artifactPath` Info.plist is missing '
        'CFBundleShortVersionString (expected `$expectedShort`)',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (shortVersion != expectedShort) {
      throw ShipException(
        'artifact `$artifactPath` has CFBundleShortVersionString '
        '`$shortVersion`, expected `$expectedShort`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (bundleVersion == null) {
      throw ShipException(
        'artifact `$artifactPath` Info.plist is missing CFBundleVersion '
        '(expected `$expectedBuild`)',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (bundleVersion != expectedBuild) {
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
