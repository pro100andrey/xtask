/// The iOS `.ipa` build.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../apple_config.dart';
import '../asc_auth.dart';
import '../flutter_build.dart';
import '../platform.dart';
import '../secret.dart';
import '../version.dart';
import 'common.dart';
import 'export_options.dart';
import 'provisioning_profile.dart';
import 'signing_session.dart';

/// Builds an iOS `.ipa` archive for [app], optionally installing signing
/// credentials via [withAppleSigning] when [AppleApp.signing] is configured.
///
/// Writes an Xcode 15.4+ `ExportOptions.plist` into a scratch directory and
/// invokes `flutter build ipa --release --export-options-plist=<path>`, or
/// `flutter build ios --config-only`, `xcodebuild archive` and
/// `xcodebuild -exportArchive` when [buildMethod] is an [XcodebuildArchive].
/// [options] go to `flutter` either way.
Future<int> buildIosIpa(
  VerbContext context,
  AppleApp app, {
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  IosBuildMethod buildMethod = const FlutterIpaBuild(),
  IosExportOptions export = const IosExportOptions(),
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) async {
  try {
    if (app.platform != ApplePlatform.ios) {
      throw ShipException(
        'buildIosIpa requires ApplePlatform.ios, got ${app.platform.name}',
        exitCode: ExitCode.invalidFile,
      );
    }
    final effectiveHost = host ?? ShipHost.current();
    if (!effectiveHost.isMacOS) {
      throw ShipException(
        'iOS IPA builds require macOS '
        '(current host: ${effectiveHost.operatingSystem})',
        exitCode: ExitCode.invalidFile,
      );
    }

    final flutter = options.withDefaultFlavor(app.flavor)..validate();
    final xcode = switch (buildMethod) {
      FlutterIpaBuild() => null,
      final XcodebuildArchive archive => archive,
    };
    if (xcode != null) {
      if (app.scheme case final scheme?) {
        validateFlavorName(scheme, label: 'Xcode scheme');
      }
    }
    final projectDirectory = resolveFlutterProject(context, app.projectDir);
    final effectiveVersion = (await resolveRequestedVersion(
      context,
      directory: app.projectDir,
      version: version,
      buildNumber: buildNumber,
      host: effectiveHost,
    ))?.requireApple();
    final provisioningProfiles = export.provisioningProfiles;
    final signingStyle =
        export.signingStyle ??
        ((app.signing != null || (provisioningProfiles?.isNotEmpty ?? false))
            ? AppleSigningStyle.manual
            : AppleSigningStyle.automatic);
    if (app.teamId.trim().isEmpty &&
        (app.signing?.teamId?.trim().isEmpty ?? true)) {
      throw const ShipException(
        'AppleApp.teamId must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final isAutomatic = signingStyle == AppleSigningStyle.automatic;
    final isManual = signingStyle == AppleSigningStyle.manual;
    if (isManual &&
        (provisioningProfiles == null || provisioningProfiles.isEmpty) &&
        (app.signing?.provisioningProfiles.isEmpty ?? true)) {
      throw const ShipException(
        'manual iOS signing requires provisioning profiles (pass '
        '`provisioningProfiles` or configure '
        '`AppleSigningConfig.provisioningProfiles`)',
        exitCode: ExitCode.invalidFile,
      );
    }

    Future<int> runBuild(
      AppleSigningSession? session,
    ) => context.withScratchDir((scratch) async {
      final profileMap = isAutomatic
          ? const <String, String>{}
          : _resolveExportProfiles(
              explicit: provisioningProfiles,
              session: session,
              bundleId: app.bundleId,
            );
      final exportOptionsXml = buildExportOptionsPlist(
        method: app.exportMethod,
        teamId: session?.teamId ?? app.teamId,
        provisioningProfiles: profileMap,
        signingStyle: signingStyle.name,
        signingCertificate: isAutomatic
            ? null
            : (session?.signingIdentity ?? app.signing?.signingIdentity),
        stripSwiftSymbols: export.stripSwiftSymbols,
        uploadSymbols: export.uploadSymbols,
        manageAppVersionAndBuildNumber: export.manageAppVersionAndBuildNumber,
      );
      final plistFile = File(p.join(scratch.path, 'ExportOptions.plist'))
        ..writeAsStringSync(exportOptionsXml, flush: true);

      if (xcode == null) {
        final argv = <String>[
          'flutter',
          'build',
          'ipa',
          '--release',
          '--export-options-plist=${plistFile.path}',
          ...flutter.args(
            buildName: effectiveVersion?.iosShortVersion,
            buildNumber: effectiveVersion?.iosBundleVersion,
          ),
        ];
        return runStep(
          context,
          argv,
          workingDirectory: app.projectDir,
          description: 'flutter build ipa',
        );
      }

      final scheme = app.scheme ?? flutter.flavor ?? 'Runner';
      final workspace =
          nonEmptyOrNull(app.workspace) ?? 'ios/Runner.xcworkspace';
      if (workspace.startsWith('-') ||
          workspace.contains('\x00') ||
          workspace.contains('\r') ||
          workspace.contains('\n')) {
        throw ShipException(
          'invalid Apple workspace `$workspace`',
          exitCode: ExitCode.invalidFile,
        );
      }
      final resolvedArchivePath = switch (xcode.archivePath) {
        null => p.join(scratch.path, '$scheme.xcarchive'),
        final path => resolveAgainstRoot(context, path, label: 'archivePath'),
      };
      final resolvedExportPath = switch (xcode.exportPath) {
        null => p.join(projectDirectory.path, 'build', 'ios', 'ipa'),
        final path => resolveAgainstRoot(context, path, label: 'exportPath'),
      };

      // `xcodebuild` takes dart defines, obfuscation, split debug info and the
      // flavor only from `ios/Flutter/Generated.xcconfig`, which would
      // otherwise hold what the last `flutter` run left there.
      final configureCode = await runStep(
        context,
        <String>[
          'flutter',
          'build',
          'ios',
          '--config-only',
          _flutterBuildModeFlag(xcode.configuration),
          '--no-codesign',
          ...flutter.args(
            buildName: effectiveVersion?.iosShortVersion,
            buildNumber: effectiveVersion?.iosBundleVersion,
          ),
        ],
        workingDirectory: app.projectDir,
        description: 'flutter build ios --config-only',
      );
      if (configureCode != ExitCode.success) {
        return configureCode;
      }

      final effectiveTeamId = session?.teamId ?? app.teamId;

      String? authKeyPath;
      String? authKeyId;
      String? authKeyIssuerId;
      // Only automatic signing has `xcodebuild` sign in to Apple.
      if (isAutomatic && app.ascApiKey != null) {
        final resolvedKey = await resolveAscApiKey(
          context,
          app.ascApiKey!,
          host: effectiveHost,
        );
        emitCiMask(context, resolvedKey.privateKeyPem, host: effectiveHost);
        final p8File = await resolvedKey.materializeP8(
          context,
          scratch,
          host: effectiveHost,
        );
        authKeyPath = p8File.path;
        authKeyId = resolvedKey.keyId;
        authKeyIssuerId = resolvedKey.issuerId;
      }

      final autoAuthArgs = <String>[
        if (isAutomatic) ...[
          '-allowProvisioningUpdates',
          if (authKeyPath != null &&
              authKeyId != null &&
              authKeyIssuerId != null) ...[
            '-authenticationKeyPath',
            authKeyPath,
            '-authenticationKeyID',
            authKeyId,
            '-authenticationKeyIssuerID',
            authKeyIssuerId,
          ],
        ],
      ];

      final archiveArgv = <String>[
        'xcodebuild',
        if (workspace.endsWith('.xcodeproj')) ...[
          '-project',
          workspace,
        ] else ...[
          '-workspace',
          workspace,
        ],
        '-scheme',
        scheme,
        '-configuration',
        xcode.configuration,
        '-destination',
        'generic/platform=iOS',
        '-archivePath',
        resolvedArchivePath,
        ...autoAuthArgs,
        if (effectiveVersion != null) ...[
          'MARKETING_VERSION=${effectiveVersion.iosShortVersion}',
          'CURRENT_PROJECT_VERSION=${effectiveVersion.iosBundleVersion}',
          // The Flutter Xcode template derives the plist version from these.
          'FLUTTER_BUILD_NAME=${effectiveVersion.iosShortVersion}',
          'FLUTTER_BUILD_NUMBER=${effectiveVersion.iosBundleVersion}',
        ],
        if (app.signing != null) 'DEVELOPMENT_TEAM=$effectiveTeamId',
        ...xcode.extraArgs,
        'archive',
      ];

      final archiveCode = await runStep(
        context,
        archiveArgv,
        workingDirectory: app.projectDir,
        description: 'xcodebuild archive',
      );
      if (archiveCode != ExitCode.success) {
        if (isManual) {
          // The archive step does not apply signing overrides; the project
          // itself decides which identity and profile are used.
          context.log(
            'manual signing is not injected into the archive: the Xcode '
            'project must be configured for manual signing (signing style, '
            'team, profile and identity set on the Runner target)',
          );
        }
        return archiveCode;
      }

      final exportArgv = <String>[
        'xcodebuild',
        '-exportArchive',
        '-archivePath',
        resolvedArchivePath,
        '-exportPath',
        resolvedExportPath,
        '-exportOptionsPlist',
        plistFile.path,
        ...autoAuthArgs,
      ];
      return runStep(
        context,
        exportArgv,
        workingDirectory: app.projectDir,
        description: 'xcodebuild -exportArchive',
      );
    }, prefix: 'xtask_ios_ipa_');

    return await withSigningIfConfigured(
      context,
      app,
      runBuild,
      host: host,
      homeDirectory: homeDirectory,
      now: now,
    );
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
}

/// `do:` verb wrapping [buildIosIpa].
Verb appleBuildIpa(
  AppleApp app, {
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  IosBuildMethod buildMethod = const FlutterIpaBuild(),
  IosExportOptions export = const IosExportOptions(),
  ShipHost? host,
  Directory? homeDirectory,
  DateTime Function()? now,
}) =>
    (context) => buildIosIpa(
      context,
      app,
      version: version,
      buildNumber: buildNumber,
      options: options,
      buildMethod: buildMethod,
      export: export,
      host: host,
      homeDirectory: homeDirectory,
      now: now,
    );

Map<String, String> _resolveExportProfiles({
  required Map<String, String>? explicit,
  required AppleSigningSession? session,
  required String bundleId,
}) {
  if (explicit != null && explicit.isNotEmpty) {
    return explicit;
  }
  if (session == null || session.profiles.isEmpty) {
    return const {};
  }
  final resolved = <String, String>{};
  ProvisioningProfileInfo? wildcardMatch;
  for (final profile in session.profiles) {
    final pattern = profile.bundleIdPattern;
    if (pattern != null && pattern.isNotEmpty && !pattern.contains('*')) {
      resolved[pattern] = profile.name;
    } else if (profile.matchesBundleId(bundleId)) {
      wildcardMatch ??= profile;
    }
  }
  if (!resolved.containsKey(bundleId) && wildcardMatch != null) {
    resolved[bundleId] = wildcardMatch.name;
  }
  return resolved;
}

/// The `flutter build` mode of an Xcode [configuration], read from its name the
/// way Flutter's Xcode build phase reads it.
String _flutterBuildModeFlag(String configuration) {
  final name = configuration.toLowerCase();
  if (name.contains('debug')) {
    return '--debug';
  }
  return name.contains('profile') ? '--profile' : '--release';
}
