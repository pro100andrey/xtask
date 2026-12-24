/// MSIX packaging with `MakeAppx.exe` or `dart run msix:create`.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../flutter_build.dart';
import '../platform.dart';
import '../secret.dart';
import '../ship_verb.dart';
import '../version.dart';
import '../windows_config.dart';
import '../windows_signing.dart';
import 'msix_manifest.dart';
import 'windows_artifact.dart';

// The same expression `msix:create` finds the executable with.
final _cmakeBinaryNamePattern = RegExp(
  r'set\s*\(\s*BINARY_NAME\s+"([^"]+)"\s*\)',
  caseSensitive: false,
);

// The capability names `msix:create` knows (`lib/src/capabilities.dart` of the
// `msix` package, 3.18.0), by the prefix that stands for the element it writes.
// It drops any other name from the manifest without a word.
const _msixPackageCapabilities = <String, Set<String>>{
  '': {
    'internetClient',
    'internetClientServer',
    'privateNetworkClientServer',
    'codeGeneration',
    'allJoyn',
    'backgroundMediaPlayback',
    'remoteSystem',
    'spatialPerception',
    'globalMediaControl',
    'graphicsCapture',
    'graphicsCaptureWithoutBorder',
    'graphicsCaptureProgrammatic',
    'lowLevelDevices',
    'systemManagement',
    'recordedCallsFolder',
  },
  'uap': {
    'musicLibrary',
    'picturesLibrary',
    'videosLibrary',
    'removableStorage',
    'appointments',
    'contacts',
    'phoneCall',
    'userAccountInformation',
    'voipCall',
    'objects3D',
    'chat',
    'blockedChatMessages',
    'enterpriseAuthentication',
    'sharedUserCertificates',
    'documentsLibrary',
  },
  'rescap': {
    'enterpriseDataPolicy',
    'appCaptureSettings',
    'cellularDeviceControl',
    'cellularDeviceIdentity',
    'cellularMessaging',
    'deviceUnlock',
    'dualSimTiles',
    'enterpriseDeviceLockdown',
    'inputInjectionBrokered',
    'inputObservation',
    'inputSuppression',
    'networkingVpnProvider',
    'packageManagement',
    'packageQuery',
    'screenDuplication',
    'userPrincipalName',
    'walletSystem',
    'locationHistory',
    'confirmAppClose',
    'phoneCallHistory',
    'appointmentsSystem',
    'chatSystem',
    'contactsSystem',
    'email',
    'emailSystem',
    'phoneCallHistorySystem',
    'smsSend',
    'userDataSystem',
    'previewStore',
    'firstSignInSettings',
    'teamEditionExperience',
    'remotePassportAuthentication',
    'previewUiComposition',
    'secureAssessment',
    'networkConnectionManagerProvisioning',
    'networkDataPlanProvisioning',
    'slapiQueryLicenseValue',
    'extendedBackgroundTaskTime',
    'extendedExecutionBackgroundAudio',
    'extendedExecutionCritical',
    'extendedExecutionUnconstrained',
    'deviceManagementDmAccount',
    'deviceManagementFoundation',
    'deviceManagementWapSecurityPolicies',
    'deviceManagementEmailAccount',
    'packagePolicySystem',
    'gameList',
    'xboxAccessoryManagement',
    'cortanaSpeechAccessory',
    'accessoryManager',
    'interopServices',
    'inputForegroundObservation',
    'oemDeployment',
    'oemPublicDirectory',
    'appLicensing',
    'locationSystem',
    'userDataAccountsProvider',
    'previewPenWorkspace',
    'secondaryAuthenticationFactor',
    'storeLicenseManagement',
    'userSystemId',
    'targetedContent',
    'uiAutomation',
    'gameBarServices',
    'appCaptureServices',
    'appBroadcastServices',
    'audioDeviceConfiguration',
    'backgroundMediaRecording',
    'previewInkWorkspace',
    'startScreenManagement',
    'cortanaPermissions',
    'allAppMods',
    'expandedResources',
    'protectedApp',
    'gameMonitor',
    'appDiagnostics',
    'devicePortalProvider',
    'enterpriseCloudSSO',
    'backgroundVoIP',
    'oneProcessVoIP',
    'developmentModeNetwork',
    'broadFileSystemAccess',
    'smbios',
    'runFullTrust',
    'allowElevation',
    'teamEditionDeviceCredential',
    'teamEditionView',
    'cameraProcessingExtension',
    'networkDataUsageManagement',
    'phoneLineTransportManagement',
    'unvirtualizedResources',
    'modifiableApp',
    'packageWriteRedirectionCompatibilityShim',
    'customInstallActions',
    'packagedServices',
    'localSystemServices',
    'backgroundSpatialPerception',
  },
  'device': {
    'location',
    'microphone',
    'proximity',
    'webcam',
    'usb',
    'humaninterfacedevice',
    'pointOfService',
    'bluetooth',
    'wiFiControl',
    'radios',
    'optical',
    'activity',
    'serialcommunication',
    'gazeInput',
    'lowLevel',
  },
};

/// Builds a Windows `.msix` package and returns the resulting [File].
///
/// Runs `flutter build windows --release` when [runFlutterBuild] is `true`
/// (the default when [bundleDir] is omitted), stages the application bundle
/// and generated `AppxManifest.xml` in [VerbContext.withScratchDir], and
/// invokes `MakeAppx.exe pack /d <staging> /p <outputPath> /o` (or
/// `dart run msix:create` when [packagingTool] is
/// [MsixPackagingTool.dartMsix]).
///
/// When [MsixConfig.forMicrosoftStore] is `true`, Authenticode signing is
/// skipped even if [signer] is supplied, because Microsoft Store re-signs
/// packages during ingestion. When `false` and [signer] is non-null, signs the
/// `.msix` using [signWindowsBinary].
Future<File> buildWindowsMsix(
  VerbContext context, {
  required MsixConfig config,
  required String outputPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  String projectDir = '.',
  String? bundleDir,
  bool? runFlutterBuild,
  MsixPackagingTool packagingTool = MsixPackagingTool.makeAppx,
  WindowsSigner? signer,
  bool verify = true,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  ShipHost? host,
  Directory? kitsRoot,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isWindows) {
    throw ShipException(
      'Windows MSIX packaging requires a Windows host '
      '(current host: ${effectiveHost.operatingSystem})',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (context.isInterrupted) {
    throw const ShipException('Windows MSIX build cancelled (interrupted)');
  }

  options.validate();

  final resolvedVersion =
      version ??
      await resolveAppVersion(
        context,
        directory: projectDir,
        buildNumber: buildNumber,
        host: effectiveHost,
      );

  // Validate config and version upfront before invoking external build tools.
  final manifestXml = generateAppxManifestXml(config, resolvedVersion);
  final normalizedArch = config.architecture.trim().toLowerCase();

  final resolvedProjectDir = _resolveDirPath(context, projectDir);
  final resolvedOutputPath = resolveAgainstRoot(
    context,
    outputPath,
    label: 'MSIX outputPath',
  );
  if (!resolvedOutputPath.toLowerCase().endsWith('.msix')) {
    throw ShipException(
      'MSIX outputPath `$outputPath` must end with `.msix`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final shouldRunFlutter = runFlutterBuild ?? (bundleDir == null);
  final dartMsixOptions = packagingTool == MsixPackagingTool.dartMsix
      ? _dartMsixOptions(
          config,
          projectDir: resolvedProjectDir,
          bundleDir: bundleDir,
          flavor: options.flavor,
        )
      : const <String>[];

  if (packagingTool == MsixPackagingTool.makeAppx) {
    final makeAppxPath = locateWindowsSdkTool(
      context,
      'MakeAppx.exe',
      host: effectiveHost,
      kitsRoot: kitsRoot,
    );
    if (makeAppxPath == null) {
      throw const ShipException(
        '`MakeAppx.exe` not found on PATH or under Windows Kits SDK',
        exitCode: ExitCode.missingTool,
      );
    }

    if (shouldRunFlutter) {
      await _runFlutterBuildWindows(
        context,
        projectDir: resolvedProjectDir,
        version: resolvedVersion,
        options: options,
      );
    }

    final effectiveBundlePath = bundleDir != null
        ? resolveAgainstRoot(context, bundleDir, label: 'MSIX bundleDir')
        : p.joinAll([
            resolvedProjectDir,
            'build',
            'windows',
            normalizedArch,
            // A flavored build has a directory of its own.
            ?options.flavor,
            'runner',
            'Release',
          ]);
    final bundleDirectory = Directory(effectiveBundlePath);
    if (!bundleDirectory.existsSync()) {
      throw ShipException(
        'Windows application bundle directory does not exist: '
        '`$effectiveBundlePath`',
        exitCode: ExitCode.invalidFile,
      );
    }

    await context.withScratchDir((scratchDir) async {
      final stagingDir = Directory(p.join(scratchDir.path, 'staging'))
        ..createSync(recursive: true);
      _copyDirectoryNoLinks(bundleDirectory, stagingDir);
      _copyLogoIfPresent(
        config: config,
        projectDir: resolvedProjectDir,
        stagingDir: stagingDir,
      );
      File(
        p.join(stagingDir.path, 'AppxManifest.xml'),
      ).writeAsStringSync(manifestXml, flush: true);
      _requireManifestFiles(
        config: config,
        stagingDir: stagingDir,
        projectDir: resolvedProjectDir,
      );

      final outFile = File(resolvedOutputPath);
      outFile.parent.createSync(recursive: true);

      final result = await context.capture([
        makeAppxPath,
        'pack',
        '/d',
        stagingDir.path,
        '/p',
        resolvedOutputPath,
        '/o',
      ], workingDirectory: context.root);

      if (context.isInterrupted) {
        throw const ShipException('MakeAppx packaging cancelled (interrupted)');
      }
      if (result.exitCode != ExitCode.success) {
        final detail = summarizeProcessOutput(result);
        throw ShipException(
          '`MakeAppx.exe pack` failed (exit ${result.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}',
          exitCode: result.exitCode == ExitCode.missingTool
              ? ExitCode.missingTool
              : ExitCode.taskFailed,
        );
      }
    }, prefix: 'xtask_msix_');
  } else {
    final dartPath = context.which('dart') ?? context.which('dart.exe');
    if (dartPath == null || dartPath.isEmpty) {
      throw const ShipException(
        '`dart` not found on PATH; required for `dart run msix:create`',
        exitCode: ExitCode.missingTool,
      );
    }

    if (shouldRunFlutter) {
      await _runFlutterBuildWindows(
        context,
        projectDir: resolvedProjectDir,
        version: resolvedVersion,
        options: options,
      );
    }

    final msixVersion = config.forMicrosoftStore
        ? resolvedVersion.msixStoreVersion
        : resolvedVersion.msixSideloadVersion;
    final outDir = p.dirname(resolvedOutputPath);
    final outName = p.basenameWithoutExtension(resolvedOutputPath);
    validateOptionValue(outName, label: 'MSIX output name');
    validateOptionValue(config.identityName, label: 'MSIX identityName');
    validateOptionValue(config.publisher, label: 'MSIX publisher');
    validateOptionValue(config.displayName, label: 'MSIX displayName');
    validateOptionValue(
      config.publisherDisplayName,
      label: 'MSIX publisherDisplayName',
    );
    Directory(outDir).createSync(recursive: true);

    final argv = <String>[
      dartPath,
      'run',
      'msix:create',
      '--build-windows',
      'false',
      '--output-path',
      outDir,
      '--output-name',
      outName,
      '--version',
      msixVersion,
      '--identity-name',
      config.identityName.trim(),
      '--publisher',
      config.publisher.trim(),
      '--display-name',
      config.displayName.trim(),
      '--publisher-display-name',
      config.publisherDisplayName.trim(),
      '--architecture',
      normalizedArch,
      ...dartMsixOptions,
      if (config.forMicrosoftStore) '--store',
      if (!config.forMicrosoftStore && signer != null) ...[
        '--sign-msix',
        'false',
        '--install-certificate',
        'false',
      ],
    ];

    final exitCode = await context.run(
      argv,
      workingDirectory: resolvedProjectDir,
    );
    if (context.isInterrupted) {
      throw const ShipException('`dart run msix:create` cancelled');
    }
    if (exitCode != ExitCode.success) {
      throw ShipException(
        '`dart run msix:create` failed (exit $exitCode)',
        exitCode: exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }
  }

  final outFile = File(resolvedOutputPath);
  if (!outFile.existsSync()) {
    throw ShipException(
      'MSIX build finished but expected artifact does not exist: '
      '`$resolvedOutputPath`',
    );
  }

  var signed = false;
  if (config.forMicrosoftStore) {
    if (signer != null) {
      context.log(
        'skipping Authenticode signing for Microsoft Store MSIX '
        '(Microsoft Store re-signs packages on ingestion)',
      );
    }
  } else if (signer != null) {
    await signWindowsBinary(
      context,
      resolvedOutputPath,
      signer: signer,
      host: host,
      kitsRoot: kitsRoot,
    );
    signed = true;
  }

  if (verify) {
    await verifyWindowsArtifact(
      context,
      resolvedOutputPath,
      expectedMsix: config,
      expectedVersion: resolvedVersion,
      verifySignature: signed,
      host: host,
      kitsRoot: kitsRoot,
    );
  }

  context.log('✓ built Windows MSIX `${p.basename(resolvedOutputPath)}`');
  return outFile;
}

/// Returns an `xtask` [Verb] wrapping [buildWindowsMsix].
Verb windowsBuildMsix({
  required MsixConfig config,
  required String outputPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  String projectDir = '.',
  String? bundleDir,
  bool? runFlutterBuild,
  MsixPackagingTool packagingTool = MsixPackagingTool.makeAppx,
  WindowsSigner? signer,
  bool verify = true,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  ShipHost? host,
  Directory? kitsRoot,
}) => shipVerb('windowsBuildMsix', (context) async {
  await buildWindowsMsix(
    context,
    config: config,
    outputPath: outputPath,
    version: version,
    buildNumber: buildNumber,
    projectDir: projectDir,
    bundleDir: bundleDir,
    runFlutterBuild: runFlutterBuild,
    packagingTool: packagingTool,
    signer: signer,
    verify: verify,
    options: options,
    host: host,
    kitsRoot: kitsRoot,
  );
});

Future<void> _runFlutterBuildWindows(
  VerbContext context, {
  required String projectDir,
  required AppVersion version,
  required FlutterBuildOptions options,
}) async {
  final flutterPath = context.which('flutter') ?? context.which('flutter.bat');
  if (flutterPath == null || flutterPath.isEmpty) {
    throw const ShipException(
      '`flutter` not found on PATH',
      exitCode: ExitCode.missingTool,
    );
  }
  final argv = <String>[
    flutterPath,
    'build',
    'windows',
    '--release',
    ...options.args(
      buildName: version.versionName,
      buildNumber: '${version.buildNumber}',
    ),
  ];

  final exitCode = await context.run(argv, workingDirectory: projectDir);
  if (context.isInterrupted) {
    throw const ShipException('`flutter build windows` cancelled');
  }
  if (exitCode != ExitCode.success) {
    throw ShipException(
      '`flutter build windows --release` failed (exit $exitCode)',
      exitCode: exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
    );
  }
}

/// The `msix:create` options for the [config] fields it can take, refusing
/// the fields, and the [bundleDir], that only MakeAppx can honour.
///
/// An optional field left at its default is not passed, so `msix_config` in
/// the project's pubspec still applies to it.
List<String> _dartMsixOptions(
  MsixConfig config, {
  required String projectDir,
  required String? bundleDir,
  required String? flavor,
}) {
  Never refuse(String what) => throw ShipException(
    '$what. Use `packagingTool: MsixPackagingTool.makeAppx`, which takes it',
    exitCode: ExitCode.invalidFile,
  );

  const defaults = MsixConfig(
    identityName: '',
    publisher: '',
    displayName: '',
    publisherDisplayName: '',
    executable: '',
  );

  if (bundleDir != null) {
    refuse(
      '`msix:create` cannot take `bundleDir`: it packs the Flutter build of '
      'the project',
    );
  }
  if (flavor != null) {
    refuse(
      '`msix:create` cannot take `flavor`: it packs the unflavored build '
      'directory',
    );
  }
  if (config.description?.trim().isNotEmpty ?? false) {
    refuse(
      '`msix:create` cannot take `MsixConfig.description`: it reads '
      '`description` from pubspec.yaml',
    );
  }
  if (config.maxOsVersionTested.trim() != defaults.maxOsVersionTested) {
    refuse('`msix:create` cannot take `MsixConfig.maxOsVersionTested`');
  }
  final architecture = config.architecture.trim().toLowerCase();
  if (architecture != 'x64' && architecture != 'arm64') {
    refuse(
      '`msix:create` takes only x64 or arm64 as `MsixConfig.architecture`, '
      'not `${config.architecture}`',
    );
  }

  // `msix:create` has no option for the executable: it takes BINARY_NAME.
  final cmake = File(p.join(projectDir, 'windows', 'CMakeLists.txt'));
  final binaryName = cmake.existsSync()
      ? _cmakeBinaryNamePattern.firstMatch(cmake.readAsStringSync())?.group(1)
      : null;
  final executable = validateAndNormalizeMsixRelativePath(
    config.executable,
    fieldName: 'MsixConfig.executable',
  );
  final found = binaryName == null
      ? 'which was not found'
      : 'here `$binaryName.exe`';
  if (binaryName == null ||
      executable.toLowerCase() != '$binaryName.exe'.toLowerCase()) {
    refuse(
      '`msix:create` cannot take `MsixConfig.executable`: it uses BINARY_NAME '
      'of `windows/CMakeLists.txt`, $found',
    );
  }

  final options = <String>[];

  if (!_sameStrings(config.capabilities, defaults.capabilities)) {
    final names = [
      for (final capability in config.capabilities)
        _msixPackageCapabilityName(capability.trim()) ??
            refuse(
              '`msix:create` cannot take `$capability` of '
              '`MsixConfig.capabilities`: it would leave it out of the '
              'manifest',
            ),
    ];
    if (names.isNotEmpty) {
      options.addAll(['--capabilities', names.join(',')]);
    }
  }

  if (config.logoPath case final raw? when raw.trim().isNotEmpty) {
    final logo = validateAndNormalizeMsixRelativePath(
      raw,
      fieldName: 'MsixConfig.logoPath',
    );
    validateOptionValue(logo, label: 'MsixConfig.logoPath');
    // Unlike MakeAppx, `msix:create` reads it from the project only.
    final source = p.joinAll([projectDir, ...logo.split(r'\')]);
    if (!File(source).existsSync()) {
      refuse(
        '`MsixConfig.logoPath` `$raw` is not a file in the project, the only '
        'place `msix:create` reads it from',
      );
    }
    options.addAll(['--logo-path', logo]);
  }

  final minOsVersion = config.minOsVersion.trim();
  if (minOsVersion != defaults.minOsVersion) {
    options.addAll(['--os-min-version', minOsVersion]);
  }
  return options;
}

/// [capability] as `msix:create` spells it, or `null` when that package would
/// not declare the element it asks for.
String? _msixPackageCapabilityName(String capability) {
  final colon = capability.indexOf(':');
  final prefix = colon < 0 ? null : capability.substring(0, colon);
  final name = capability.substring(colon + 1).trim();
  final known = prefix == null
      ? _msixPackageCapabilities.values.any((names) => names.contains(name))
      : _msixPackageCapabilities[prefix]?.contains(name) ?? false;
  return known ? name : null;
}

bool _sameStrings(List<String> a, List<String> b) =>
    a.length == b.length &&
    Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);

void _copyDirectoryNoLinks(Directory source, Directory destination) {
  final children = source.listSync(followLinks: false)
    ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
  for (final entity in children) {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw ShipException(
        'refusing symbolic link while staging MSIX bundle: `${entity.path}`',
        exitCode: ExitCode.invalidFile,
      );
    }
    final targetPath = p.join(destination.path, p.basename(entity.path));
    if (type == FileSystemEntityType.file) {
      File(entity.path).copySync(targetPath);
    } else if (type == FileSystemEntityType.directory) {
      final childDest = Directory(targetPath)..createSync(recursive: true);
      _copyDirectoryNoLinks(Directory(entity.path), childDest);
    }
  }
}

void _copyLogoIfPresent({
  required MsixConfig config,
  required String projectDir,
  required Directory stagingDir,
}) {
  final effectiveLogo = (config.logoPath?.trim().isNotEmpty ?? false)
      ? config.logoPath!.trim()
      : r'Assets\StoreLogo.png';
  final normalizedLogo = validateAndNormalizeMsixRelativePath(
    effectiveLogo,
    fieldName: 'MsixConfig.logoPath',
  );
  final segments = normalizedLogo.split(r'\');
  final stagedLogoPath = p.normalize(p.joinAll([stagingDir.path, ...segments]));
  if (!p.isWithin(stagingDir.path, stagedLogoPath)) {
    return;
  }
  if (File(stagedLogoPath).existsSync()) {
    return;
  }
  final sourceLogoPath = p.joinAll([projectDir, ...segments]);
  if (FileSystemEntity.typeSync(sourceLogoPath, followLinks: false) ==
      FileSystemEntityType.file) {
    File(stagedLogoPath).parent.createSync(recursive: true);
    File(sourceLogoPath).copySync(stagedLogoPath);
  }
}

/// Refuses before MakeAppx when a file the manifest names is not staged.
///
/// MakeAppx reports the same gap late and without the config field. The
/// default logo `Assets\StoreLogo.png` is not part of a stock Flutter
/// project, so this is the usual first failure.
void _requireManifestFiles({
  required MsixConfig config,
  required Directory stagingDir,
  required String projectDir,
}) {
  final logo = (config.logoPath?.trim().isNotEmpty ?? false)
      ? config.logoPath!.trim()
      : r'Assets\StoreLogo.png';
  final referenced = <({String field, String path})>[
    (field: 'MsixConfig.executable', path: config.executable),
    (field: 'MsixConfig.logoPath', path: logo),
  ];
  for (final ref in referenced) {
    final normalized = validateAndNormalizeMsixRelativePath(
      ref.path,
      fieldName: ref.field,
    );
    final staged = p.joinAll([stagingDir.path, ...normalized.split(r'\')]);
    if (!File(staged).existsSync()) {
      throw ShipException(
        'the MSIX manifest references `$normalized`, which is not in the '
        'staged package (bundle or `$projectDir`); add the file or point '
        '`${ref.field}` at one that exists',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

String _resolveDirPath(VerbContext context, String directory) {
  try {
    return context.directory(directory).path;
  } on Object catch (error) {
    throw ShipException(
      'invalid project directory `$directory`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
}

String validateOptionValue(String raw, {required String label}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed.startsWith('-') ||
      trimmed.contains('\n') ||
      trimmed.contains('\r') ||
      trimmed.contains('\x00')) {
    throw ShipException(
      'invalid $label `$raw`: must be non-empty, single-line, and not start '
      'with `-`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed;
}
