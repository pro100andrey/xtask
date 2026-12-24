/// The Inno Setup and WiX installer builds.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/paths.dart';
import '../common/process.dart';
import '../platform.dart';
import '../ship_verb.dart';
import '../windows_config.dart';
import '../windows_signing.dart';
import 'windows_msix.dart';

final _wixArchitecturePattern = RegExp(
  r'^(x86|x64|arm64)$',
  caseSensitive: false,
);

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
            validateOptionValue(ext, label: 'WiX extension'),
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
}) => shipVerb('windowsBuildInstaller', (context) async {
  await buildWindowsInstaller(
    context,
    installer: installer,
    signer: signer,
    binariesToSign: binariesToSign,
    verifySignature: verifySignature,
    host: host,
    kitsRoot: kitsRoot,
  );
});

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
