/// Windows MSIX manifest generation, MSIX packaging (`MakeAppx.exe` /
/// `dart run msix:create`), Inno Setup / WiX installer builds, and `.msix` /
/// `.msixbundle` / `.exe` / `.msi` artifact verification.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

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
final _xmlCommentPattern = RegExp('<!--.*?-->', dotAll: true);
final _identityTagPattern = RegExp(r'<Identity\b([^>]*)/?>', dotAll: true);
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

  final logo = (config.logoPath?.trim().isNotEmpty ?? false)
      ? config.logoPath!.trim()
      : r'Assets\StoreLogo.png';
  final description = (config.description?.trim().isNotEmpty ?? false)
      ? config.description!.trim()
      : config.displayName.trim();

  final buf = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="utf-8"?>')
    ..writeln(
      '<Package'
      ' xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"'
      ' xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"'
      ' xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"'
      ' IgnorableNamespaces="uap rescap">',
    )
    ..writeln(
      '  <Identity'
      ' Name="${_escapeXml(config.identityName.trim())}"'
      ' Publisher="${_escapeXml(config.publisher.trim())}"'
      ' Version="${_escapeXml(msixVersion)}"'
      ' ProcessorArchitecture="${_escapeXml(config.architecture.trim())}" />',
    )
    ..writeln('  <Properties>')
    ..writeln(
      '    <DisplayName>${_escapeXml(config.displayName.trim())}</DisplayName>',
    )
    ..writeln(
      '    <PublisherDisplayName>'
      '${_escapeXml(config.publisherDisplayName.trim())}'
      '</PublisherDisplayName>',
    )
    ..writeln('    <Logo>${_escapeXml(logo)}</Logo>')
    ..writeln('  </Properties>')
    ..writeln('  <Dependencies>')
    ..writeln(
      '    <TargetDeviceFamily'
      ' Name="Windows.Desktop"'
      ' MinVersion="${_escapeXml(config.minOsVersion.trim())}"'
      ' MaxVersionTested="${_escapeXml(config.maxOsVersionTested.trim())}" />',
    )
    ..writeln('  </Dependencies>')
    ..writeln('  <Resources>')
    ..writeln('    <Resource Language="en-us" />')
    ..writeln('  </Resources>')
    ..writeln('  <Applications>')
    ..writeln(
      '    <Application'
      ' Id="App"'
      ' Executable="${_escapeXml(config.executable.trim())}"'
      ' EntryPoint="Windows.FullTrustApplication">',
    )
    ..writeln(
      '      <uap:VisualElements'
      ' DisplayName="${_escapeXml(config.displayName.trim())}"'
      ' Description="${_escapeXml(description)}"'
      ' BackgroundColor="transparent"'
      ' Square150x150Logo="${_escapeXml(logo)}"'
      ' Square44x44Logo="${_escapeXml(logo)}" />',
    )
    ..writeln('    </Application>')
    ..writeln('  </Applications>');

  if (config.capabilities.isNotEmpty) {
    buf.writeln('  <Capabilities>');
    final seen = <String>{};
    for (final rawCap in config.capabilities) {
      final cap = rawCap.trim();
      if (cap.isEmpty) {
        continue;
      }
      final element = _capabilityXmlElement(cap);
      if (seen.add(element)) {
        buf.writeln('    $element');
      }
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
  List<String> dartDefines = const <String>[],
  String? dartDefineFromFile,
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
    );
  }
  if (context.isInterrupted) {
    throw const ShipException('Windows MSIX build cancelled (interrupted)');
  }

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

  final resolvedProjectDir = _resolveDirPath(context, projectDir);
  final resolvedOutputPath = _resolveFilePath(context.root, outputPath);
  if (!resolvedOutputPath.toLowerCase().endsWith('.msix')) {
    throw ShipException(
      'MSIX outputPath `$outputPath` must end with `.msix`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final shouldRunFlutter = runFlutterBuild ?? (bundleDir == null);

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
        ? _resolveFilePath(context.root, bundleDir)
        : p.join(
            resolvedProjectDir,
            'build',
            'windows',
            config.architecture.trim(),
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
        final detail = _firstNonEmpty(result.stderr, result.stdout);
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
    final dartPath = context.which('dart');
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
    Directory(outDir).createSync(recursive: true);

    final argv = <String>[
      dartPath,
      'run',
      'msix:create',
      '--output-path',
      outDir,
      '--output-name',
      outName,
      '--msix-version',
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
      config.architecture.trim(),
      if (config.forMicrosoftStore) '--store',
      if (!config.forMicrosoftStore && signer != null) '--sign-msix=false',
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
      host: effectiveHost,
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
      host: effectiveHost,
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
  List<String> dartDefines = const <String>[],
  String? dartDefineFromFile,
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
    );
  }
  if (context.isInterrupted) {
    throw const ShipException(
      'Windows installer build cancelled (interrupted)',
    );
  }

  final resolvedOutputPath = _resolveFilePath(
    context.root,
    installer.outputPath,
  );
  final resolvedBinaries = <String>[
    for (final bin in binariesToSign) _resolveFilePath(context.root, bin),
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
      final resolvedScript = _resolveFilePath(context.root, scriptPath);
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
      final resolvedOutDir = outputDir == null
          ? null
          : _resolveFilePath(context.root, outputDir);
      toolLabel = 'ISCC.exe';
      buildArgv = <String>[
        executable,
        for (final MapEntry(:key, :value) in defines.entries)
          '/D${_validateDefineKey(key)}=$value',
        if (resolvedOutDir != null) '/O$resolvedOutDir',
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
      if (!_architecturePattern.hasMatch(architecture.trim())) {
        throw ShipException(
          'invalid WiX architecture `$architecture`',
          exitCode: ExitCode.invalidFile,
        );
      }
      final resolvedSources = <String>[];
      for (final src in sourcePaths) {
        final resolved = _resolveFilePath(context.root, src);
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
        architecture.trim(),
        for (final MapEntry(:key, :value) in defines.entries) ...[
          '-d',
          '${_validateDefineKey(key)}=$value',
        ],
        for (final ext in extensions)
          if (ext.trim().isNotEmpty) ...['-ext', ext.trim()],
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
          host: effectiveHost,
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
      final detail = _firstNonEmpty(result.stderr, result.stdout);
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
        host: effectiveHost,
        kitsRoot: kitsRoot,
      );
    }
  }

  if (signer != null) {
    await withWindowsSigning(
      context,
      signer,
      runBuildStep,
      host: effectiveHost,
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
      host: effectiveHost,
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
  final resolvedPath = _resolveFilePath(context.root, artifactPath);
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
  final architecture = attrs['ProcessorArchitecture'];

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
        'expected `${expectedMsix.architecture.trim()}`, got `$architecture`',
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

Future<void> _runFlutterBuildWindows(
  VerbContext context, {
  required String projectDir,
  required AppVersion version,
  required List<String> dartDefines,
  required String? dartDefineFromFile,
  required bool obfuscate,
  required String? splitDebugInfo,
}) async {
  final flutterPath = context.which('flutter');
  if (flutterPath == null || flutterPath.isEmpty) {
    throw const ShipException(
      '`flutter` not found on PATH',
      exitCode: ExitCode.missingTool,
    );
  }
  if (obfuscate && (splitDebugInfo == null || splitDebugInfo.trim().isEmpty)) {
    throw const ShipException(
      '`obfuscate: true` requires `splitDebugInfo` directory',
      exitCode: ExitCode.invalidFile,
    );
  }

  final argv = <String>[
    flutterPath,
    'build',
    'windows',
    '--release',
    '--build-name=${version.versionName}',
    '--build-number=${version.buildNumber}',
    for (final define in dartDefines) '--dart-define=$define',
    if (dartDefineFromFile case final file? when file.trim().isNotEmpty)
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
  if (config.executable.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.executable must not be empty',
      exitCode: ExitCode.invalidFile,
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

String _capabilityXmlElement(String raw) {
  if (raw.startsWith('rescap:')) {
    final name = raw.substring('rescap:'.length).trim();
    return '<rescap:Capability Name="${_escapeXml(name)}" />';
  }
  if (raw.startsWith('uap:')) {
    final name = raw.substring('uap:'.length).trim();
    return '<uap:Capability Name="${_escapeXml(name)}" />';
  }
  if (raw.startsWith('device:')) {
    final name = raw.substring('device:'.length).trim();
    return '<DeviceCapability Name="${_escapeXml(name)}" />';
  }
  if (_restrictedCapabilities.contains(raw)) {
    return '<rescap:Capability Name="${_escapeXml(raw)}" />';
  }
  if (_uapCapabilities.contains(raw)) {
    return '<uap:Capability Name="${_escapeXml(raw)}" />';
  }
  return '<Capability Name="${_escapeXml(raw)}" />';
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

String _escapeXml(String input) => input
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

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
  final rawLogo = config.logoPath?.trim();
  if (rawLogo == null || rawLogo.isEmpty) {
    return;
  }
  final posixLogo = rawLogo.replaceAll(r'\', '/');
  if (posixLogo.startsWith('/') ||
      RegExp('^[A-Za-z]:').hasMatch(posixLogo) ||
      posixLogo.split('/').contains('..')) {
    return;
  }
  final segments = posixLogo.split('/').where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) {
    return;
  }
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

String _resolveFilePath(String root, String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) {
    throw const ShipException(
      'file path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  return p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(root, trimmed));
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
      trimmed.startsWith('-')) {
    throw ShipException(
      'invalid installer define key `$key`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed;
}

String _firstNonEmpty(String primary, String secondary) {
  final a = primary.trim();
  if (a.isNotEmpty) {
    return a;
  }
  return secondary.trim();
}
