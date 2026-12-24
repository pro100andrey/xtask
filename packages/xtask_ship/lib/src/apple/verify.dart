/// Offline verification of an Apple distribution artifact.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../platform.dart';
import '../plist.dart';
import '../secret.dart';
import '../version.dart';
import '../zip.dart';
import 'common.dart';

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

final _ipaInfoPlistPattern = RegExp(r'^Payload/([^/]+\.app)/Info\.plist$');

final _zipInfoPlistPattern = RegExp(
  r'^((?:[^/]+/)*[^/]+\.app)/(?:Contents/)?Info\.plist$',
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
  expectedVersion?.requireApple();
  final resolvedPath = resolveExistingArtifactPath(context, artifactPath);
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
    bundleId = plistStringValue(parsedPlist, 'CFBundleIdentifier');
    shortVersion = plistStringValue(parsedPlist, 'CFBundleShortVersionString');
    bundleVersion = plistStringValue(parsedPlist, 'CFBundleVersion');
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
    bundleId = plistStringValue(parsedPlist, 'CFBundleIdentifier');
    shortVersion = plistStringValue(parsedPlist, 'CFBundleShortVersionString');
    bundleVersion = plistStringValue(parsedPlist, 'CFBundleVersion');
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
      bundleId = plistStringValue(parsedPlist, 'CFBundleIdentifier');
      shortVersion = plistStringValue(
        parsedPlist,
        'CFBundleShortVersionString',
      );
      bundleVersion = plistStringValue(parsedPlist, 'CFBundleVersion');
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

String? plistStringValue(Map<String, Object?> dict, String key) {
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
    expectedVersion.requireApple();
    final expectedShort = expectedVersion.iosShortVersion;
    final expectedBuild = expectedVersion.iosBundleVersion;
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
