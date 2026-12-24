/// Application version parsing, build-number resolution, and store-specific
/// version formatting for iOS, macOS, Android, and Windows (MSIX).
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart' show manifestField;

import 'common/errors.dart';
import 'platform.dart';

/// Maximum `versionCode` accepted by Google Play.
const androidMaxVersionCode = 2100000000;

/// Maximum numeric component accepted in a 4-part Windows MSIX version.
const msixMaxComponent = 65535;

final _decimalDigits = RegExp(r'^[0-9]+$');

/// A resolved application version consisting of a semantic [versionName] and a
/// numeric [buildNumber].
final class AppVersion {
  /// Creates an [AppVersion].
  const AppVersion({required this.versionName, required this.buildNumber})
    : assert(buildNumber >= 0, 'buildNumber must be non-negative');

  /// Parses a pubspec version string such as `1.2.3+45`, `1.2.3-rc.1+45`, or
  /// `1.2.3` (defaulting to [defaultBuildNumber] when no `+build` suffix is
  /// present).
  ///
  /// Throws a [FormatException] when [pubspecVersion] is not valid semantic
  /// versioning or when its build metadata is not a non-negative integer.
  factory AppVersion.parse(
    String pubspecVersion, {
    int defaultBuildNumber = 1,
  }) {
    if (defaultBuildNumber < 0) {
      throw ArgumentError.value(
        defaultBuildNumber,
        'defaultBuildNumber',
        'must be non-negative',
      );
    }
    final trimmed = pubspecVersion.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('pubspec version must not be empty');
    }
    Version.parse(trimmed);
    final plusIndex = trimmed.indexOf('+');
    if (plusIndex < 0) {
      return AppVersion(versionName: trimmed, buildNumber: defaultBuildNumber);
    }
    final name = trimmed.substring(0, plusIndex);
    final rawBuild = trimmed.substring(plusIndex + 1);
    final parsedBuild = _decimalDigits.hasMatch(rawBuild)
        ? int.tryParse(rawBuild, radix: 10)
        : null;
    if (parsedBuild == null || parsedBuild < 0) {
      throw FormatException(
        'pubspec version `$pubspecVersion` has non-integer build number '
        '`$rawBuild`',
      );
    }
    return AppVersion(versionName: name, buildNumber: parsedBuild);
  }

  /// Reads the `version:` field from `pubspec.yaml` under [directory] (relative
  /// to [VerbContext.root]).
  ///
  /// Throws a [ShipException] with [ExitCode.invalidFile] if the manifest is
  /// missing, invalid, or lacks a parseable `version:`.
  factory AppVersion.fromPubspec(
    VerbContext context, {
    String directory = '.',
    int defaultBuildNumber = 1,
  }) {
    final rawVersion = _readRawPubspecVersion(context, directory: directory);
    try {
      return AppVersion.parse(
        rawVersion,
        defaultBuildNumber: defaultBuildNumber,
      );
    } on FormatException catch (error) {
      throw ShipException(
        'invalid `version:` `$rawVersion` in `$directory/pubspec.yaml`: '
        '${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  /// Semantic version without build metadata (for example `1.2.3` or
  /// `1.2.3-beta.1`).
  final String versionName;

  /// Monotonic integer build number (for example `45`).
  final int buildNumber;

  /// Returns a copy with overridden [versionName] or [buildNumber].
  AppVersion copyWith({String? versionName, int? buildNumber}) => AppVersion(
    versionName: versionName ?? this.versionName,
    buildNumber: buildNumber ?? this.buildNumber,
  );

  /// `CFBundleShortVersionString` for iOS and macOS (`Major.Minor.Patch`).
  ///
  /// Any pre-release suffix in [versionName] is stripped because Apple rejects
  /// non-numeric segments in `CFBundleShortVersionString`.
  String get iosShortVersion {
    final parsed = _parseVersionName();
    return '${parsed.major}.${parsed.minor}.${parsed.patch}';
  }

  /// `CFBundleVersion` for iOS and macOS (`buildNumber` as a positive integer
  /// string).
  String get iosBundleVersion {
    if (buildNumber < 1) {
      throw FormatException(
        'iOS/macOS bundle version must be >= 1, got $buildNumber',
      );
    }
    return '$buildNumber';
  }

  /// This version, once both of its Apple forms are known to exist.
  ///
  /// Throws a [ShipException] with [ExitCode.invalidFile] otherwise.
  AppVersion requireApple() {
    try {
      return this
        ..iosShortVersion
        ..iosBundleVersion;
    } on FormatException catch (error) {
      throw ShipException(
        'invalid Apple version `$this`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  /// Android `versionName`.
  String get androidVersionName => versionName;

  /// Android `versionCode`, validated to `1..2100000000`.
  int get androidVersionCode {
    if (buildNumber < 1 || buildNumber > androidMaxVersionCode) {
      throw FormatException(
        'Android versionCode must be between 1 and $androidMaxVersionCode, '
        'got $buildNumber',
      );
    }
    return buildNumber;
  }

  /// Windows MSIX version for Microsoft Store (`Major.Minor.Patch.0`).
  ///
  /// Validates each component is in `0..65535` and enforces a `0` fourth
  /// component, which Partner Center reserves for Store-managed packages.
  String get msixStoreVersion {
    final parsed = _parseMsixComponents();
    return '${parsed.major}.${parsed.minor}.${parsed.patch}.0';
  }

  /// Windows MSIX version for sideloaded distribution
  /// (`Major.Minor.Patch.Build`), validating every component including
  /// [buildNumber] is in `0..65535`.
  String get msixSideloadVersion {
    final parsed = _parseMsixComponents();
    if (buildNumber < 0 || buildNumber > msixMaxComponent) {
      throw FormatException(
        'MSIX sideload build component must be between 0 and '
        '$msixMaxComponent, got $buildNumber',
      );
    }
    return '${parsed.major}.${parsed.minor}.${parsed.patch}.$buildNumber';
  }

  Version _parseVersionName() {
    final parsed = Version.parse(versionName.trim());
    if (parsed.build.isNotEmpty) {
      throw FormatException(
        'versionName `$versionName` must not include `+build` metadata',
      );
    }
    return parsed;
  }

  Version _parseMsixComponents() {
    final parsed = _parseVersionName();
    for (final (label, value) in [
      ('major', parsed.major),
      ('minor', parsed.minor),
      ('patch', parsed.patch),
    ]) {
      if (value < 0 || value > msixMaxComponent) {
        throw FormatException(
          'MSIX $label version component must be between 0 and '
          '$msixMaxComponent, got $value',
        );
      }
    }
    return parsed;
  }

  @override
  bool operator ==(Object other) =>
      other is AppVersion &&
      other.versionName == versionName &&
      other.buildNumber == buildNumber;

  @override
  int get hashCode => Object.hash(versionName, buildNumber);

  @override
  String toString() => '$versionName+$buildNumber';
}

/// Strategy for resolving an application's numeric build number.
sealed class BuildNumberSource {
  const BuildNumberSource();
}

/// Uses the `+build` suffix from `pubspec.yaml` (or [defaultValue] if none).
final class PubspecBuildNumber extends BuildNumberSource {
  /// Creates a [PubspecBuildNumber] source.
  const PubspecBuildNumber({this.defaultValue = 1});

  /// Build number used when `pubspec.yaml` has no `+build` suffix.
  final int defaultValue;
}

/// Reads an integer build number from an environment variable (such as
/// `GITHUB_RUN_NUMBER` or `CI_PIPELINE_IID`) and adds [offset].
final class EnvBuildNumber extends BuildNumberSource {
  /// Creates an [EnvBuildNumber] reading [envVar] plus [offset].
  const EnvBuildNumber(this.envVar, {this.offset = 0});

  /// Name of the environment variable.
  final String envVar;

  /// Optional integer offset added to the parsed environment value.
  final int offset;
}

/// Computes the build number from `git rev-list --count <ref>` plus [offset].
final class GitCommitCountBuildNumber extends BuildNumberSource {
  /// Creates a [GitCommitCountBuildNumber] counting commits reachable from
  /// [ref] plus [offset].
  const GitCommitCountBuildNumber({this.offset = 0, this.ref = 'HEAD'});

  /// Optional integer offset added to the commit count.
  final int offset;

  /// Git revision passed to `git rev-list --count` (defaults to `HEAD`).
  final String ref;
}

/// Uses an explicit fixed integer build number.
final class FixedBuildNumber extends BuildNumberSource {
  /// Creates a [FixedBuildNumber] with [value].
  const FixedBuildNumber(this.value);

  /// Explicit build number.
  final int value;
}

/// Resolves the application's version from `pubspec.yaml` in [directory] and
/// optional [buildNumber] strategy.
///
/// When [buildNumber] is omitted, defaults to [PubspecBuildNumber].
Future<AppVersion> resolveAppVersion(
  VerbContext context, {
  String directory = '.',
  BuildNumberSource? buildNumber,
  ShipHost? host,
}) async {
  final source = buildNumber ?? const PubspecBuildNumber();
  final rawVersion = _readRawPubspecVersion(context, directory: directory);

  if (source case PubspecBuildNumber(:final defaultValue)) {
    if (defaultValue < 0) {
      throw ShipException(
        'default build number must be non-negative, got $defaultValue',
        exitCode: ExitCode.invalidFile,
      );
    }
    try {
      return AppVersion.parse(rawVersion, defaultBuildNumber: defaultValue);
    } on FormatException catch (error) {
      throw ShipException(
        'invalid `version:` `$rawVersion` in `$directory/pubspec.yaml`: '
        '${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  final String versionName;
  try {
    final trimmed = rawVersion.trim();
    Version.parse(trimmed);
    final plusIndex = trimmed.indexOf('+');
    versionName = plusIndex < 0 ? trimmed : trimmed.substring(0, plusIndex);
  } on FormatException catch (error) {
    throw ShipException(
      'invalid `version:` `$rawVersion` in `$directory/pubspec.yaml`: '
      '${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }

  final resolvedBuild = await _resolveBuildNumber(
    context,
    source,
    host ?? ShipHost.current(),
  );
  return AppVersion(versionName: versionName, buildNumber: resolvedBuild);
}

/// The version a run asks for: [version] as given, else `pubspec.yaml` of
/// [directory] with [buildNumber], else `null` unless [required] asks for the
/// pubspec one.
Future<AppVersion?> resolveRequestedVersion(
  VerbContext context, {
  required String directory,
  required AppVersion? version,
  required BuildNumberSource? buildNumber,
  required ShipHost host,
  bool required = false,
}) async {
  if (version != null || (buildNumber == null && !required)) {
    return version;
  }
  return resolveAppVersion(
    context,
    directory: directory,
    buildNumber: buildNumber,
    host: host,
  );
}

Future<int> _resolveBuildNumber(
  VerbContext context,
  BuildNumberSource source,
  ShipHost host,
) async => switch (source) {
  PubspecBuildNumber() => throw StateError(
    'handled before _resolveBuildNumber',
  ),
  FixedBuildNumber(:final value) =>
    value >= 0
        ? value
        : throw ShipException(
            'fixed build number must be non-negative, got $value',
            exitCode: ExitCode.invalidFile,
          ),
  EnvBuildNumber(:final envVar, :final offset) => _resolveEnvBuildNumber(
    context,
    host,
    envVar,
    offset,
  ),
  GitCommitCountBuildNumber(:final offset, :final ref) =>
    await _resolveGitCommitCountBuildNumber(context, offset: offset, ref: ref),
};

int _resolveEnvBuildNumber(
  VerbContext context,
  ShipHost host,
  String envVar,
  int offset,
) {
  if (envVar.trim().isEmpty) {
    throw const ShipException(
      'build number environment variable name must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  final raw = host.envValue(envVar, env: context.env)?.trim();
  if (raw == null || raw.isEmpty) {
    throw ShipException(
      'missing required build number environment variable `$envVar`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final parsed = int.tryParse(raw, radix: 10);
  if (parsed == null) {
    throw ShipException(
      'environment variable `$envVar` has non-integer build number `$raw`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final combined = parsed + offset;
  if (combined < 0) {
    throw ShipException(
      'resolved build number from `$envVar` ($parsed + $offset = $combined) '
      'must be non-negative',
      exitCode: ExitCode.invalidFile,
    );
  }
  return combined;
}

Future<int> _resolveGitCommitCountBuildNumber(
  VerbContext context, {
  required int offset,
  required String ref,
}) async {
  final trimmedRef = ref.trim();
  if (trimmedRef.isEmpty || trimmedRef.startsWith('-')) {
    throw ShipException(
      'invalid git revision `$ref` for build number lookup',
      exitCode: ExitCode.invalidFile,
    );
  }
  final result = await context.capture([
    'git',
    'rev-list',
    '--count',
    trimmedRef,
  ], workingDirectory: context.root);
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted while computing git commit count build number',
    );
  }
  if (result.exitCode != ExitCode.success) {
    throw ShipException(
      '`git rev-list --count $trimmedRef` failed (exit ${result.exitCode}): '
      '${result.stderr.trim()}',
      exitCode: result.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
    );
  }
  final rawCount = result.stdout.trim();
  final count = _decimalDigits.hasMatch(rawCount)
      ? int.tryParse(rawCount, radix: 10)
      : null;
  if (count == null || count < 0) {
    throw ShipException(
      'unexpected output from `git rev-list --count $trimmedRef`: '
      '`${result.stdout.trim()}`',
    );
  }
  final combined = count + offset;
  if (combined < 0) {
    throw ShipException(
      'resolved git commit count build number ($count + $offset = $combined) '
      'must be non-negative',
      exitCode: ExitCode.invalidFile,
    );
  }
  return combined;
}

String _readRawPubspecVersion(
  VerbContext context, {
  required String directory,
}) {
  final trimmedDir = directory.trim();
  if (trimmedDir.isEmpty) {
    throw const ShipException(
      'package directory must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  final Directory resolvedDir;
  final File pubspecFile;
  try {
    resolvedDir = context.directory(trimmedDir);
    if (p.isAbsolute(trimmedDir)) {
      pubspecFile = context.file(p.join(resolvedDir.path, 'pubspec.yaml'));
    } else {
      final normalizedDir = p.posix.normalize(trimmedDir);
      final pubspecRel = normalizedDir == '.' || normalizedDir.isEmpty
          ? 'pubspec.yaml'
          : p.posix.join(normalizedDir, 'pubspec.yaml');
      pubspecFile = context.file(pubspecRel);
    }
  } on Object catch (error) {
    throw ShipException(
      'invalid package directory `$directory`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (!pubspecFile.existsSync()) {
    throw ShipException(
      'no pubspec.yaml found in `$directory`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final String text;
  try {
    text = pubspecFile.readAsStringSync();
  } on FileSystemException catch (error) {
    throw ShipException(
      'cannot read `${pubspecFile.path}`: '
      '${error.osError?.message ?? error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  final String? version;
  try {
    version = manifestField(text, 'version');
  } on FormatException catch (error) {
    throw ShipException(
      '`$directory/pubspec.yaml`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (version == null || version.trim().isEmpty) {
    throw ShipException(
      '`$directory/pubspec.yaml` declares no `version:`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return version;
}
