/// Offline verification of an Apple distribution artifact.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/platform.dart';
import '../common/process.dart';
import '../common/version.dart';
import '../zip/model.dart';
import '../zip/reader.dart';
import 'common.dart';
import 'plist.dart';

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

  final found = switch (p.extension(lower)) {
    '.ipa' => _findInIpa(resolvedPath, artifactPath),
    '.app' => _findInApp(resolvedPath, artifactPath),
    '.zip' => _findInZip(
      resolvedPath,
      artifactPath,
      wanted: expectedBundleId != null || expectedVersion != null,
    ),
    _ => _findNothing(resolvedPath, artifactPath),
  };
  var appBundleName = found.appBundleName;
  final info = switch (found.infoPlist) {
    null => null,
    final bytes => _readInfoPlist(
      bytes,
      artifactPath: artifactPath,
      expectedBundleId: expectedBundleId,
      expectedVersion: expectedVersion,
    ),
  };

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
    bundleId: info?.bundleId,
    shortVersion: info?.shortVersion,
    bundleVersion: info?.bundleVersion,
    // The upload asks for this, and only an `.ipa` is uploaded as it is.
    usesNonExemptEncryption: lower.endsWith('.ipa')
        ? info?.usesNonExemptEncryption
        : null,
    hasEmbeddedProvisioningProfile: found.hasEmbeddedProfile,
    codesignVerified: codesignVerified,
  );
}

/// What the format of an artifact makes of it before the `Info.plist` is read:
/// a `.pkg` or `.dmg` has none to read.
typedef _Found = ({
  String? appBundleName,
  Uint8List? infoPlist,
  bool hasEmbeddedProfile,
});

_Found _findNothing(String path, String artifactPath) {
  _requireContent(path, artifactPath, kind: 'Apple');
  return (appBundleName: null, infoPlist: null, hasEmbeddedProfile: false);
}

_Found _findInApp(String path, String artifactPath) {
  if (!Directory(path).existsSync()) {
    throw ShipException(
      'app bundle `$artifactPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  // macOS keeps it under `Contents/`, iOS at the top of the bundle.
  final macPlist = File(p.join(path, 'Contents', 'Info.plist'));
  final iosPlist = File(p.join(path, 'Info.plist'));
  final infoPlist = macPlist.existsSync() ? macPlist : iosPlist;
  if (!infoPlist.existsSync()) {
    throw ShipException(
      'app bundle `$artifactPath` is missing Info.plist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return (
    appBundleName: p.basename(path),
    infoPlist: infoPlist.readAsBytesSync(),
    hasEmbeddedProfile: false,
  );
}

_Found _findInIpa(String path, String artifactPath) {
  final reader = _openArchive(path, artifactPath, kind: 'IPA');
  final (appBundleName, infoPlistName) = _findInfoPlist(
    reader,
    _ipaInfoPlistPattern,
    kind: 'IPA',
    expected: 'Payload/*.app/Info.plist',
    artifactPath: artifactPath,
  );
  final profileName = 'Payload/$appBundleName/embedded.mobileprovision';
  if (!reader.containsEntry(profileName)) {
    throw ShipException(
      'IPA archive `$artifactPath` is missing $profileName',
      exitCode: ExitCode.invalidFile,
    );
  }
  // Read only for its CRC: a damaged profile is refused here, not by Apple.
  _readArchiveEntry(reader, profileName, artifactPath, kind: 'IPA');
  return (
    appBundleName: appBundleName,
    infoPlist: _readArchiveEntry(
      reader,
      infoPlistName,
      artifactPath,
      kind: 'IPA',
    ),
    hasEmbeddedProfile: true,
  );
}

/// A `.zip` is always opened, so a damaged one is refused, and looked into only
/// when something of its `Info.plist` is [wanted].
_Found _findInZip(String path, String artifactPath, {required bool wanted}) {
  final reader = _openArchive(path, artifactPath, kind: 'ZIP');
  if (!wanted) {
    return (appBundleName: null, infoPlist: null, hasEmbeddedProfile: false);
  }
  final (appBundleName, infoPlistName) = _findInfoPlist(
    reader,
    _zipInfoPlistPattern,
    kind: 'ZIP',
    expected: '*.app/Info.plist',
    artifactPath: artifactPath,
  );
  return (
    appBundleName: appBundleName,
    infoPlist: _readArchiveEntry(
      reader,
      infoPlistName,
      artifactPath,
      kind: 'ZIP',
    ),
    hasEmbeddedProfile: false,
  );
}

void _requireContent(
  String path,
  String artifactPath, {
  required String kind,
}) {
  final file = File(path);
  if (!file.existsSync() || file.lengthSync() == 0) {
    throw ShipException(
      '$kind artifact `$artifactPath` is missing or empty',
      exitCode: ExitCode.invalidFile,
    );
  }
}

ZipReader _openArchive(
  String path,
  String artifactPath, {
  required String kind,
}) {
  _requireContent(path, artifactPath, kind: kind);
  try {
    return ZipReader.fromFile(File(path), refuseCaseCollisions: true);
  } on ZipException catch (error) {
    throw ShipException(
      'invalid $kind archive `$artifactPath`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  } on FileSystemException catch (error) {
    throw ShipException(
      'cannot read $kind archive `$artifactPath`: '
      '${error.osError?.message ?? error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
}

/// The bundle name and entry name of the one app whose `Info.plist` [pattern]
/// matches; [expected] is that entry as the refusal of its absence names it.
(String, String) _findInfoPlist(
  ZipReader reader,
  RegExp pattern, {
  required String kind,
  required String expected,
  required String artifactPath,
}) {
  final apps = <String, String>{};
  for (final header in reader.listEntries()) {
    if (header.name.startsWith('__MACOSX/')) {
      continue;
    }
    final appPath = pattern.firstMatch(header.name)?.group(1);
    if (appPath == null) {
      continue;
    }
    // Skip nested helper bundles inside an outer `.app/`.
    final parentDir = p.posix.dirname(appPath).toLowerCase();
    if (parentDir.contains('.app/') || parentDir.endsWith('.app')) {
      continue;
    }
    apps.putIfAbsent(appPath, () => header.name);
  }
  if (apps.length > 1) {
    throw ShipException(
      '$kind archive `$artifactPath` contains multiple `.app` bundles '
      '(${apps.keys.map(p.posix.basename).join(', ')})',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (apps.isEmpty) {
    throw ShipException(
      '$kind archive `$artifactPath` is missing $expected',
      exitCode: ExitCode.invalidFile,
    );
  }
  final MapEntry(:key, :value) = apps.entries.single;
  return (p.posix.basename(key), value);
}

Uint8List _readArchiveEntry(
  ZipReader reader,
  String name,
  String artifactPath, {
  required String kind,
}) {
  final ZipEntry? entry;
  try {
    entry = reader.readEntry(name);
  } on ZipException catch (error) {
    throw ShipException(
      'invalid $kind archive `$artifactPath`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (entry == null) {
    throw ShipException(
      '$kind archive `$artifactPath` is missing $name',
      exitCode: ExitCode.invalidFile,
    );
  }
  return entry.bytes;
}

/// Reads an `Info.plist` and holds it to what the caller expects.
({
  String? bundleId,
  String? shortVersion,
  String? bundleVersion,
  bool? usesNonExemptEncryption,
})
_readInfoPlist(
  Uint8List bytes, {
  required String artifactPath,
  required String? expectedBundleId,
  required AppVersion? expectedVersion,
}) {
  final plist = _parseInfoPlist(bytes, artifactPath: artifactPath);
  final bundleId = plistStringValue(plist, 'CFBundleIdentifier');
  final shortVersion = plistStringValue(plist, 'CFBundleShortVersionString');
  final bundleVersion = plistStringValue(plist, 'CFBundleVersion');
  final encryption = plist['ITSAppUsesNonExemptEncryption'];
  _assertExpectedPlistValues(
    artifactPath: artifactPath,
    bundleId: bundleId,
    shortVersion: shortVersion,
    bundleVersion: bundleVersion,
    expectedBundleId: expectedBundleId,
    expectedVersion: expectedVersion,
  );
  return (
    bundleId: bundleId,
    shortVersion: shortVersion,
    bundleVersion: bundleVersion,
    usesNonExemptEncryption: encryption is bool ? encryption : null,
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
