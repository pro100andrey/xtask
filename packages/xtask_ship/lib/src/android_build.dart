/// Android App Bundle (`.aab`) and APK build helpers and verbs.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'android_artifact.dart';
import 'android_config.dart';
import 'android_signing.dart';
import 'flutter_build.dart';
import 'platform.dart';
import 'secret.dart';
import 'version.dart';

export 'android_signing.dart'
    show androidKeyPropertiesPathEnvVar, gradleKeyPropertiesProjectEnvVar;

final _gradleFlavorPattern = RegExp(r'^[A-Za-z][A-Za-z0-9_]*$');

/// Result of building an Android App Bundle or APK(s).
final class AndroidBuildResult {
  /// Creates an [AndroidBuildResult].
  AndroidBuildResult({
    required List<File> artifacts,
    this.version,
    this.flavor,
    this.verified = false,
  }) : artifacts = List.unmodifiable(artifacts) {
    if (artifacts.isEmpty) {
      throw ArgumentError.value(artifacts, 'artifacts', 'must not be empty');
    }
  }

  /// All built artifact files (1 entry for `.aab` or single `.apk`; multiple
  /// entries for `--split-per-abi` APK builds).
  final List<File> artifacts;

  /// Primary built artifact file (`artifacts.first`).
  File get artifact => artifacts.first;

  /// Resolved [AppVersion] passed to the build, if any.
  final AppVersion? version;

  /// Product flavor passed to the build, if any.
  final String? flavor;

  /// Whether [verifyAndroidArtifact] succeeded on every produced artifact.
  final bool verified;

  @override
  String toString() =>
      'AndroidBuildResult('
      'artifacts: [${artifacts.map((f) => f.path).join(', ')}], '
      'version: $version, flavor: $flavor, verified: $verified)';
}

/// Builds a release Android App Bundle (`.aab`) for [app].
///
/// Wraps the build inside [withAndroidSigning] when [AndroidApp.keystore] is
/// configured. Runs `flutter build appbundle --release` by default, or
/// `./gradlew` / `.\gradlew.bat` `bundleRelease` (or `bundle<Flavor>Release`)
/// when [useGradle] is `true`.
///
/// Preserves [ExitCode.missingTool] (`3`) if `flutter`, `gradlew`, `keytool`,
/// or a signature verification tool is missing.
Future<AndroidBuildResult> buildAndroidBundle(
  VerbContext context,
  AndroidApp app, {
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  bool useGradle = false,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  ShipHost? host,
}) async {
  if (version != null && buildNumber != null) {
    throw ArgumentError('cannot specify both `version` and `buildNumber`');
  }
  if (context.isInterrupted) {
    throw const ShipException('interrupted before Android bundle build');
  }
  final effectiveHost = host ?? ShipHost.current();
  validateAndroidPackageName(app.packageName);
  final effective = options.withDefaultFlavor(app.flavor);
  final effectiveFlavor = effective.flavor;
  // Flutter's Gradle plugin takes the version only from `flutter.versionName`
  // and `flutter.versionCode` in `android/local.properties`, which `flutter
  // build` writes. It never reads `-PversionName`/`-PversionCode`, so the
  // build would succeed with a different versionCode than asked for.
  if (useGradle && (version != null || buildNumber != null)) {
    throw const ShipException(
      '`version` and `buildNumber` cannot be applied with `useGradle: true`: '
      'the Flutter Gradle plugin reads the version from `local.properties`, '
      'not from `-P` arguments. Build with `flutter build` (omit '
      '`useGradle`), or set `versionName`/`versionCode` in '
      '`android/app/build.gradle` from your own Gradle properties and pass '
      'them through `extraArgs`',
      exitCode: ExitCode.invalidFile,
    );
  }

  if (useGradle &&
      (effective.obfuscate ||
          effective.splitDebugInfo != null ||
          effective.dartDefines.isNotEmpty ||
          effective.dartDefineFromFile.isNotEmpty ||
          effective.target != null)) {
    throw const ShipException(
      '`obfuscate`, `splitDebugInfo`, `dartDefines`, `dartDefineFromFile`, '
      'and `target` apply only to `flutter build` and cannot be used with '
      '`useGradle: true`',
      exitCode: ExitCode.invalidFile,
    );
  }
  effective.validate();
  _requireGradleFlavor(effectiveFlavor);

  final projectDir = resolveFlutterProject(context, app.projectDir);
  final effectiveVersion = await resolveRequestedVersion(
    context,
    directory: app.projectDir,
    version: version,
    buildNumber: buildNumber,
    host: effectiveHost,
  );

  final validatedVersion = _validateAndroidVersion(effectiveVersion);

  final String runDir;
  final String toolExecutable;
  if (useGradle) {
    runDir = _resolveGradleWorkingDir(projectDir, effectiveHost);
    toolExecutable = effectiveHost.isWindows ? r'.\gradlew.bat' : './gradlew';
    ensureToolAvailable(
      context,
      toolExecutable,
      workingDirectory: runDir,
      installHint: 'ensure the Gradle wrapper exists in `$runDir`',
    );
  } else {
    runDir = projectDir.path;
    toolExecutable = 'flutter';
    ensureToolAvailable(
      context,
      toolExecutable,
      workingDirectory: runDir,
      installHint: 'install the Flutter SDK and add it to PATH',
    );
  }

  Future<AndroidBuildResult> runBuild(AndroidSigningSession? session) async {
    final childEnv = _buildChildEnv(session);
    final List<String> argv;

    if (useGradle) {
      final taskName = effectiveFlavor == null
          ? 'bundleRelease'
          : 'bundle${_capitalize(effectiveFlavor)}Release';
      argv = <String>[
        toolExecutable,
        taskName,
        // On Windows, omit `-PkeyPropertiesPath=...` from `gradlew.bat` argv
        // so cmd.exe batch metacharacters in `%TEMP%` (`&`, `(`, `)`, `%`) can
        // never break command parsing; Gradle reads
        // `ORG_GRADLE_PROJECT_keyPropertiesPath` from `env` automatically.
        if (!effectiveHost.isWindows)
          if (session?.keyPropertiesFile case final keyProps?)
            '-PkeyPropertiesPath=${keyProps.path}',
        ...effective.extraArgs,
      ];
    } else {
      argv = <String>[
        toolExecutable,
        'build',
        'appbundle',
        '--release',
        ...effective.args(
          buildName: validatedVersion?.androidVersionName,
          buildNumber: validatedVersion?.androidVersionCode.toString(),
        ),
      ];
    }

    final exitCode = await context.run(
      argv,
      workingDirectory: runDir,
      env: childEnv,
    );
    _checkBuildExit(context, argv.first, exitCode);

    final artifact = locateBundleArtifact(
      context,
      projectDir: projectDir,
      gradleDir: useGradle ? Directory(runDir) : null,
      flavor: effectiveFlavor,
      outputPath: outputPath,
    );

    await _verifyBuiltArtifact(
      context,
      artifact.path,
      verifyArtifact: verifyArtifact,
      verifySignature: verifySignature,
      fallbackToJarsigner: fallbackToJarsigner,
      host: effectiveHost,
    );

    return AndroidBuildResult(
      artifacts: [artifact],
      version: validatedVersion,
      flavor: effectiveFlavor,
      verified: verifyArtifact,
    );
  }

  final keystore = app.keystore;
  if (keystore == null) {
    return runBuild(null);
  }
  return withAndroidSigning(
    context,
    keystore,
    runBuild,
    verifyKeystore: verifyKeystore,
    host: effectiveHost,
  );
}

/// `do:` verb wrapping [buildAndroidBundle].
Verb androidBuildBundle(
  AndroidApp app, {
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  bool useGradle = false,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  ShipHost? host,
}) => (context) async {
  if (context.args.isNotEmpty) {
    context.log(
      'androidBuildBundle takes no positional CLI arguments; configure options '
      'in xtask.dart',
    );
    return ExitCode.invalidFile;
  }
  try {
    final result = await buildAndroidBundle(
      context,
      app,
      version: version,
      buildNumber: buildNumber,
      options: options,
      useGradle: useGradle,
      verifyKeystore: verifyKeystore,
      verifyArtifact: verifyArtifact,
      verifySignature: verifySignature,
      fallbackToJarsigner: fallbackToJarsigner,
      outputPath: outputPath,
      host: host,
    );
    context.log('built Android App Bundle: ${result.artifact.path}');
    return ExitCode.success;
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
};

/// Builds one or more release Android APKs via `flutter build apk --release`
/// (optionally passing `--split-per-abi`).
Future<AndroidBuildResult> buildAndroidApk(
  VerbContext context,
  AndroidApp app, {
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  bool splitPerAbi = false,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  ShipHost? host,
}) async {
  if (version != null && buildNumber != null) {
    throw ArgumentError('cannot specify both `version` and `buildNumber`');
  }
  if (context.isInterrupted) {
    throw const ShipException('interrupted before Android APK build');
  }
  final effectiveHost = host ?? ShipHost.current();
  validateAndroidPackageName(app.packageName);
  final effective = options.withDefaultFlavor(app.flavor)..validate();
  final effectiveFlavor = effective.flavor;
  _requireGradleFlavor(effectiveFlavor);
  final projectDir = resolveFlutterProject(context, app.projectDir);
  final effectiveVersion = await resolveRequestedVersion(
    context,
    directory: app.projectDir,
    version: version,
    buildNumber: buildNumber,
    host: effectiveHost,
  );
  final validatedVersion = _validateAndroidVersion(effectiveVersion);
  ensureToolAvailable(
    context,
    'flutter',
    workingDirectory: projectDir.path,
    installHint: 'install the Flutter SDK and add it to PATH',
  );

  Future<AndroidBuildResult> runBuild(AndroidSigningSession? session) async {
    final childEnv = _buildChildEnv(session);
    final argv = <String>[
      'flutter',
      'build',
      'apk',
      '--release',
      if (splitPerAbi) '--split-per-abi',
      ...effective.args(
        buildName: validatedVersion?.androidVersionName,
        buildNumber: validatedVersion?.androidVersionCode.toString(),
      ),
    ];

    final exitCode = await context.run(
      argv,
      workingDirectory: projectDir.path,
      env: childEnv,
    );
    _checkBuildExit(context, argv.first, exitCode);

    final artifacts = locateApkArtifacts(
      context,
      projectDir: projectDir,
      flavor: effectiveFlavor,
      splitPerAbi: splitPerAbi,
      outputPath: outputPath,
    );

    for (final apk in artifacts) {
      await _verifyBuiltArtifact(
        context,
        apk.path,
        verifyArtifact: verifyArtifact,
        verifySignature: verifySignature,
        fallbackToJarsigner: fallbackToJarsigner,
        host: effectiveHost,
      );
    }

    return AndroidBuildResult(
      artifacts: artifacts,
      version: validatedVersion,
      flavor: effectiveFlavor,
      verified: verifyArtifact,
    );
  }

  final keystore = app.keystore;
  if (keystore == null) {
    return runBuild(null);
  }
  return withAndroidSigning(
    context,
    keystore,
    runBuild,
    verifyKeystore: verifyKeystore,
    host: effectiveHost,
  );
}

/// `do:` verb wrapping [buildAndroidApk].
Verb androidBuildApk(
  AndroidApp app, {
  AppVersion? version,
  BuildNumberSource? buildNumber,
  FlutterBuildOptions options = const FlutterBuildOptions(),
  bool splitPerAbi = false,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  ShipHost? host,
}) => (context) async {
  if (context.args.isNotEmpty) {
    context.log(
      'androidBuildApk takes no positional CLI arguments; configure options in '
      'xtask.dart',
    );
    return ExitCode.invalidFile;
  }
  try {
    final result = await buildAndroidApk(
      context,
      app,
      version: version,
      buildNumber: buildNumber,
      options: options,
      splitPerAbi: splitPerAbi,
      verifyKeystore: verifyKeystore,
      verifyArtifact: verifyArtifact,
      verifySignature: verifySignature,
      fallbackToJarsigner: fallbackToJarsigner,
      outputPath: outputPath,
      host: host,
    );
    final paths = result.artifacts.map((f) => f.path).join(', ');
    context.log('built Android APK(s): $paths');
    return ExitCode.success;
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
};

/// The checks a build runs on each file it produced. The two flags are
/// independent: skipping the archive inspection does not skip the signature.
Future<void> _verifyBuiltArtifact(
  VerbContext context,
  String artifactPath, {
  required bool verifyArtifact,
  required bool verifySignature,
  required bool fallbackToJarsigner,
  required ShipHost host,
}) async {
  if (verifyArtifact) {
    await verifyAndroidArtifact(context, artifactPath);
  }
  if (verifySignature) {
    await verifyAndroidSignature(
      context,
      artifactPath,
      fallbackToJarsigner: fallbackToJarsigner,
      host: host,
    );
  }
}

/// Gradle puts a product flavor into its task and source set names, so it must
/// be an identifier: less than the other platforms take.
void _requireGradleFlavor(String? flavor) {
  if (flavor != null && !_gradleFlavorPattern.hasMatch(flavor)) {
    throw ShipException(
      'invalid Android flavor `$flavor`: expected an identifier starting with '
      'a letter and containing only `[A-Za-z0-9_]`',
      exitCode: ExitCode.invalidFile,
    );
  }
}

AppVersion? _validateAndroidVersion(AppVersion? version) {
  if (version == null) {
    return null;
  }
  final versionName = version.androidVersionName;
  if (versionName.trim().isEmpty ||
      versionName.startsWith('-') ||
      versionName.trim().startsWith('-') ||
      versionName.contains('\n') ||
      versionName.contains('\r') ||
      versionName.contains('\x00')) {
    throw ShipException(
      'invalid Android versionName `$versionName`: must be a non-empty '
      'single-line value not starting with `-`',
      exitCode: ExitCode.invalidFile,
    );
  }
  try {
    final _ = version.androidVersionCode;
  } on FormatException catch (error) {
    throw ShipException(
      'invalid Android version `$version`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  return version;
}

Map<String, String>? _buildChildEnv(AndroidSigningSession? session) {
  if (session == null) {
    return null;
  }
  return <String, String>{
    ...session.env,
    if (session.keyPropertiesFile case final keyProps?) ...{
      androidKeyPropertiesPathEnvVar: keyProps.path,
      gradleKeyPropertiesProjectEnvVar: keyProps.path,
    },
  };
}

String _resolveGradleWorkingDir(Directory projectDir, ShipHost host) {
  final wrapper = host.isWindows ? 'gradlew.bat' : 'gradlew';
  final directWrapper = File(p.join(projectDir.path, wrapper));
  if (directWrapper.existsSync()) {
    return projectDir.path;
  }
  final nestedAndroidDir = Directory(p.join(projectDir.path, 'android'));
  if (File(p.join(nestedAndroidDir.path, wrapper)).existsSync() ||
      nestedAndroidDir.existsSync()) {
    return nestedAndroidDir.path;
  }
  return projectDir.path;
}

void _checkBuildExit(VerbContext context, String tool, int exitCode) {
  if (context.isInterrupted) {
    throw const ShipException('Android build interrupted');
  }
  if (exitCode == ExitCode.success) {
    return;
  }
  if (exitCode == ExitCode.missingTool) {
    throw ShipException(
      '`$tool` was not found on PATH',
      exitCode: ExitCode.missingTool,
    );
  }
  throw ShipException('Android build failed (`$tool` exited with $exitCode)');
}

String _capitalize(String value) =>
    value.isEmpty ? value : value[0].toUpperCase() + value.substring(1);
