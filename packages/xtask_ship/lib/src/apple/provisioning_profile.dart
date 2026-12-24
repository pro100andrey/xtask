/// Provisioning profiles: parsing and inspection.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/process.dart';
import '../plist.dart';
import '../secret.dart';

final safeProfileUuid = RegExp(r'^[A-Za-z0-9-]+$');

/// Decoded metadata from an Apple `.mobileprovision` or `.provisionprofile`
/// file.
final class ProvisioningProfileInfo {
  /// Creates a [ProvisioningProfileInfo].
  ProvisioningProfileInfo({
    required this.uuid,
    required this.name,
    required List<String> teamIds,
    required this.expirationDate,
    this.bundleIdPattern,
    Map<String, Object?> entitlements = const {},
    List<String> platforms = const [],
  }) : teamIds = List.unmodifiable(teamIds),
       entitlements = Map.unmodifiable(entitlements),
       platforms = List.unmodifiable(platforms);

  /// Profile UUID used as the installed filename (`<uuid>.<ext>`).
  final String uuid;

  /// Human-readable profile name from the plist `Name` key.
  final String name;

  /// Apple Developer Team IDs listed under `TeamIdentifier`.
  final List<String> teamIds;

  /// Bundle identifier pattern extracted from `Entitlements` (with any
  /// `<TeamID>.` prefix stripped), for example `com.example.app` or
  /// `com.example.*`.
  final String? bundleIdPattern;

  /// Expiration timestamp in UTC.
  final DateTime expirationDate;

  /// Raw `Entitlements` dictionary from the provisioning profile.
  final Map<String, Object?> entitlements;

  /// Target platforms declared in the plist `Platform` array (if any).
  final List<String> platforms;

  /// Whether this profile is expired at [instant] (inclusive of exact expiry).
  bool isExpiredAt(DateTime instant) =>
      !expirationDate.isAfter(instant.toUtc());

  /// Whether [bundleIdPattern] matches [bundleId] (exact or wildcard `*`).
  bool matchesBundleId(String bundleId) {
    final pattern = bundleIdPattern;
    if (pattern == null || pattern.isEmpty || bundleId.isEmpty) {
      return false;
    }
    if (pattern == '*') {
      return true;
    }
    if (pattern.endsWith('*')) {
      final prefix = pattern.substring(0, pattern.length - 1);
      return bundleId.startsWith(prefix);
    }
    return pattern == bundleId;
  }

  /// Default provisioning profile file extension (`provisionprofile` for macOS
  /// profiles, `mobileprovision` for iOS/iPadOS profiles).
  String get fileExtension {
    final isMacPlatform = platforms.any((entry) {
      final lower = entry.toLowerCase();
      return lower == 'osx' || lower == 'macos';
    });
    if (isMacPlatform) {
      return 'provisionprofile';
    }
    if (entitlements.containsKey('com.apple.application-identifier') &&
        !entitlements.containsKey('application-identifier')) {
      return 'provisionprofile';
    }
    return 'mobileprovision';
  }

  @override
  String toString() =>
      'ProvisioningProfileInfo(uuid: $uuid, name: $name, '
      'bundleIdPattern: $bundleIdPattern, '
      'expires: ${expirationDate.toIso8601String()})';
}

/// Parses an XML property list produced by `security cms -D -i <profile>`
/// directly via pure-Dart [parsePlistXml] (supporting `<date>` and `<data>`
/// values that `plutil -convert json` rejects).
///
/// Throws a [FormatException] when [xml] is malformed, does not decode to a
/// dictionary, or is missing required fields (`UUID`, `Name`,
/// `ExpirationDate`).
ProvisioningProfileInfo parseProvisioningProfilePlist(String xml) {
  final Object? decoded;
  try {
    decoded = parsePlistXml(xml);
  } on FormatException catch (error) {
    throw FormatException(
      'provisioning profile plist is malformed: ${error.message}',
    );
  }
  if (decoded is! Map<String, Object?>) {
    throw const FormatException(
      'provisioning profile plist must decode to a dictionary',
    );
  }
  return _parseProvisioningProfileMap(decoded);
}

/// Parses a JSON representation of a decoded Apple provisioning profile plist.
///
/// Throws a [FormatException] when [json] is not a JSON object or is missing
/// required fields (`UUID`, `Name`, `ExpirationDate`).
ProvisioningProfileInfo parseProvisioningProfileJson(String json) {
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException catch (error) {
    throw FormatException(
      'provisioning profile JSON is malformed: ${error.message}',
    );
  }
  if (decoded is! Map<String, Object?>) {
    throw const FormatException(
      'provisioning profile JSON must decode to an object',
    );
  }
  return _parseProvisioningProfileMap(decoded);
}

ProvisioningProfileInfo _parseProvisioningProfileMap(
  Map<String, Object?> decoded,
) {
  final uuid = _requireNonEmptyString(decoded, 'UUID');
  final name = _requireNonEmptyString(decoded, 'Name');

  final rawExpiration = decoded['ExpirationDate'];
  final DateTime expirationDate;
  if (rawExpiration is DateTime) {
    expirationDate = rawExpiration.toUtc();
  } else if (rawExpiration is String && rawExpiration.trim().isNotEmpty) {
    final trimmedExpiration = rawExpiration.trim();
    try {
      expirationDate = DateTime.parse(trimmedExpiration).toUtc();
    } on FormatException {
      throw FormatException(
        'provisioning profile has invalid ExpirationDate `$trimmedExpiration`',
      );
    }
  } else {
    throw const FormatException(
      'provisioning profile missing required `ExpirationDate`',
    );
  }

  final teamIds = _stringList(decoded['TeamIdentifier']);
  final appIdPrefixes = _stringList(decoded['ApplicationIdentifierPrefix']);
  final platforms = _stringList(decoded['Platform']);

  final rawEntitlements = decoded['Entitlements'];
  final entitlements = rawEntitlements is Map<String, Object?>
      ? Map<String, Object?>.unmodifiable(rawEntitlements)
      : const <String, Object?>{};

  final rawAppId =
      entitlements['application-identifier'] ??
      entitlements['com.apple.application-identifier'];
  String? bundleIdPattern;
  if (rawAppId is String && rawAppId.trim().isNotEmpty) {
    bundleIdPattern = _stripApplicationIdentifierPrefix(
      rawAppId.trim(),
      [...appIdPrefixes, ...teamIds],
    );
  }

  return ProvisioningProfileInfo(
    uuid: uuid,
    name: name,
    teamIds: teamIds,
    bundleIdPattern: bundleIdPattern,
    expirationDate: expirationDate,
    entitlements: entitlements,
    platforms: platforms,
  );
}

/// Inspects a signed `.mobileprovision` / `.provisionprofile` [profileFile]
/// using `security cms -D -i <file>` and parses the resulting XML plist
/// directly with [parseProvisioningProfilePlist] (no `plutil` conversion or
/// shell invocation).
///
/// Preserves [ExitCode.missingTool] (`3`) if `security` is absent.
Future<ProvisioningProfileInfo> inspectProvisioningProfile(
  VerbContext context,
  File profileFile,
) async {
  if (!profileFile.existsSync()) {
    throw ShipException(
      'provisioning profile `${profileFile.path}` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }

  ensureToolAvailable(
    context,
    'security',
    installHint: 'requires macOS `security` CLI',
  );

  final cmsResult = await context.capture([
    'security',
    'cms',
    '-D',
    '-i',
    profileFile.path,
  ]);
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted while decoding provisioning profile',
    );
  }
  if (cmsResult.exitCode == ExitCode.missingTool) {
    throw const ShipException(
      'macOS `security` CLI not found on PATH',
      exitCode: ExitCode.missingTool,
    );
  }
  if (cmsResult.exitCode != ExitCode.success) {
    final detail = cmsResult.stderr.trim();
    throw ShipException(
      'failed to decode provisioning profile via `security cms -D` '
      '(exit ${cmsResult.exitCode})${detail.isEmpty ? '' : ': $detail'}',
      exitCode: ExitCode.invalidFile,
    );
  }

  try {
    return parseProvisioningProfilePlist(cmsResult.stdout);
  } on FormatException catch (error) {
    throw ShipException(
      'invalid provisioning profile `${p.basename(profileFile.path)}`: '
      '${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
}

String _requireNonEmptyString(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('provisioning profile missing required `$key`');
  }
  return value.trim();
}

List<String> _stringList(Object? value) {
  if (value is! List<Object?>) {
    return const [];
  }
  return [
    for (final item in value)
      if (item is String && item.trim().isNotEmpty) item.trim(),
  ];
}

String _stripApplicationIdentifierPrefix(String raw, List<String> prefixes) {
  for (final prefix in prefixes) {
    final token = '$prefix.';
    if (prefix.isNotEmpty && raw.startsWith(token)) {
      return raw.substring(token.length);
    }
  }
  return raw;
}

String resolveProfileExtension(
  SecretSource source,
  ProvisioningProfileInfo info,
) {
  if (source case FileSecret(:final path)) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.provisionprofile')) {
      return 'provisionprofile';
    }
    if (lower.endsWith('.mobileprovision')) {
      return 'mobileprovision';
    }
  }
  return info.fileExtension;
}

/// A profile that passed its checks and is to be installed.
typedef StagedProfile = ({
  ProvisioningProfileInfo info,
  Uint8List bytes,
  String ext,
});

/// The profiles one signing session put where Xcode reads them.
///
/// Only files created by [install] are recorded, so [remove] takes away nothing
/// that was there before.
final class ProfileInstallation {
  final _installed = <String>[];

  /// The files created so far.
  List<String> get installedPaths => _installed;

  /// Copies [profiles] under [home], into both directories Xcode reads: Xcode
  /// 16 a new one, older Xcode the old one.
  void install(Directory home, List<StagedProfile> profiles) {
    final targetDirs = <String>[
      p.join(
        home.path,
        'Library',
        'Developer',
        'Xcode',
        'UserData',
        'Provisioning Profiles',
      ),
      p.join(home.path, 'Library', 'MobileDevice', 'Provisioning Profiles'),
    ];

    for (final staged in profiles) {
      final fileName = '${staged.info.uuid}.${staged.ext}';
      for (final dirPath in targetDirs) {
        Directory(dirPath).createSync(recursive: true);
        final targetPath = p.join(dirPath, fileName);
        if (FileSystemEntity.typeSync(targetPath, followLinks: false) !=
            FileSystemEntityType.notFound) {
          // Pre-existing profile — leave untouched and never record for
          // deletion.
          continue;
        }
        final targetFile = File(targetPath);
        try {
          targetFile.createSync(exclusive: true);
        } on PathExistsException {
          continue;
        }
        _installed.add(targetPath);
        targetFile.writeAsBytesSync(staged.bytes, flush: true);
      }
    }
  }

  /// Deletes the files [install] created; one that cannot be deleted stays.
  void remove() {
    for (final installedPath in _installed) {
      try {
        final file = File(installedPath);
        if (file.existsSync()) {
          file.deleteSync();
        }
      } on FileSystemException {
        // Best-effort removal of newly installed provisioning profile.
      }
    }
  }
}
