/// Windows MSIX manifest generation, MSIX packaging (`MakeAppx.exe` /
/// `dart run msix:create`), Inno Setup / WiX installer builds, and `.msix` /
/// `.msixbundle` / `.exe` / `.msi` artifact verification.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'platform.dart';
import 'secret.dart';
import 'version.dart';
import 'windows_config.dart';
import 'windows_signing.dart';
import 'zip.dart';

final _fourPartVersionPattern = RegExp(
  r'^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$',
);
final _architecturePattern = RegExp(
  r'^(x64|x86|arm|arm64|neutral)$',
  caseSensitive: false,
);
final _wixArchitecturePattern = RegExp(
  r'^(x86|x64|arm64)$',
  caseSensitive: false,
);
final _windowsDrivePrefix = RegExp('^[A-Za-z]:');
// The same expression `msix:create` finds the executable with.
final _cmakeBinaryNamePattern = RegExp(
  r'set\s*\(\s*BINARY_NAME\s+"([^"]+)"\s*\)',
  caseSensitive: false,
);
final _xmlCommentPattern = RegExp('<!--.*?-->', dotAll: true);
final _identityTagPattern = RegExp(
  r'''<Identity(?=\s|/?>)((?:"[^"]*"|'[^']*'|[^>"'])*)/?>''',
  dotAll: true,
);
final _xmlAttributePattern = RegExp(
  r'''([A-Za-z_][A-Za-z0-9_.:-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
);
final _xmlEntityPattern = RegExp(
  '&(?:#x([0-9A-Fa-f]+)|#([0-9]+)|([A-Za-z]+));',
);

const _restrictedCapabilities = <String>{
  'allowElevation',
  'appCaptureServices',
  'appDiagnostics',
  'broadFileSystemAccess',
  'confirmAppClose',
  'customInstallActions',
  'expandedResources',
  'extendedBackgroundTaskTime',
  'extendedExecutionUnconstrained',
  'inputForegroundObservation',
  'inputInjectionBrokered',
  'localSystemServices',
  'modifiableApp',
  'packageManagement',
  'packageQuery',
  'packagedServices',
  'runFullTrust',
  'unvirtualizedResources',
};

const _uapCapabilities = <String>{
  'appointments',
  'blockedChatMessages',
  'chat',
  'contacts',
  'documentsLibrary',
  'enterpriseAuthentication',
  'musicLibrary',
  'objects3D',
  'phoneCall',
  'picturesLibrary',
  'removableStorage',
  'sharedUserCertificates',
  'userAccountInformation',
  'videosLibrary',
  'voipCall',
};

// Capabilities whose element lives in a versioned uap namespace instead of
// `uap:` or `DeviceCapability`. Source: learn.microsoft.com "App capability
// declarations": graphicsCapture is defined in `uap6:Capability`;
// graphicsCaptureWithoutBorder and graphicsCaptureProgrammatic in
// `uap11:Capability`.
const _versionedUapCapabilities = <String, String>{
  'graphicsCapture': 'uap6',
  'graphicsCaptureProgrammatic': 'uap11',
  'graphicsCaptureWithoutBorder': 'uap11',
};

const _versionedUapNamespaces = <String, String>{
  'uap6': 'http://schemas.microsoft.com/appx/manifest/uap/windows10/6',
  'uap11': 'http://schemas.microsoft.com/appx/manifest/uap/windows10/11',
};

const _deviceCapabilities = <String>{
  'activity',
  'bluetooth',
  'gazeInput',
  'humanPresence',
  'humaninterfacedevice',
  'location',
  'lowLevel',
  'microphone',
  'optical',
  'pointOfService',
  'proximity',
  'radios',
  'serialcommunication',
  'usb',
  'webcam',
  'wiFiControl',
};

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

/// Metadata inspected from a built Windows release artifact by
/// [verifyWindowsArtifact].
final class WindowsArtifactInfo {
  /// Creates a [WindowsArtifactInfo].
  const WindowsArtifactInfo({
    required this.path,
    this.identityName,
    this.publisher,
    this.version,
    this.processorArchitecture,
  });

  /// Normalized path of the inspected artifact.
  final String path;

  /// MSIX `Identity/@Name`, or `null` for non-MSIX installers.
  final String? identityName;

  /// MSIX `Identity/@Publisher`, or `null` for non-MSIX installers.
  final String? publisher;

  /// MSIX 4-part `Identity/@Version`, or `null` for non-MSIX installers.
  final String? version;

  /// MSIX `Identity/@ProcessorArchitecture`, or `null` when absent.
  final String? processorArchitecture;
}

/// Generates a Windows 10/11 `AppxManifest.xml` document from [config] and
/// [version] with strict XML escaping.
///
/// Uses [AppVersion.msixStoreVersion] (`Major.Minor.Patch.0`) when
/// [MsixConfig.forMicrosoftStore] is `true`, and
/// [AppVersion.msixSideloadVersion] (`Major.Minor.Patch.Build`) when `false`.
String generateAppxManifestXml(MsixConfig config, AppVersion version) {
  _validateMsixConfig(config);

  final String msixVersion;
  try {
    msixVersion = config.forMicrosoftStore
        ? version.msixStoreVersion
        : version.msixSideloadVersion;
  } on FormatException catch (error) {
    throw ShipException(
      'cannot format MSIX version from `$version`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }

  final normalizedArch = config.architecture.trim().toLowerCase();
  final executable = _validateAndNormalizeMsixRelativePath(
    config.executable,
    fieldName: 'MsixConfig.executable',
  );
  final logo = (config.logoPath?.trim().isNotEmpty ?? false)
      ? _validateAndNormalizeMsixRelativePath(
          config.logoPath!,
          fieldName: 'MsixConfig.logoPath',
        )
      : r'Assets\StoreLogo.png';
  final description = (config.description?.trim().isNotEmpty ?? false)
      ? config.description!.trim()
      : config.displayName.trim();

  final escapedIdentityName = escapeXmlStrict(
    config.identityName.trim(),
    fieldName: 'MsixConfig.identityName',
  );
  final escapedPublisher = escapeXmlStrict(
    config.publisher.trim(),
    fieldName: 'MsixConfig.publisher',
  );
  final escapedVersion = escapeXmlStrict(msixVersion, fieldName: 'version');
  final escapedArch = escapeXmlStrict(
    normalizedArch,
    fieldName: 'MsixConfig.architecture',
  );
  final escapedDisplayName = escapeXmlStrict(
    config.displayName.trim(),
    fieldName: 'MsixConfig.displayName',
  );
  final escapedPublisherDisplayName = escapeXmlStrict(
    config.publisherDisplayName.trim(),
    fieldName: 'MsixConfig.publisherDisplayName',
  );
  final escapedLogo = escapeXmlStrict(logo, fieldName: 'MsixConfig.logoPath');
  final escapedMinOs = escapeXmlStrict(
    config.minOsVersion.trim(),
    fieldName: 'MsixConfig.minOsVersion',
  );
  final escapedMaxOs = escapeXmlStrict(
    config.maxOsVersionTested.trim(),
    fieldName: 'MsixConfig.maxOsVersionTested',
  );
  final escapedExecutable = escapeXmlStrict(
    executable,
    fieldName: 'MsixConfig.executable',
  );
  final escapedDescription = escapeXmlStrict(
    description,
    fieldName: 'MsixConfig.description',
  );

  // Resolve, deduplicate, and sort capabilities in
  // AppxManifestSchema.xsd CT_Capabilities sequence order:
  // tier 0: <Capability>
  // tier 1: <uap:Capability>
  // tier 2: <rescap:Capability>
  // tier 3: <DeviceCapability>
  final resolvedCapabilities =
      <({int tier, int index, String element, String? namespace})>[];
  final seenCapabilities = <String>{};
  for (var i = 0; i < config.capabilities.length; i++) {
    final cap = config.capabilities[i].trim();
    if (cap.isEmpty) {
      continue;
    }
    final resolved = _resolveCapabilityXml(cap);
    if (seenCapabilities.add(resolved.element)) {
      resolvedCapabilities.add((
        tier: resolved.tier,
        index: i,
        element: resolved.element,
        namespace: resolved.namespace,
      ));
    }
  }
  resolvedCapabilities.sort((a, b) {
    final tierCmp = a.tier.compareTo(b.tier);
    return tierCmp != 0 ? tierCmp : a.index.compareTo(b.index);
  });

  final extraNamespaces =
      <String>{
        for (final cap in resolvedCapabilities) ?cap.namespace,
      }.toList()..sort(
        (a, b) => int.parse(a.substring(3)).compareTo(
          int.parse(b.substring(3)),
        ),
      );
  final extraXmlns = [
    for (final prefix in extraNamespaces)
      ' xmlns:$prefix="${_versionedUapNamespaces[prefix]}"',
  ].join();
  final ignorable = ['uap', 'rescap', ...extraNamespaces].join(' ');

  final buf = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="utf-8"?>')
    ..writeln(
      '<Package'
      ' xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"'
      ' xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"'
      ' xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"'
      '$extraXmlns'
      ' IgnorableNamespaces="$ignorable">',
    )
    ..writeln(
      '  <Identity'
      ' Name="$escapedIdentityName"'
      ' Publisher="$escapedPublisher"'
      ' Version="$escapedVersion"'
      ' ProcessorArchitecture="$escapedArch" />',
    )
    ..writeln('  <Properties>')
    ..writeln('    <DisplayName>$escapedDisplayName</DisplayName>')
    ..writeln(
      '    <PublisherDisplayName>'
      '$escapedPublisherDisplayName'
      '</PublisherDisplayName>',
    )
    ..writeln('    <Logo>$escapedLogo</Logo>')
    ..writeln('  </Properties>')
    ..writeln('  <Dependencies>')
    ..writeln(
      '    <TargetDeviceFamily'
      ' Name="Windows.Desktop"'
      ' MinVersion="$escapedMinOs"'
      ' MaxVersionTested="$escapedMaxOs" />',
    )
    ..writeln('  </Dependencies>')
    ..writeln('  <Resources>')
    ..writeln('    <Resource Language="en-us" />')
    ..writeln('  </Resources>')
    ..writeln('  <Applications>')
    ..writeln(
      '    <Application'
      ' Id="App"'
      ' Executable="$escapedExecutable"'
      ' EntryPoint="Windows.FullTrustApplication">',
    )
    ..writeln(
      '      <uap:VisualElements'
      ' DisplayName="$escapedDisplayName"'
      ' Description="$escapedDescription"'
      ' BackgroundColor="transparent"'
      ' Square150x150Logo="$escapedLogo"'
      ' Square44x44Logo="$escapedLogo" />',
    )
    ..writeln('    </Application>')
    ..writeln('  </Applications>');

  if (resolvedCapabilities.isNotEmpty) {
    buf.writeln('  <Capabilities>');
    for (final cap in resolvedCapabilities) {
      buf.writeln('    ${cap.element}');
    }
    buf.writeln('  </Capabilities>');
  }

  buf.writeln('</Package>');
  return buf.toString();
}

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
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  bool obfuscate = false,
  String? splitDebugInfo,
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

  _validateFlutterBuildFlags(
    obfuscate: obfuscate,
    splitDebugInfo: splitDebugInfo,
    dartDefines: dartDefines,
    dartDefineFromFile: dartDefineFromFile,
  );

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
        dartDefines: dartDefines,
        dartDefineFromFile: dartDefineFromFile,
        obfuscate: obfuscate,
        splitDebugInfo: splitDebugInfo,
      );
    }

    final effectiveBundlePath = bundleDir != null
        ? resolveAgainstRoot(context, bundleDir, label: 'MSIX bundleDir')
        : p.join(
            resolvedProjectDir,
            'build',
            'windows',
            normalizedArch,
            'runner',
            'Release',
          );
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
        dartDefines: dartDefines,
        dartDefineFromFile: dartDefineFromFile,
        obfuscate: obfuscate,
        splitDebugInfo: splitDebugInfo,
      );
    }

    final msixVersion = config.forMicrosoftStore
        ? resolvedVersion.msixStoreVersion
        : resolvedVersion.msixSideloadVersion;
    final outDir = p.dirname(resolvedOutputPath);
    final outName = p.basenameWithoutExtension(resolvedOutputPath);
    _validateOptionValue(outName, label: 'MSIX output name');
    _validateOptionValue(config.identityName, label: 'MSIX identityName');
    _validateOptionValue(config.publisher, label: 'MSIX publisher');
    _validateOptionValue(config.displayName, label: 'MSIX displayName');
    _validateOptionValue(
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
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  bool obfuscate = false,
  String? splitDebugInfo,
  ShipHost? host,
  Directory? kitsRoot,
}) => (context) async {
  try {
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
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      host: host,
      kitsRoot: kitsRoot,
    );
    return ExitCode.success;
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
};

/// Builds a Windows `.exe` or `.msi` installer using Inno Setup (`ISCC.exe`)
/// or WiX Toolset (`wix build`), optionally signing [binariesToSign] before
/// packaging and signing/verifying the final installer with [signer].
Future<File> buildWindowsInstaller(
  VerbContext context, {
  required WindowsInstallerConfig installer,
  WindowsSigner? signer,
  List<String> binariesToSign = const <String>[],
  bool? verifySignature,
  ShipHost? host,
  Directory? kitsRoot,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isWindows) {
    throw ShipException(
      'Windows installer packaging requires a Windows host '
      '(current host: ${effectiveHost.operatingSystem})',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (context.isInterrupted) {
    throw const ShipException(
      'Windows installer build cancelled (interrupted)',
    );
  }

  final resolvedOutputPath = resolveAgainstRoot(
    context,
    installer.outputPath,
    label: 'installer outputPath',
  );
  final resolvedBinaries = <String>[
    for (final bin in binariesToSign)
      resolveAgainstRoot(context, bin, label: 'binary to sign'),
  ];
  for (final bin in resolvedBinaries) {
    if (!File(bin).existsSync()) {
      throw ShipException(
        'binary to sign before installer packaging does not exist: `$bin`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  final List<String> buildArgv;
  final String toolLabel;

  switch (installer) {
    case InnoSetupConfig(
      :final scriptPath,
      :final defines,
      :final outputDir,
      :final isccPath,
    ):
      final resolvedScript = resolveAgainstRoot(
        context,
        scriptPath,
        label: 'Inno Setup scriptPath',
      );
      if (!File(resolvedScript).existsSync()) {
        throw ShipException(
          'Inno Setup script does not exist: `$scriptPath`',
          exitCode: ExitCode.invalidFile,
        );
      }
      final executable = _resolveExplicitOrPathTool(
        context,
        explicit: isccPath,
        candidates: const ['ISCC.exe', 'iscc'],
        missingMessage: 'Inno Setup compiler (`ISCC.exe`) not found on PATH',
      );
      // ISCC names its output only through the script's OutputDir and
      // OutputBaseFilename, and `/O` and `/F` override them. Pass both so the
      // installer lands at `outputPath` (jrsoftware.org ishelp, "Compiler
      // Command-Line Parameters"); Inno Setup always writes an `.exe`.
      if (!resolvedOutputPath.toLowerCase().endsWith('.exe')) {
        throw ShipException(
          'Inno Setup always produces an `.exe`; InnoSetupConfig.outputPath '
          'must end with `.exe`, got `${installer.outputPath}`',
          exitCode: ExitCode.invalidFile,
        );
      }
      final outputDirectory = p.dirname(resolvedOutputPath);
      if (outputDir != null &&
          !p.equals(
            resolveAgainstRoot(
              context,
              outputDir,
              label: 'Inno Setup outputDir',
            ),
            outputDirectory,
          )) {
        throw ShipException(
          'InnoSetupConfig.outputDir `$outputDir` is not the directory of '
          'outputPath `${installer.outputPath}`; ISCC would write the '
          'installer elsewhere',
          exitCode: ExitCode.invalidFile,
        );
      }
      toolLabel = 'ISCC.exe';
      buildArgv = <String>[
        executable,
        for (final MapEntry(:key, :value) in defines.entries)
          '/D${_validateDefineKey(key)}=${_validateDefineValue(key, value)}',
        '/O$outputDirectory',
        '/F${p.basenameWithoutExtension(resolvedOutputPath)}',
        resolvedScript,
      ];

    case WixInstallerConfig(
      :final sourcePaths,
      :final defines,
      :final extensions,
      :final architecture,
      :final wixPath,
    ):
      if (sourcePaths.isEmpty) {
        throw const ShipException(
          'WiX installer build requires at least one `.wxs` source file',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (!_wixArchitecturePattern.hasMatch(architecture.trim())) {
        throw ShipException(
          'invalid WiX architecture `$architecture` '
          '(expected x86, x64, or arm64)',
          exitCode: ExitCode.invalidFile,
        );
      }
      final normalizedWixArch = architecture.trim().toLowerCase();
      final resolvedSources = <String>[];
      for (final src in sourcePaths) {
        final resolved = resolveAgainstRoot(
          context,
          src,
          label: 'WiX source file',
        );
        if (!File(resolved).existsSync()) {
          throw ShipException(
            'WiX source file does not exist: `$src`',
            exitCode: ExitCode.invalidFile,
          );
        }
        resolvedSources.add(resolved);
      }
      final executable = _resolveExplicitOrPathTool(
        context,
        explicit: wixPath,
        candidates: const ['wix', 'wix.exe'],
        missingMessage: 'WiX Toolset (`wix`) not found on PATH',
      );
      toolLabel = 'wix build';
      buildArgv = <String>[
        executable,
        'build',
        '-arch',
        normalizedWixArch,
        for (final MapEntry(:key, :value) in defines.entries) ...[
          '-d',
          '${_validateDefineKey(key)}=${_validateDefineValue(key, value)}',
        ],
        for (final ext in extensions)
          if (ext.trim().isNotEmpty) ...[
            '-ext',
            _validateOptionValue(ext, label: 'WiX extension'),
          ],
        '-o',
        resolvedOutputPath,
        ...resolvedSources,
      ];
  }

  Future<void> runBuildStep(WindowsSigningSession? session) async {
    if (session != null) {
      for (final bin in resolvedBinaries) {
        await signWindowsBinary(
          context,
          bin,
          session: session,
          host: host,
          kitsRoot: kitsRoot,
        );
      }
    }

    File(resolvedOutputPath).parent.createSync(recursive: true);

    final result = await context.capture(
      buildArgv,
      workingDirectory: context.root,
    );
    if (context.isInterrupted) {
      throw ShipException('`$toolLabel` cancelled (interrupted)');
    }
    if (result.exitCode != ExitCode.success) {
      final detail = summarizeProcessOutput(result);
      throw ShipException(
        '`$toolLabel` failed (exit ${result.exitCode})'
        '${detail.isEmpty ? '' : ': $detail'}',
        exitCode: result.exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }

    final outFile = File(resolvedOutputPath);
    if (!outFile.existsSync()) {
      throw ShipException(
        '`$toolLabel` finished but expected installer does not exist: '
        '`$resolvedOutputPath`',
      );
    }

    if (session != null) {
      await signWindowsBinary(
        context,
        resolvedOutputPath,
        session: session,
        host: host,
        kitsRoot: kitsRoot,
      );
    }
  }

  if (signer != null) {
    await withWindowsSigning(
      context,
      signer,
      runBuildStep,
      host: host,
      kitsRoot: kitsRoot,
    );
  } else {
    await runBuildStep(null);
  }

  final shouldVerify = verifySignature ?? (signer != null);
  if (shouldVerify) {
    await verifyWindowsSignature(
      context,
      resolvedOutputPath,
      host: host,
      kitsRoot: kitsRoot,
    );
  }

  context.log(
    '✓ built Windows installer `${p.basename(resolvedOutputPath)}`',
  );
  return File(resolvedOutputPath);
}

/// Returns an `xtask` [Verb] wrapping [buildWindowsInstaller].
Verb windowsBuildInstaller({
  required WindowsInstallerConfig installer,
  WindowsSigner? signer,
  List<String> binariesToSign = const <String>[],
  bool? verifySignature,
  ShipHost? host,
  Directory? kitsRoot,
}) => (context) async {
  try {
    await buildWindowsInstaller(
      context,
      installer: installer,
      signer: signer,
      binariesToSign: binariesToSign,
      verifySignature: verifySignature,
      host: host,
      kitsRoot: kitsRoot,
    );
    return ExitCode.success;
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
};

/// Inspects and validates a built Windows release artifact (`.msix`,
/// `.msixbundle`, `.exe`, or `.msi`).
///
/// For `.msix` and `.msixbundle`, opens the archive with [ZipReader], parses
/// `AppxManifest.xml` (or `AppxMetadata/AppxBundleManifest.xml`), validates
/// `Identity/@Name`, `Identity/@Publisher`, and 4-part `Identity/@Version`,
/// and enforces a `0` fourth version component whenever
/// [MsixConfig.forMicrosoftStore] is `true`.
///
/// When [verifySignature] is `true`, also verifies Authenticode signing via
/// [verifyWindowsSignature].
Future<WindowsArtifactInfo> verifyWindowsArtifact(
  VerbContext context,
  String artifactPath, {
  MsixConfig? expectedMsix,
  AppVersion? expectedVersion,
  bool verifySignature = false,
  ShipHost? host,
  Directory? kitsRoot,
}) async {
  final resolvedPath = resolveAgainstRoot(
    context,
    artifactPath,
    label: 'Windows artifact',
  );
  final file = File(resolvedPath);
  if (!file.existsSync()) {
    throw ShipException(
      'Windows artifact does not exist: `$artifactPath`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final lower = resolvedPath.toLowerCase();
  final isMsix = lower.endsWith('.msix');
  final isMsixBundle = lower.endsWith('.msixbundle');

  WindowsArtifactInfo info;
  if (isMsix || isMsixBundle) {
    info = _inspectMsixArtifact(
      file,
      artifactPath: artifactPath,
      isBundle: isMsixBundle,
      expectedMsix: expectedMsix,
      expectedVersion: expectedVersion,
    );
  } else {
    if (expectedMsix != null) {
      throw ShipException(
        'expected an `.msix` or `.msixbundle` artifact when `expectedMsix` '
        'is provided, got `$artifactPath`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (file.lengthSync() == 0) {
      throw ShipException(
        'Windows artifact `$artifactPath` is empty (0 bytes)',
        exitCode: ExitCode.invalidFile,
      );
    }
    info = WindowsArtifactInfo(path: resolvedPath);
  }

  if (verifySignature) {
    await verifyWindowsSignature(
      context,
      resolvedPath,
      host: host,
      kitsRoot: kitsRoot,
    );
  }

  return info;
}

WindowsArtifactInfo _inspectMsixArtifact(
  File file, {
  required String artifactPath,
  required bool isBundle,
  required MsixConfig? expectedMsix,
  required AppVersion? expectedVersion,
}) {
  final ZipReader reader;
  try {
    reader = ZipReader.fromFile(file);
  } on ZipException catch (error) {
    throw ShipException(
      'invalid MSIX ZIP archive `$artifactPath`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  } on FileSystemException catch (error) {
    throw ShipException(
      'cannot read MSIX archive `$artifactPath`: '
      '${error.osError?.message ?? error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }

  final targetName = isBundle
      ? 'AppxMetadata/AppxBundleManifest.xml'
      : 'AppxManifest.xml';
  var entry = reader.readEntry(targetName);
  if (entry == null) {
    final lowerTarget = targetName.toLowerCase();
    final matches = reader.findEntries(
      (name) => name.toLowerCase() == lowerTarget,
    );
    if (matches.isNotEmpty) {
      entry = matches.first;
    }
  }
  if (entry == null) {
    throw ShipException(
      'MSIX archive `$artifactPath` is missing `$targetName`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final String xml;
  try {
    final raw = utf8.decode(entry.bytes);
    xml = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
  } on FormatException {
    throw ShipException(
      '`$targetName` inside `$artifactPath` is not valid UTF-8',
      exitCode: ExitCode.invalidFile,
    );
  }

  final attrs = _parseIdentityAttributes(xml, artifactPath: artifactPath);
  final name = attrs['Name'];
  final publisher = attrs['Publisher'];
  final versionStr = attrs['Version'];
  final rawArchitecture = attrs['ProcessorArchitecture'];
  final architecture =
      !isBundle && (rawArchitecture == null || rawArchitecture.isEmpty)
      ? 'neutral'
      : rawArchitecture;

  if (name == null || name.isEmpty) {
    throw ShipException(
      '`$targetName` in `$artifactPath` is missing `Identity/@Name`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (publisher == null || publisher.isEmpty) {
    throw ShipException(
      '`$targetName` in `$artifactPath` is missing `Identity/@Publisher`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (versionStr == null || versionStr.isEmpty) {
    throw ShipException(
      '`$targetName` in `$artifactPath` is missing `Identity/@Version`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final parts = _parseFourPartMsixVersion(versionStr, artifactPath);

  if (expectedMsix != null) {
    if (name != expectedMsix.identityName.trim()) {
      throw ShipException(
        'MSIX `Identity/@Name` mismatch in `$artifactPath`: expected '
        '`${expectedMsix.identityName.trim()}`, got `$name`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (publisher != expectedMsix.publisher.trim()) {
      throw ShipException(
        'MSIX `Identity/@Publisher` mismatch in `$artifactPath`: expected '
        '`${expectedMsix.publisher.trim()}`, got `$publisher`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (expectedMsix.forMicrosoftStore && parts.$4 != 0) {
      throw ShipException(
        'Microsoft Store MSIX `$artifactPath` has version `$versionStr`, but '
        'Microsoft Store requires the 4th version component to be `0` '
        '(`Major.Minor.Patch.0`)',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (!isBundle &&
        architecture != null &&
        architecture.toLowerCase() !=
            expectedMsix.architecture.trim().toLowerCase()) {
      throw ShipException(
        'MSIX `Identity/@ProcessorArchitecture` mismatch in `$artifactPath`: '
        'expected `${expectedMsix.architecture.trim().toLowerCase()}`, '
        'got `$architecture`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  if (expectedVersion != null) {
    if (expectedMsix != null) {
      final String expectedStr;
      try {
        expectedStr = expectedMsix.forMicrosoftStore
            ? expectedVersion.msixStoreVersion
            : expectedVersion.msixSideloadVersion;
      } on FormatException catch (error) {
        throw ShipException(
          'cannot format expected MSIX version from `$expectedVersion`: '
          '${error.message}',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (versionStr != expectedStr) {
        throw ShipException(
          'MSIX `Identity/@Version` mismatch in `$artifactPath`: expected '
          '`$expectedStr`, got `$versionStr`',
          exitCode: ExitCode.invalidFile,
        );
      }
    } else {
      final String storeVer;
      try {
        storeVer = expectedVersion.msixStoreVersion;
      } on FormatException catch (error) {
        throw ShipException(
          'cannot format expected MSIX version from `$expectedVersion`: '
          '${error.message}',
          exitCode: ExitCode.invalidFile,
        );
      }
      final String? sideloadVer;
      if (expectedVersion.buildNumber <= msixMaxComponent) {
        try {
          sideloadVer = expectedVersion.msixSideloadVersion;
        } on FormatException catch (error) {
          throw ShipException(
            'cannot format expected MSIX version from `$expectedVersion`: '
            '${error.message}',
            exitCode: ExitCode.invalidFile,
          );
        }
      } else {
        sideloadVer = null;
      }
      if (versionStr != storeVer &&
          (sideloadVer == null || versionStr != sideloadVer)) {
        final expectedLabel = sideloadVer == null || sideloadVer == storeVer
            ? '`$storeVer`'
            : '`$storeVer` or `$sideloadVer`';
        throw ShipException(
          'MSIX `Identity/@Version` mismatch in `$artifactPath`: expected '
          '$expectedLabel, got `$versionStr`',
          exitCode: ExitCode.invalidFile,
        );
      }
    }
  }

  return WindowsArtifactInfo(
    path: file.path,
    identityName: name,
    publisher: publisher,
    version: versionStr,
    processorArchitecture: architecture,
  );
}

void _validateFlutterBuildFlags({
  required bool obfuscate,
  required String? splitDebugInfo,
  required Map<String, String> dartDefines,
  required List<String> dartDefineFromFile,
}) {
  if (obfuscate && (splitDebugInfo == null || splitDebugInfo.trim().isEmpty)) {
    throw const ShipException(
      '`obfuscate: true` requires `splitDebugInfo` directory',
      exitCode: ExitCode.invalidFile,
    );
  }
  for (final MapEntry(:key, :value) in dartDefines.entries) {
    if (key.trim().isEmpty ||
        key.contains('=') ||
        key.contains('\r') ||
        key.contains('\n') ||
        key.contains('\x00')) {
      throw ShipException(
        'invalid dart-define key `$key`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (value.contains('\r') ||
        value.contains('\n') ||
        value.contains('\x00')) {
      throw ShipException(
        'invalid dart-define value for key `$key`: must not contain line '
        'breaks or NUL bytes',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  for (final file in dartDefineFromFile) {
    final trimmed = file.trim();
    if (trimmed.isEmpty ||
        trimmed.contains('\r') ||
        trimmed.contains('\n') ||
        trimmed.contains('\x00')) {
      throw const ShipException(
        'dartDefineFromFile path must be non-empty and free of control '
        'characters',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

Future<void> _runFlutterBuildWindows(
  VerbContext context, {
  required String projectDir,
  required AppVersion version,
  required Map<String, String> dartDefines,
  required List<String> dartDefineFromFile,
  required bool obfuscate,
  required String? splitDebugInfo,
}) async {
  final flutterPath = context.which('flutter') ?? context.which('flutter.bat');
  if (flutterPath == null || flutterPath.isEmpty) {
    throw const ShipException(
      '`flutter` not found on PATH',
      exitCode: ExitCode.missingTool,
    );
  }
  _validateFlutterBuildFlags(
    obfuscate: obfuscate,
    splitDebugInfo: splitDebugInfo,
    dartDefines: dartDefines,
    dartDefineFromFile: dartDefineFromFile,
  );

  final sortedDefineKeys = dartDefines.keys.toList()..sort();
  final argv = <String>[
    flutterPath,
    'build',
    'windows',
    '--release',
    '--build-name=${version.versionName}',
    '--build-number=${version.buildNumber}',
    for (final key in sortedDefineKeys)
      '--dart-define=$key=${dartDefines[key]}',
    for (final file in dartDefineFromFile)
      '--dart-define-from-file=${file.trim()}',
    if (obfuscate) '--obfuscate',
    if (splitDebugInfo case final dir? when dir.trim().isNotEmpty)
      '--split-debug-info=${dir.trim()}',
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

void _validateMsixConfig(MsixConfig config) {
  if (config.identityName.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.identityName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (config.publisher.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.publisher must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (config.displayName.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.displayName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (config.publisherDisplayName.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.publisherDisplayName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  _validateAndNormalizeMsixRelativePath(
    config.executable,
    fieldName: 'MsixConfig.executable',
  );
  if (config.logoPath case final rawLogo? when rawLogo.trim().isNotEmpty) {
    _validateAndNormalizeMsixRelativePath(
      rawLogo,
      fieldName: 'MsixConfig.logoPath',
    );
  }
  if (!_architecturePattern.hasMatch(config.architecture.trim())) {
    throw ShipException(
      'invalid MsixConfig.architecture `${config.architecture}` '
      '(expected x64, x86, arm, arm64, or neutral)',
      exitCode: ExitCode.invalidFile,
    );
  }
  _parseFourPartMsixVersion(
    config.minOsVersion.trim(),
    'MsixConfig.minOsVersion',
  );
  _parseFourPartMsixVersion(
    config.maxOsVersionTested.trim(),
    'MsixConfig.maxOsVersionTested',
  );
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
  final executable = _validateAndNormalizeMsixRelativePath(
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
    final logo = _validateAndNormalizeMsixRelativePath(
      raw,
      fieldName: 'MsixConfig.logoPath',
    );
    _validateOptionValue(logo, label: 'MsixConfig.logoPath');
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

String _validateAndNormalizeMsixRelativePath(
  String rawPath, {
  required String fieldName,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) {
    throw ShipException(
      '$fieldName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw ShipException(
      '$fieldName must not contain control characters',
      exitCode: ExitCode.invalidFile,
    );
  }
  final posix = trimmed.replaceAll(r'\', '/');
  if (posix.startsWith('/') ||
      _windowsDrivePrefix.hasMatch(posix) ||
      posix.endsWith('/')) {
    throw ShipException(
      '$fieldName must be a safe relative file path, got `$rawPath`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final segments = posix.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ShipException(
        '$fieldName must not contain empty, `.`, or `..` segments: `$rawPath`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  return segments.join(r'\');
}

({int tier, String element, String? namespace}) _resolveCapabilityXml(
  String raw,
) {
  if (raw.startsWith('rescap:')) {
    final name = raw.substring('rescap:'.length).trim();
    if (name.isEmpty) {
      throw ShipException(
        'invalid MSIX capability `$raw`: name after `rescap:` must not be '
        'empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final escaped = escapeXmlStrict(name, fieldName: 'MsixConfig.capabilities');
    return (
      tier: 2,
      element: '<rescap:Capability Name="$escaped" />',
      namespace: null,
    );
  }
  if (raw.startsWith('uap:')) {
    final name = raw.substring('uap:'.length).trim();
    if (name.isEmpty) {
      throw ShipException(
        'invalid MSIX capability `$raw`: name after `uap:` must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final escaped = escapeXmlStrict(name, fieldName: 'MsixConfig.capabilities');
    return (
      tier: 1,
      element: '<uap:Capability Name="$escaped" />',
      namespace: null,
    );
  }
  if (raw.startsWith('device:')) {
    final name = raw.substring('device:'.length).trim();
    if (name.isEmpty) {
      throw ShipException(
        'invalid MSIX capability `$raw`: name after `device:` must not be '
        'empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final escaped = escapeXmlStrict(name, fieldName: 'MsixConfig.capabilities');
    return (
      tier: 3,
      element: '<DeviceCapability Name="$escaped" />',
      namespace: null,
    );
  }
  final escaped = escapeXmlStrict(raw, fieldName: 'MsixConfig.capabilities');
  if (_restrictedCapabilities.contains(raw)) {
    return (
      tier: 2,
      element: '<rescap:Capability Name="$escaped" />',
      namespace: null,
    );
  }
  if (_versionedUapCapabilities[raw] case final prefix?) {
    return (
      tier: 1,
      element: '<$prefix:Capability Name="$escaped" />',
      namespace: prefix,
    );
  }
  if (_uapCapabilities.contains(raw)) {
    return (
      tier: 1,
      element: '<uap:Capability Name="$escaped" />',
      namespace: null,
    );
  }
  if (_deviceCapabilities.contains(raw)) {
    return (
      tier: 3,
      element: '<DeviceCapability Name="$escaped" />',
      namespace: null,
    );
  }
  return (tier: 0, element: '<Capability Name="$escaped" />', namespace: null);
}

Map<String, String> _parseIdentityAttributes(
  String xml, {
  required String artifactPath,
}) {
  final withoutComments = xml.replaceAll(_xmlCommentPattern, '');
  final match = _identityTagPattern.firstMatch(withoutComments);
  if (match == null) {
    throw ShipException(
      'MSIX manifest in `$artifactPath` contains no `<Identity>` element',
      exitCode: ExitCode.invalidFile,
    );
  }
  final attrSource = match.group(1) ?? '';
  final attrs = <String, String>{};
  for (final m in _xmlAttributePattern.allMatches(attrSource)) {
    final key = m.group(1)!;
    final rawVal = m.group(2) ?? m.group(3) ?? '';
    attrs[key] = _unescapeXml(rawVal);
  }
  return attrs;
}

(int, int, int, int) _parseFourPartMsixVersion(String version, String source) {
  final match = _fourPartVersionPattern.firstMatch(version);
  if (match == null) {
    throw ShipException(
      'invalid 4-part MSIX version `$version` in `$source` '
      '(expected Major.Minor.Patch.Revision)',
      exitCode: ExitCode.invalidFile,
    );
  }
  final parts = <int>[];
  for (var i = 1; i <= 4; i++) {
    final value = int.tryParse(match.group(i)!, radix: 10);
    if (value == null || value < 0 || value > msixMaxComponent) {
      throw ShipException(
        'MSIX version component out of 0..$msixMaxComponent range in '
        '`$version` ($source)',
        exitCode: ExitCode.invalidFile,
      );
    }
    parts.add(value);
  }
  return (parts[0], parts[1], parts[2], parts[3]);
}

String _unescapeXml(String input) => input.replaceAllMapped(_xmlEntityPattern, (
  match,
) {
  if (match.group(1) case final hex?) {
    final code = int.tryParse(hex, radix: 16);
    if (code != null && code >= 0 && code <= 0x10FFFF) {
      return String.fromCharCode(code);
    }
  } else if (match.group(2) case final dec?) {
    final code = int.tryParse(dec, radix: 10);
    if (code != null && code >= 0 && code <= 0x10FFFF) {
      return String.fromCharCode(code);
    }
  } else if (match.group(3) case final name?) {
    return switch (name) {
      'amp' => '&',
      'lt' => '<',
      'gt' => '>',
      'quot' => '"',
      'apos' => "'",
      _ => match.group(0)!,
    };
  }
  return match.group(0)!;
});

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
  final normalizedLogo = _validateAndNormalizeMsixRelativePath(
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
    final normalized = _validateAndNormalizeMsixRelativePath(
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

String _resolveExplicitOrPathTool(
  VerbContext context, {
  required String? explicit,
  required List<String> candidates,
  required String missingMessage,
}) {
  if (explicit != null && explicit.trim().isNotEmpty) {
    final trimmed = explicit.trim();
    if (File(trimmed).existsSync()) {
      return trimmed;
    }
    final found = context.which(trimmed);
    if (found != null && found.isNotEmpty) {
      return found;
    }
    throw ShipException(
      'configured tool `$trimmed` not found',
      exitCode: ExitCode.missingTool,
    );
  }
  for (final name in candidates) {
    final found = context.which(name);
    if (found != null && found.isNotEmpty) {
      return found;
    }
  }
  throw ShipException(missingMessage, exitCode: ExitCode.missingTool);
}

String _validateDefineKey(String key) {
  final trimmed = key.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('=') ||
      trimmed.contains('\n') ||
      trimmed.contains('\r') ||
      trimmed.contains('\x00') ||
      trimmed.startsWith('-')) {
    throw ShipException(
      'invalid installer define key `$key`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed;
}

String _validateDefineValue(String key, String value) {
  if (value.contains('\n') || value.contains('\r') || value.contains('\x00')) {
    throw ShipException(
      'invalid installer define value for key `$key`: must not contain line '
      'breaks or NUL bytes',
      exitCode: ExitCode.invalidFile,
    );
  }
  return value;
}

String _validateOptionValue(String raw, {required String label}) {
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
