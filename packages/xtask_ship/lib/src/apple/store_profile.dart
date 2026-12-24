/// The provisioning profiles a Mac App Store package carries, and the
/// entitlements they ask of the signature. TestFlight takes no app without a
/// profile.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/process.dart';
import 'config.dart';
import 'plist.dart';
import 'provisioning_profile.dart';
import 'signing_session.dart';
import 'verify.dart';

const _appIdentifierKey = 'com.apple.application-identifier';
const _teamIdentifierKey = 'com.apple.developer.team-identifier';

/// What [StoreProfiles.embed] changes about the entitlements of the signature:
/// the file of the app and those of nested bundles, by path inside the app.
typedef StoreEntitlements = ({
  String? entitlements,
  Map<String, String> nested,
});

typedef _Given = ({ProvisioningProfileInfo info, Uint8List bytes});

/// The profiles of one macOS app on its way to the Mac App Store.
final class StoreProfiles {
  /// The profiles [session] has for [app], judged at [now].
  StoreProfiles(
    AppleApp app,
    AppleSigningSession? session, {
    required this.now,
  }) : bundleId = app.bundleId,
       teamId = app.signing?.teamId ?? app.teamId,
       _given = [
         if (session != null)
           for (var i = 0; i < session.profileBytes.length; i++)
             (info: session.profiles[i], bytes: session.profileBytes[i]),
       ];

  /// The bundle identifier of the app.
  final String bundleId;

  /// The team the profiles have to be of.
  final String teamId;

  /// The instant expiry is judged at.
  final DateTime now;

  final List<_Given> _given;

  /// Whether the run was given any profile.
  bool get anyGiven => _given.isNotEmpty;

  /// Refuses, before anything is built, profiles none of which fits the app,
  /// and an entitlements file that contradicts the one that does.
  void check(VerbContext context, String? entitlementsPath) {
    if (_given.isEmpty) {
      return;
    }
    final chosen = _select(bundleId);
    if (chosen == null) {
      final why = [
        for (final (:info, bytes: _) in _given)
          '`${info.name}` ${_misfit(info, bundleId)}',
      ];
      throw ShipException(
        'no profile of AppleSigningConfig.provisioningProfiles fits a Mac App '
        'Store package of `$bundleId`: ${why.join('; ')}. Give a Mac App Store '
        'distribution profile of this app, or none to keep what Xcode embeds.',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (entitlementsPath != null) {
      _refuseContradiction(
        _readEntitlementsFile(entitlementsPath),
        _identifiers(chosen.info, bundleId),
        chosen.info,
        entitlementsPath,
      );
    }
  }

  /// Writes into [appBundle], and into each app extension and helper `.app` in
  /// it, the profile that fits it, and answers with the entitlements files,
  /// written under [scratch], of the bundles whose signature lacks the
  /// identifiers of their profile. Call it before signing.
  Future<StoreEntitlements> embed(
    VerbContext context,
    Directory appBundle, {
    required String? entitlementsPath,
    required Map<String, String> nestedEntitlements,
    required Directory scratch,
  }) async {
    final root = await _prepare(
      context,
      appBundle,
      id: bundleId,
      isApp: true,
      entitlementsPath: entitlementsPath,
      output: p.join(scratch.path, 'app.entitlements'),
    );

    final overrides = {
      for (final MapEntry(:key, :value) in nestedEntitlements.entries)
        key.replaceAll(r'\', '/'): value,
    };
    final nested = <String, String>{};
    final bundles = _nestedApps(appBundle);
    for (var i = 0; i < bundles.length; i++) {
      final bundle = bundles[i];
      final id = _bundleIdOf(bundle);
      if (id == null) {
        continue;
      }
      final inside = p.posix.joinAll(
        p.split(p.relative(bundle.path, from: appBundle.path)),
      );
      final written = await _prepare(
        context,
        bundle,
        id: id,
        isApp: false,
        entitlementsPath:
            overrides[inside] ?? overrides[p.basename(bundle.path)],
        output: p.join(scratch.path, 'nested_$i.entitlements'),
      );
      if (written != null) {
        nested[inside] = written;
      }
    }
    return (entitlements: root, nested: nested);
  }

  /// The profile of one [bundle] into place, and the entitlements file it has
  /// to be signed with when that is not the one it would be: [output], or
  /// `null`.
  Future<String?> _prepare(
    VerbContext context,
    Directory bundle, {
    required String id,
    required bool isApp,
    required String? entitlementsPath,
    required String output,
  }) async {
    final name = p.basename(bundle.path);
    final embedded = File(
      p.join(bundle.path, 'Contents', 'embedded.provisionprofile'),
    );
    final chosen = _select(id);
    final ProvisioningProfileInfo profile;
    if (chosen != null) {
      profile = chosen.info;
      // A link would have the profile written wherever it leads.
      if (FileSystemEntity.typeSync(embedded.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        embedded.deleteSync();
      }
      embedded.parent.createSync(recursive: true);
      embedded.writeAsBytesSync(chosen.bytes, flush: true);
      context.log('put the profile `${profile.name}` into `$name`');
    } else if (embedded.existsSync()) {
      profile = await inspectProvisioningProfile(context, embedded);
      final why = _misfit(profile, id);
      if (why != null) {
        context.log(
          '`$name` carries the profile `${profile.name}`, which $why: App '
          'Store Connect does not take it for TestFlight',
        );
        return null;
      }
    } else {
      final consequence = isApp
          ? 'App Store Connect takes the package for the App Store only if '
                'the app claims no entitlement that needs one, and not for '
                'TestFlight'
          : 'TestFlight may ask for one';
      context.log(
        '`$name` carries no provisioning profile: $consequence. Give a Mac '
        'App Store distribution profile of `$id` in '
        'AppleSigningConfig.provisioningProfiles',
      );
      return null;
    }

    final wanted = _identifiers(profile, id);
    final Map<String, Object?> entitlements;
    if (entitlementsPath != null) {
      entitlements = _readEntitlementsFile(entitlementsPath);
      _refuseContradiction(entitlements, wanted, profile, entitlementsPath);
    } else {
      entitlements = await _signedEntitlements(context, bundle);
    }
    final changed = {
      for (final MapEntry(:key, :value) in wanted.entries)
        if (entitlements[key] != value) key: value,
    };
    if (changed.isEmpty) {
      return null;
    }
    File(output).writeAsStringSync(
      encodePlistXml({...entitlements, ...changed}),
      flush: true,
    );
    final added = [
      for (final MapEntry(:key, :value) in changed.entries) '$key=$value',
    ].join(', ');
    final to = entitlementsPath == null
        ? 'the entitlements it was built with'
        : 'those of `$entitlementsPath`, which is left as it is';
    context.log('`$name` is signed with $added of its profile added to $to');
    return output;
  }

  /// The profile to put into the bundle [id]: one for exactly that identifier
  /// before a wildcard, then the one that lasts longest.
  _Given? _select(String id) {
    final fitting =
        [
          for (final given in _given)
            if (_misfit(given.info, id) == null) given,
        ]..sort((a, b) {
          final exact = (b.info.bundleIdPattern == id ? 1 : 0).compareTo(
            a.info.bundleIdPattern == id ? 1 : 0,
          );
          return exact != 0
              ? exact
              : b.info.expirationDate.compareTo(a.info.expirationDate);
        });
    return fitting.firstOrNull;
  }

  /// Why [info] is not a Mac App Store profile of the bundle [id], or `null`
  /// when it is one.
  String? _misfit(ProvisioningProfileInfo info, String id) {
    final platforms = info.platforms.map((e) => e.toLowerCase());
    final forMac = platforms.isEmpty
        ? info.fileExtension == 'provisionprofile'
        : platforms.any((e) => e == 'osx' || e == 'macos');
    if (!forMac) {
      return 'is not a macOS profile';
    }
    if (info.provisionsAllDevices) {
      return 'is a Developer ID or in-house profile';
    }
    if (info.listsDevices) {
      return 'is a development profile';
    }
    if (!info.teamIds.contains(teamId)) {
      return 'is of the team ${info.teamIds.join(', ')}, not $teamId';
    }
    if (!info.matchesBundleId(id)) {
      return 'is for `${info.bundleIdPattern}`';
    }
    if (info.isExpiredAt(now)) {
      return 'has expired';
    }
    return null;
  }
}

/// The identifiers the signature of the bundle [id] has to carry beside
/// [profile], which [StoreProfiles] has found to be its own.
Map<String, String> _identifiers(ProvisioningProfileInfo profile, String id) {
  final appId =
      profile.entitlements[_appIdentifierKey] ??
      profile.entitlements['application-identifier'];
  final team = profile.entitlements[_teamIdentifierKey];
  // The prefix of an App ID is the team's, except in old accounts.
  final prefix = appId is String ? appId.split('.').first : '';
  final teamId = team is String ? team : profile.teamIds.first;
  return {
    _appIdentifierKey: '${prefix.isEmpty ? teamId : prefix}.$id',
    _teamIdentifierKey: teamId,
  };
}

void _refuseContradiction(
  Map<String, Object?> entitlements,
  Map<String, String> wanted,
  ProvisioningProfileInfo profile,
  String path,
) {
  for (final MapEntry(:key, :value) in wanted.entries) {
    final given = entitlements[key];
    if (given != null && given != value) {
      throw ShipException(
        '`$path` sets $key to `$given`, and the profile `${profile.name}` asks '
        'for `$value`: remove the key, which is added from the profile, or '
        'give the profile it belongs to',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

Map<String, Object?> _readEntitlementsFile(String path) {
  try {
    final parsed = parsePlistBytes(File(path).readAsBytesSync());
    if (parsed is Map<String, Object?>) {
      return parsed;
    }
  } on FormatException catch (error) {
    throw ShipException(
      'entitlements file `$path` is not a property list: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  throw ShipException(
    'entitlements file `$path` is not a dictionary',
    exitCode: ExitCode.invalidFile,
  );
}

/// The entitlements in the signature [bundle] has now; empty when it has none.
Future<Map<String, Object?>> _signedEntitlements(
  VerbContext context,
  Directory bundle,
) async {
  final name = p.basename(bundle.path);
  ensureToolAvailable(
    context,
    'codesign',
    installHint: 'requires macOS `codesign` CLI',
  );
  final result = await context.capture([
    'codesign',
    '-d',
    '--entitlements',
    '-',
    '--xml',
    bundle.path,
  ]);
  if (context.isInterrupted) {
    throw const ShipException('interrupted while reading entitlements');
  }
  // Signing over what cannot be read would drop it, the sandbox included.
  final unreadable =
      'cannot read the entitlements `$name` was built with; give them in '
      '`entitlementsPath` or `nestedEntitlements`';
  if (result.exitCode != ExitCode.success) {
    throw ShipException(
      '$unreadable (`codesign -d` exit ${result.exitCode}: '
      '${result.stderr.trim()})',
    );
  }
  if (result.stdout.trim().isEmpty) {
    return const {};
  }
  try {
    final parsed = parsePlistXml(result.stdout.trim());
    if (parsed is Map<String, Object?>) {
      return parsed;
    }
  } on FormatException catch (error) {
    throw ShipException('$unreadable (${error.message})');
  }
  throw ShipException(unreadable);
}

/// The app extensions and helper apps inside [appBundle], which have bundle
/// identifiers and profiles of their own.
List<Directory> _nestedApps(Directory appBundle) => [
  for (final entry in appBundle.listSync(recursive: true, followLinks: false))
    if (entry is Directory &&
        const {
          '.appex',
          '.app',
        }.contains(p.extension(entry.path).toLowerCase()))
      entry,
]..sort((a, b) => a.path.compareTo(b.path));

String? _bundleIdOf(Directory bundle) {
  final plist = File(p.join(bundle.path, 'Contents', 'Info.plist'));
  if (!plist.existsSync()) {
    return null;
  }
  try {
    final parsed = parsePlistBytes(plist.readAsBytesSync());
    return parsed is Map<String, Object?>
        ? plistStringValue(parsed, 'CFBundleIdentifier')
        : null;
  } on FormatException {
    return null;
  }
}
