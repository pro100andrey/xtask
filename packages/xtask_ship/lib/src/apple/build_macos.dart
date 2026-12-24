/// The macOS `.pkg`, `.dmg` and `.zip` builds.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/flutter_build.dart';
import '../common/paths.dart';
import '../common/platform.dart';
import '../common/ship_verb.dart';
import '../common/version.dart';
import 'codesign.dart';
import 'common.dart';
import 'config.dart';
import 'signing_session.dart';
import 'store_profile.dart';

/// Archive format produced by [buildMacosArchive] /
/// [appleBuildMacosArchive].
enum MacosArchiveFormat {
  /// Compressed disk image created with `hdiutil create` and signed with
  /// `codesign`.
  dmg,

  /// ZIP archive created with `ditto -c -k --keepParent` for direct
  /// distribution or `notarytool` submission.
  zip,
}

/// Builds a Mac App Store installer package (`.pkg`) by building the macOS
/// `.app` (unless [MacosSignOptions.skipBuild]), code-signing it inside-out
/// when an identity is known, and running
/// `productbuild --component <app> /Applications --sign <installerIdentity>`.
///
/// Before signing, the Mac App Store profile of
/// [AppleSigningConfig.provisioningProfiles] that fits the app is written into
/// it as `Contents/embedded.provisionprofile`, and likewise into each app
/// extension and helper `.app` that one fits; where none is given, what Xcode
/// embedded stays. The entitlements a bundle with a profile is signed with get
/// its application and team identifier. Profiles that are given and do not fit
/// the app refuse with `ExitCode.invalidFile` before anything is built.
///
/// [installerIdentity], or [AppleSigningConfig.installerIdentity], is
/// required.
///
/// Returns the `.pkg`. Throws a [ShipException] when the build is refused, or
/// a step of it fails.
Future<File> buildMacosMasPkg(
  VerbContext context,
  AppleApp app, {
  required String outputPkgPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  MacosSignOptions sign = const MacosSignOptions(),
  String? installerIdentity,
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) => _withSignedMacosApp(
  context,
  app,
  caller: 'buildMacosMasPkg',
  builds: 'macOS .pkg builds',
  version: version,
  buildNumber: buildNumber,
  options: options,
  sign: sign,
  host: host,
  homeDirectory: homeDirectory,
  now: now,
  prepare: () {
    final installer = nonEmptyOrNull(
      installerIdentity ?? app.signing?.installerIdentity,
    );
    if (installer == null) {
      throw const ShipException(
        'macOS App Store .pkg requires an installerIdentity '
        '(for example "3rd Party Mac Developer Installer: ...")',
        exitCode: ExitCode.invalidFile,
      );
    }
    final output = resolveAgainstRoot(
      context,
      outputPkgPath,
      label: 'outputPkgPath',
    );
    return (
      output: File(output),
      forAppStore: true,
      appIdentity: () =>
          (session) => nonEmptyOrNull(
            sign.signingIdentity ??
                session?.signingIdentity ??
                app.signing?.signingIdentity,
          ),
      pack: (appBundle, session) {
        File(output).parent.createSync(recursive: true);
        return runStep(
          context,
          [
            'productbuild',
            '--component',
            appBundle.path,
            '/Applications',
            '--sign',
            installer,
            if (session != null) ...['--keychain', session.keychainPath],
            output,
          ],
          workingDirectory: app.projectDir,
          description: 'productbuild',
        );
      },
    );
  },
);

/// `do:` verb wrapping [buildMacosMasPkg].
Verb appleBuildMacosPkg(
  AppleApp app, {
  required String outputPkgPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  MacosSignOptions sign = const MacosSignOptions(),
  String? installerIdentity,
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) => shipVerb(
  'appleBuildMacosPkg',
  (context) => buildMacosMasPkg(
    context,
    app,
    outputPkgPath: outputPkgPath,
    version: version,
    buildNumber: buildNumber,
    options: options,
    sign: sign,
    installerIdentity: installerIdentity,
    host: host,
    homeDirectory: homeDirectory,
    now: now,
  ),
);

/// Builds and signs a macOS app for distributing yourself, as a `.dmg`
/// (`hdiutil create`, then `codesign` on the `.dmg`) or a `.zip`
/// (`ditto -c -k --keepParent`). [format] follows the extension of
/// [outputPath] when null.
///
/// [MacosSignOptions.signingIdentity], or
/// [AppleSigningConfig.signingIdentity], is required.
///
/// Returns the archive. Throws a [ShipException] when the build is refused, or
/// a step of it fails.
Future<File> buildMacosArchive(
  VerbContext context,
  AppleApp app, {
  required String outputPath,
  MacosArchiveFormat? format,
  String? volumeName,
  bool includeApplicationsSymlink = true,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  MacosSignOptions sign = const MacosSignOptions(),
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) => _withSignedMacosApp(
  context,
  app,
  caller: 'buildMacosArchive',
  builds: 'macOS DMG/ZIP builds',
  version: version,
  buildNumber: buildNumber,
  options: options,
  sign: sign,
  host: host,
  homeDirectory: homeDirectory,
  now: now,
  prepare: () {
    final trimmedOutputPath = outputPath.trim();
    final effectiveFormat =
        format ??
        (trimmedOutputPath.toLowerCase().endsWith('.zip')
            ? MacosArchiveFormat.zip
            : MacosArchiveFormat.dmg);
    if (effectiveFormat == MacosArchiveFormat.dmg &&
        !trimmedOutputPath.toLowerCase().endsWith('.dmg')) {
      throw ShipException(
        'macOS DMG outputPath must end with `.dmg`, got `$outputPath`',
        exitCode: ExitCode.invalidFile,
      );
    }
    final output = resolveAgainstRoot(
      context,
      outputPath,
      label: 'outputPath',
    );
    late final String identity;
    return (
      output: File(output),
      forAppStore: false,
      appIdentity: () {
        final given = nonEmptyOrNull(
          sign.signingIdentity ?? app.signing?.signingIdentity,
        );
        if (given == null) {
          throw const ShipException(
            'macOS DMG/ZIP build requires a signingIdentity '
            '(for example "Developer ID Application: ...")',
            exitCode: ExitCode.invalidFile,
          );
        }
        identity = given;
        return (_) => given;
      },
      pack: (appBundle, session) {
        File(output).parent.createSync(recursive: true);
        return switch (effectiveFormat) {
          MacosArchiveFormat.zip => runStep(
            context,
            ['ditto', '-c', '-k', '--keepParent', appBundle.path, output],
            workingDirectory: app.projectDir,
            description: 'ditto zip archive',
          ),
          MacosArchiveFormat.dmg => _packDmg(
            context,
            app,
            appBundle,
            output: output,
            volumeName:
                nonEmptyOrNull(volumeName) ??
                p.basenameWithoutExtension(appBundle.path),
            includeApplicationsSymlink: includeApplicationsSymlink,
            identity: identity,
            keychainPath: session?.keychainPath,
          ),
        };
      },
    );
  },
);

/// `do:` verb wrapping [buildMacosArchive].
Verb appleBuildMacosArchive(
  AppleApp app, {
  required String outputPath,
  MacosArchiveFormat? format,
  String? volumeName,
  bool includeApplicationsSymlink = true,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  MacosSignOptions sign = const MacosSignOptions(),
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) => shipVerb(
  'appleBuildMacosArchive',
  (context) => buildMacosArchive(
    context,
    app,
    outputPath: outputPath,
    format: format,
    volumeName: volumeName,
    includeApplicationsSymlink: includeApplicationsSymlink,
    version: version,
    buildNumber: buildNumber,
    options: options,
    sign: sign,
    host: host,
    homeDirectory: homeDirectory,
    now: now,
  ),
);

/// What [_withSignedMacosApp] does differently for each package.
typedef _MacosPackaging = ({
  /// The package [pack] writes.
  File output,

  /// Whether the package goes to App Store Connect, which asks for
  /// provisioning profiles in it.
  bool forAppStore,

  /// Called once every path of [MacosSignOptions] is checked; answers who
  /// signs the app inside a session, null to leave it as built.
  String? Function(AppleSigningSession? session) Function() appIdentity,

  /// Packs the signed app.
  Future<void> Function(Directory appBundle, AppleSigningSession? session) pack,
});

/// Checks the run, then inside a signing session builds the macOS app, signs
/// it inside-out and hands it to the package.
///
/// [prepare] checks what only that package is asked for.
Future<File> _withSignedMacosApp(
  VerbContext context,
  AppleApp app, {
  required String caller,
  required String builds,
  required AppVersion? version,
  required BuildNumberSource? buildNumber,
  required FlutterBuildOptions options,
  required MacosSignOptions sign,
  required ShipHost? host,
  required Directory? homeDirectory,
  required DateTime Function()? now,
  required _MacosPackaging Function() prepare,
}) async {
  if (app.platform != ApplePlatform.macos) {
    throw ShipException(
      '$caller requires ApplePlatform.macos, got ${app.platform.name}',
      exitCode: ExitCode.invalidFile,
    );
  }
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isMacOS) {
    throw ShipException(
      '$builds require macOS '
      '(current host: ${effectiveHost.operatingSystem})',
      exitCode: ExitCode.invalidFile,
    );
  }

  final flutter = options.withDefaultFlavor(app.flavor)..validate();
  final projectDirectory = resolveFlutterProject(context, app.projectDir);
  final packaging = prepare();
  final resolvedEntitlements = switch (sign.entitlementsPath) {
    null => null,
    final path => resolveExistingFilePath(context, path, 'entitlements'),
  };
  final resolvedNestedEntitlements = _resolveNestedEntitlementsMap(
    context,
    sign.nestedEntitlements,
  );
  final appIdentity = packaging.appIdentity();

  final effectiveVersion = (await resolveRequestedVersion(
    context,
    directory: app.projectDir,
    version: version,
    buildNumber: buildNumber,
    host: effectiveHost,
  ))?.requireApple();

  Future<void> runBuild(AppleSigningSession? session) async {
    final profiles = packaging.forAppStore
        ? StoreProfiles(app, session, now: (now ?? DateTime.now)().toUtc())
        : null;
    profiles?.check(context, resolvedEntitlements);
    if (!sign.skipBuild) {
      await runStep(
        context,
        [
          'flutter',
          'build',
          'macos',
          '--release',
          ...flutter.args(
            buildName: effectiveVersion?.iosShortVersion,
            buildNumber: effectiveVersion?.iosBundleVersion,
          ),
        ],
        workingDirectory: app.projectDir,
        description: 'flutter build macos',
      );
    }

    final appBundle = _locateMacosAppBundle(
      context,
      projectDirectory: projectDirectory,
      explicitPath: sign.appBundlePath,
      flavor: flutter.flavor,
    );

    final identity = appIdentity(session);
    if (identity == null) {
      if (profiles?.anyGiven ?? false) {
        context.log(
          'no signing identity, so the app is left as built: no provisioning '
          'profile is put into it',
        );
      }
    } else {
      await context.withScratchDir((scratch) async {
        final added = await profiles?.embed(
          context,
          appBundle,
          entitlementsPath: resolvedEntitlements,
          nestedEntitlements: resolvedNestedEntitlements,
          scratch: scratch,
        );
        await codesignInsideOut(
          context,
          appBundle,
          identity: identity,
          keychainPath: session?.keychainPath,
          entitlementsPath: added?.entitlements ?? resolvedEntitlements,
          nestedEntitlements: {
            ...resolvedNestedEntitlements,
            ...?added?.nested,
          },
          hardenedRuntime: sign.hardenedRuntime,
          host: effectiveHost,
        );
      }, prefix: 'xtask_macos_sign_');
    }

    return packaging.pack(appBundle, session);
  }

  await withSigningIfConfigured(
    context,
    app,
    runBuild,
    host: host,
    homeDirectory: homeDirectory,
    now: now,
  );
  return packaging.output;
}

/// Stages [appBundle] beside a link to `/Applications`, makes the `.dmg` of
/// that and signs it.
Future<void> _packDmg(
  VerbContext context,
  AppleApp app,
  Directory appBundle, {
  required String output,
  required String volumeName,
  required bool includeApplicationsSymlink,
  required String identity,
  required String? keychainPath,
}) => context.withScratchDir((scratch) async {
  final stageDir = Directory(p.join(scratch.path, 'dmg_stage'))..createSync();
  await runStep(
    context,
    [
      'ditto',
      appBundle.path,
      p.join(stageDir.path, p.basename(appBundle.path)),
    ],
    workingDirectory: app.projectDir,
    description: 'ditto stage app for DMG',
  );
  if (includeApplicationsSymlink) {
    try {
      Link(p.join(stageDir.path, 'Applications')).createSync('/Applications');
    } on FileSystemException {
      // On non-POSIX test hosts without symlink privileges, proceed without
      // the convenience symlink.
    }
  }
  await runStep(
    context,
    [
      'hdiutil',
      'create',
      '-volname',
      volumeName,
      '-srcfolder',
      stageDir.path,
      '-ov',
      '-format',
      'UDZO',
      output,
    ],
    workingDirectory: app.projectDir,
    description: 'hdiutil create',
  );
  await runStep(
    context,
    [
      'codesign',
      '--force',
      '--sign',
      identity,
      '--timestamp',
      if (keychainPath != null) ...['--keychain', keychainPath],
      output,
    ],
    workingDirectory: app.projectDir,
    description: 'codesign DMG',
  );
}, prefix: 'xtask_macos_dmg_');

Directory _locateMacosAppBundle(
  VerbContext context, {
  required Directory projectDirectory,
  required String? explicitPath,
  String? flavor,
}) {
  if (explicitPath != null) {
    final resolved = resolveExistingArtifactPath(context, explicitPath);
    final dir = Directory(resolved);
    if (!dir.existsSync()) {
      throw ShipException(
        'macOS .app bundle `$explicitPath` does not exist',
        exitCode: ExitCode.invalidFile,
      );
    }
    return dir;
  }

  final trimmedFlavor = nonEmptyOrNull(flavor);
  final productsConfigDir = trimmedFlavor == null
      ? 'Release'
      : 'Release-$trimmedFlavor';
  final releaseDir = Directory(
    p.join(
      projectDirectory.path,
      'build',
      'macos',
      'Build',
      'Products',
      productsConfigDir,
    ),
  );
  if (!releaseDir.existsSync()) {
    throw ShipException(
      'macOS $productsConfigDir output directory `${releaseDir.path}` does not '
      'exist; build the app first or pass `appBundlePath`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final apps =
      releaseDir
          .listSync(followLinks: false)
          .whereType<Directory>()
          .where((entry) => entry.path.toLowerCase().endsWith('.app'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  if (apps.isEmpty) {
    throw ShipException(
      'no `.app` bundle found in `${releaseDir.path}`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (apps.length > 1) {
    throw ShipException(
      'multiple `.app` bundles found in `${releaseDir.path}` '
      '(${apps.map((d) => p.basename(d.path)).join(', ')}); pass '
      '`appBundlePath` explicitly',
      exitCode: ExitCode.invalidFile,
    );
  }
  return apps.first;
}

Map<String, String> _resolveNestedEntitlementsMap(
  VerbContext context,
  Map<String, String> nestedEntitlements,
) {
  if (nestedEntitlements.isEmpty) {
    return const {};
  }
  final resolved = <String, String>{};
  for (final MapEntry(:key, :value) in nestedEntitlements.entries) {
    final trimmedKey = nonEmptyOrNull(key);
    if (trimmedKey == null) {
      throw const ShipException(
        'nestedEntitlements key must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    resolved[trimmedKey] = resolveExistingFilePath(
      context,
      value,
      'nested entitlements',
    );
  }
  return resolved;
}
