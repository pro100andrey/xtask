/// Verification of a built `.msix`, `.msixbundle`, `.exe` or `.msi`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/paths.dart';
import '../common/platform.dart';
import '../common/version.dart';
import '../zip/model.dart';
import '../zip/reader.dart';
import 'config.dart';
import 'msix_manifest.dart';
import 'signing.dart';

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
  final ZipEntry? entry;
  try {
    entry =
        reader.readEntry(targetName) ??
        reader
            .findEntries(
              (name) => name.toLowerCase() == targetName.toLowerCase(),
            )
            .firstOrNull;
  } on ZipException catch (error) {
    throw ShipException(
      'invalid MSIX ZIP archive `$artifactPath`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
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

  final attrs = readMsixIdentity(xml);
  if (attrs == null) {
    throw ShipException(
      'MSIX manifest in `$artifactPath` contains no `<Identity>` element',
      exitCode: ExitCode.invalidFile,
    );
  }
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

  final parts = parseFourPartMsixVersion(versionStr, artifactPath);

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
