/// Android App Bundle (`.aab`) and APK build helpers/verbs, Google Play
/// native debug symbols packaging, and ZIP/signature artifact verification.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'android_config.dart';
import 'android_signing.dart';
import 'platform.dart';
import 'secret.dart';
import 'version.dart';
import 'zip.dart';

export 'android_signing.dart'
    show androidKeyPropertiesPathEnvVar, gradleKeyPropertiesProjectEnvVar;

/// Standard Android NDK ABI directory names recognized by Google Play Console
/// when uploading native debug symbols.
const androidSupportedAbis = <String>{
  'arm64-v8a',
  'armeabi-v7a',
  'x86_64',
  'x86',
};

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
  String? flavor,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  String? target,
  bool useGradle = false,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  List<String> extraArgs = const [],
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
  final effectiveFlavor = _resolveFlavor(flavor ?? app.flavor);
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

  final projectDir = _resolveProjectDir(context, app.projectDir);
  final effectiveVersion = await _resolveVersionIfNeeded(
    context,
    projectDir: app.projectDir,
    version: version,
    buildNumber: buildNumber,
    host: effectiveHost,
  );

  if (useGradle) {
    if (obfuscate ||
        splitDebugInfo != null ||
        dartDefines.isNotEmpty ||
        dartDefineFromFile.isNotEmpty ||
        target != null) {
      throw const ShipException(
        '`obfuscate`, `splitDebugInfo`, `dartDefines`, `dartDefineFromFile`, '
        'and `target` apply only to `flutter build` and cannot be used with '
        '`useGradle: true`',
        exitCode: ExitCode.invalidFile,
      );
    }
  } else {
    _validateFlutterBuildFlags(
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
      target: target,
    );
  }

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
        ...extraArgs,
      ];
    } else {
      argv = _buildFlutterArgv(
        subcommand: 'appbundle',
        version: validatedVersion,
        flavor: effectiveFlavor,
        obfuscate: obfuscate,
        splitDebugInfo: splitDebugInfo,
        dartDefines: dartDefines,
        dartDefineFromFile: dartDefineFromFile,
        target: target,
        splitPerAbi: false,
        extraArgs: extraArgs,
      );
    }

    final exitCode = await context.run(
      argv,
      workingDirectory: runDir,
      env: childEnv,
    );
    _checkBuildExit(context, argv.first, exitCode);

    final artifact = _locateBundleArtifact(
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
  String? flavor,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  String? target,
  bool useGradle = false,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  List<String> extraArgs = const [],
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
      flavor: flavor,
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
      target: target,
      useGradle: useGradle,
      verifyKeystore: verifyKeystore,
      verifyArtifact: verifyArtifact,
      verifySignature: verifySignature,
      fallbackToJarsigner: fallbackToJarsigner,
      outputPath: outputPath,
      extraArgs: extraArgs,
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
  String? flavor,
  bool splitPerAbi = false,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  String? target,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  List<String> extraArgs = const [],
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
  final effectiveFlavor = _resolveFlavor(flavor ?? app.flavor);
  final projectDir = _resolveProjectDir(context, app.projectDir);
  final effectiveVersion = await _resolveVersionIfNeeded(
    context,
    projectDir: app.projectDir,
    version: version,
    buildNumber: buildNumber,
    host: effectiveHost,
  );
  _validateFlutterBuildFlags(
    obfuscate: obfuscate,
    splitDebugInfo: splitDebugInfo,
    dartDefines: dartDefines,
    dartDefineFromFile: dartDefineFromFile,
    target: target,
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
    final argv = _buildFlutterArgv(
      subcommand: 'apk',
      version: validatedVersion,
      flavor: effectiveFlavor,
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
      target: target,
      splitPerAbi: splitPerAbi,
      extraArgs: extraArgs,
    );

    final exitCode = await context.run(
      argv,
      workingDirectory: projectDir.path,
      env: childEnv,
    );
    _checkBuildExit(context, argv.first, exitCode);

    final artifacts = _locateApkArtifacts(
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
  String? flavor,
  bool splitPerAbi = false,
  bool obfuscate = false,
  String? splitDebugInfo,
  Map<String, String> dartDefines = const {},
  List<String> dartDefineFromFile = const [],
  String? target,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  List<String> extraArgs = const [],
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
      flavor: flavor,
      splitPerAbi: splitPerAbi,
      obfuscate: obfuscate,
      splitDebugInfo: splitDebugInfo,
      dartDefines: dartDefines,
      dartDefineFromFile: dartDefineFromFile,
      target: target,
      verifyKeystore: verifyKeystore,
      verifyArtifact: verifyArtifact,
      verifySignature: verifySignature,
      fallbackToJarsigner: fallbackToJarsigner,
      outputPath: outputPath,
      extraArgs: extraArgs,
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

/// Packages native `.so` debug symbols from ABI subdirectories (`arm64-v8a`,
/// `armeabi-v7a`, `x86_64`, `x86`) under [nativeLibsDir] into [outZip] with
/// entries directly at `<abi>/<name>.so` (the exact Google Play Console
/// layout).
///
/// Refuses symlinks, writing [outZip] inside [nativeLibsDir], or empty output
/// (no `.so` symbols found).
File packNativeDebugSymbols(Directory nativeLibsDir, File outZip) {
  if (!nativeLibsDir.existsSync()) {
    throw ShipException(
      'native debug symbols directory `${nativeLibsDir.path}` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (FileSystemEntity.typeSync(outZip.path, followLinks: false) ==
      FileSystemEntityType.link) {
    throw ShipException(
      'output native debug symbols path `${outZip.path}` must not be a '
      'symbolic link',
      exitCode: ExitCode.invalidFile,
    );
  }

  final canonicalRoot = nativeLibsDir.resolveSymbolicLinksSync();
  final canonicalOut = resolveRealWithAncestors(outZip.path);
  if (p.equals(canonicalOut, canonicalRoot) ||
      p.isWithin(canonicalRoot, canonicalOut)) {
    throw ShipException(
      'output native debug symbols ZIP `${outZip.path}` must not be inside '
      'source directory `${nativeLibsDir.path}`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final entries = <({String name, File file, DateTime? lastModified})>[];
  final topLevel = Directory(canonicalRoot).listSync(followLinks: false)
    ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));

  for (final entity in topLevel) {
    final abi = p.basename(entity.path);
    if (!androidSupportedAbis.contains(abi)) {
      continue;
    }
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw ShipException(
        'refusing symbolic link ABI directory `${entity.path}` when packing '
        'native debug symbols',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (type != FileSystemEntityType.directory) {
      continue;
    }
    final abiFiles = Directory(entity.path).listSync(followLinks: false)
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final child in abiFiles) {
      final childType = FileSystemEntity.typeSync(
        child.path,
        followLinks: false,
      );
      if (childType == FileSystemEntityType.link) {
        throw ShipException(
          'refusing symbolic link `${child.path}` when packing native debug '
          'symbols',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (childType != FileSystemEntityType.file) {
        continue;
      }
      final base = p.basename(child.path);
      if (!base.endsWith('.so')) {
        continue;
      }
      final file = File(child.path);
      final stat = file.statSync();
      entries.add((
        name: '$abi/$base',
        file: file,
        lastModified: stat.modified.toUtc(),
      ));
    }
  }

  if (entries.isEmpty) {
    final supported = (androidSupportedAbis.toList()..sort()).join(', ');
    throw ShipException(
      'no `.so` files found under ABI subdirectories ($supported) of '
      '`${nativeLibsDir.path}`',
      exitCode: ExitCode.invalidFile,
    );
  }

  try {
    ZipWriter.writeStreamedFiles(outZip, entries);
  } on ZipException catch (error) {
    throw ShipException(
      'failed to write native debug symbols ZIP `${outZip.path}`: '
      '${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  } on FileSystemException catch (error) {
    throw ShipException(
      'failed to write native debug symbols ZIP `${outZip.path}`: '
      '${error.osError?.message ?? error.message}',
    );
  }
  return outZip;
}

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

/// Verifies that [artifactPath] exists, is non-empty, is a valid ZIP archive
/// via [ZipReader], and contains the expected Android manifest entry
/// (`base/manifest/AndroidManifest.xml` for `.aab`, `AndroidManifest.xml` for
/// `.apk`).
///
/// When [verifySignature] is `true`, also calls [verifyAndroidSignature].
Future<void> verifyAndroidArtifact(
  VerbContext context,
  String artifactPath, {
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  ShipHost? host,
}) async {
  if (context.isInterrupted) {
    throw const ShipException('interrupted before verifying Android artifact');
  }
  final resolvedPath = resolveAgainstRoot(
    context,
    artifactPath,
    label: 'Android artifact path',
  );
  final file = File(resolvedPath);
  if (!file.existsSync() || !FileSystemEntity.isFileSync(resolvedPath)) {
    throw ShipException(
      'Android artifact `$artifactPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (file.lengthSync() == 0) {
    throw ShipException(
      'Android artifact `$artifactPath` is empty',
      exitCode: ExitCode.invalidFile,
    );
  }

  final ext = p.extension(resolvedPath).toLowerCase();
  final requiredManifest = switch (ext) {
    '.aab' => 'base/manifest/AndroidManifest.xml',
    '.apk' => 'AndroidManifest.xml',
    _ => throw ShipException(
      'unsupported Android artifact `$artifactPath`: expected `.aab` or `.apk`',
      exitCode: ExitCode.invalidFile,
    ),
  };

  final ZipReader reader;
  try {
    reader = ZipReader.fromFile(file);
  } on ZipException catch (error) {
    throw ShipException(
      'Android artifact `$artifactPath` is not a valid ZIP archive: '
      '${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  } on FileSystemException catch (error) {
    throw ShipException(
      'cannot read Android artifact `$artifactPath`: '
      '${error.osError?.message ?? error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }

  if (!reader.containsEntry(requiredManifest)) {
    throw ShipException(
      'Android artifact `$artifactPath` is missing required '
      '`$requiredManifest` entry',
      exitCode: ExitCode.invalidFile,
    );
  }
  try {
    reader.readEntry(requiredManifest);
  } on ZipException catch (error) {
    throw ShipException(
      'Android artifact `$artifactPath` has corrupt `$requiredManifest`: '
      '${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }

  if (verifySignature) {
    await verifyAndroidSignature(
      context,
      resolvedPath,
      fallbackToJarsigner: fallbackToJarsigner,
      host: host,
    );
  }
}

String? _resolveFlavor(String? flavor) =>
    flavor == null ? null : validateAndroidFlavor(flavor);

Directory _resolveProjectDir(VerbContext context, String projectDir) {
  final Directory dir;
  try {
    dir = Directory(p.normalize(context.directory(projectDir).path));
  } on Object catch (error) {
    throw ShipException(
      'invalid Android project directory `$projectDir`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (!dir.existsSync()) {
    throw ShipException(
      'Android project directory `$projectDir` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return dir;
}

Future<AppVersion?> _resolveVersionIfNeeded(
  VerbContext context, {
  required String projectDir,
  required AppVersion? version,
  required BuildNumberSource? buildNumber,
  required ShipHost host,
}) async {
  if (version != null) {
    return version;
  }
  if (buildNumber != null) {
    return resolveAppVersion(
      context,
      directory: projectDir,
      buildNumber: buildNumber,
      host: host,
    );
  }
  return null;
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

void _validateFlutterBuildFlags({
  required bool obfuscate,
  required String? splitDebugInfo,
  required Map<String, String> dartDefines,
  required List<String> dartDefineFromFile,
  required String? target,
}) {
  if (obfuscate && (splitDebugInfo == null || splitDebugInfo.trim().isEmpty)) {
    throw const ShipException(
      '`obfuscate: true` requires a non-empty `splitDebugInfo` directory path',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (splitDebugInfo != null &&
      (splitDebugInfo.trim().isEmpty ||
          splitDebugInfo.contains('\n') ||
          splitDebugInfo.contains('\r') ||
          splitDebugInfo.contains('\x00'))) {
    throw const ShipException(
      '`splitDebugInfo` must be a non-empty single-line path',
      exitCode: ExitCode.invalidFile,
    );
  }
  for (final MapEntry(:key, :value) in dartDefines.entries) {
    if (key.trim().isEmpty ||
        key.contains('=') ||
        key.contains('\n') ||
        key.contains('\r') ||
        key.contains('\x00')) {
      throw ShipException(
        'invalid `--dart-define` key `$key`: must be non-empty and contain no '
        '`=` or control characters',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (value.contains('\n') ||
        value.contains('\r') ||
        value.contains('\x00')) {
      throw ShipException(
        'invalid `--dart-define` value for `$key`: must not contain line '
        'breaks or NUL bytes',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  for (final file in dartDefineFromFile) {
    if (file.trim().isEmpty ||
        file.contains('\n') ||
        file.contains('\r') ||
        file.contains('\x00')) {
      throw const ShipException(
        'every `dartDefineFromFile` entry must be a non-empty single-line path',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  if (target != null &&
      (target.trim().isEmpty ||
          target.trim().startsWith('-') ||
          target.contains('\n') ||
          target.contains('\r') ||
          target.contains('\x00'))) {
    throw const ShipException(
      '`target` must be a non-empty single-line path',
      exitCode: ExitCode.invalidFile,
    );
  }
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

List<String> _buildFlutterArgv({
  required String subcommand,
  required AppVersion? version,
  required String? flavor,
  required bool obfuscate,
  required String? splitDebugInfo,
  required Map<String, String> dartDefines,
  required List<String> dartDefineFromFile,
  required String? target,
  required bool splitPerAbi,
  required List<String> extraArgs,
}) {
  final sortedDefineKeys = dartDefines.keys.toList()..sort();
  return <String>[
    'flutter',
    'build',
    subcommand,
    '--release',
    if (splitPerAbi) '--split-per-abi',
    if (version != null) ...[
      '--build-name',
      version.androidVersionName,
      '--build-number',
      '${version.androidVersionCode}',
    ],
    if (flavor != null) ...['--flavor', flavor],
    if (obfuscate) '--obfuscate',
    if (splitDebugInfo != null) '--split-debug-info=$splitDebugInfo',
    for (final key in sortedDefineKeys)
      '--dart-define=$key=${dartDefines[key]}',
    for (final file in dartDefineFromFile)
      '--dart-define-from-file=${file.trim()}',
    if (target != null) ...['--target', target],
    ...extraArgs,
  ];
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

File _locateBundleArtifact(
  VerbContext context, {
  required Directory projectDir,
  required Directory? gradleDir,
  required String? flavor,
  required String? outputPath,
}) {
  if (outputPath != null) {
    final resolved = resolveAgainstRoot(
      context,
      outputPath,
      label: 'outputPath',
    );
    final file = File(resolved);
    if (!file.existsSync()) {
      throw ShipException(
        'expected Android App Bundle not found at `$outputPath`',
      );
    }
    return file;
  }

  final variantDirs = <String>[
    if (flavor == null)
      'release'
    else ...{
      '${flavor}Release',
      '${flavor.toLowerCase()}Release',
    },
  ];
  final fileNames = <String>[
    if (flavor == null)
      'app-release.aab'
    else ...{
      'app-$flavor-release.aab',
      'app-${flavor.toLowerCase()}-release.aab',
    },
  ];

  final candidateDirs = <Directory>[
    if (gradleDir != null)
      for (final variantDir in variantDirs)
        Directory(
          p.join(
            gradleDir.path,
            'app',
            'build',
            'outputs',
            'bundle',
            variantDir,
          ),
        ),
    for (final variantDir in variantDirs)
      Directory(
        p.join(
          projectDir.path,
          'build',
          'app',
          'outputs',
          'bundle',
          variantDir,
        ),
      ),
  ];

  for (final dir in candidateDirs) {
    for (final fileName in fileNames) {
      final canonical = File(p.join(dir.path, fileName));
      if (canonical.existsSync()) {
        return canonical;
      }
    }
  }
  final lowerFlavorPrefix = flavor == null
      ? null
      : 'app-${flavor.toLowerCase()}-';
  for (final dir in candidateDirs) {
    if (!dir.existsSync()) {
      continue;
    }
    final found =
        dir
            .listSync(followLinks: false)
            .whereType<File>()
            .where((f) => p.extension(f.path).toLowerCase() == '.aab')
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    if (found.isEmpty) {
      continue;
    }
    if (lowerFlavorPrefix != null) {
      final matchingFlavor = found.where(
        (f) => p.basename(f.path).toLowerCase().startsWith(lowerFlavorPrefix),
      );
      if (matchingFlavor.isNotEmpty) {
        return matchingFlavor.first;
      }
    }
    return found.first;
  }

  final expected = File(p.join(candidateDirs.first.path, fileNames.first));
  throw ShipException(
    'Android App Bundle not found after build (expected `${expected.path}`)',
  );
}

List<File> _locateApkArtifacts(
  VerbContext context, {
  required Directory projectDir,
  required String? flavor,
  required bool splitPerAbi,
  required String? outputPath,
}) {
  if (outputPath != null) {
    final resolved = resolveAgainstRoot(
      context,
      outputPath,
      label: 'outputPath',
    );
    final file = File(resolved);
    if (!file.existsSync()) {
      throw ShipException('expected Android APK not found at `$outputPath`');
    }
    return [file];
  }

  final apkDir = Directory(
    p.join(projectDir.path, 'build', 'app', 'outputs', 'flutter-apk'),
  );
  final canonicalNames = <String>[
    if (flavor == null)
      'app-release.apk'
    else ...{
      'app-$flavor-release.apk',
      'app-${flavor.toLowerCase()}-release.apk',
    },
  ];
  final primaryCanonical = File(p.join(apkDir.path, canonicalNames.first));
  final lowerFlavorPrefix = flavor == null
      ? null
      : 'app-${flavor.toLowerCase()}-';
  final universalLower = flavor == null
      ? 'app-release.apk'
      : 'app-${flavor.toLowerCase()}-release.apk';

  if (!splitPerAbi) {
    for (final name in canonicalNames) {
      final candidate = File(p.join(apkDir.path, name));
      if (candidate.existsSync()) {
        return [candidate];
      }
    }
    if (apkDir.existsSync()) {
      final releaseApks =
          apkDir
              .listSync(followLinks: false)
              .whereType<File>()
              .where(
                (f) =>
                    p.basename(f.path).toLowerCase().endsWith('-release.apk'),
              )
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      if (lowerFlavorPrefix != null) {
        final flavorMatches = releaseApks
            .where(
              (f) => p
                  .basename(f.path)
                  .toLowerCase()
                  .startsWith(lowerFlavorPrefix),
            )
            .toList();
        final exactMatch = flavorMatches.where(
          (f) => p.basename(f.path).toLowerCase() == universalLower,
        );
        if (exactMatch.isNotEmpty) {
          return [exactMatch.first];
        }
        final nonSplitMatches = flavorMatches.where(
          (f) => !_hasAbiSegment(p.basename(f.path).toLowerCase()),
        );
        if (nonSplitMatches.isNotEmpty) {
          return [nonSplitMatches.first];
        }
        if (flavorMatches.isNotEmpty) {
          return [flavorMatches.first];
        }
      } else {
        final exactMatch = releaseApks.where(
          (f) => p.basename(f.path).toLowerCase() == 'app-release.apk',
        );
        if (exactMatch.isNotEmpty) {
          return [exactMatch.first];
        }
        final customMatches = releaseApks.where((f) {
          final base = p.basename(f.path).toLowerCase();
          return !base.startsWith('app-') && !_hasAbiSegment(base);
        });
        if (customMatches.isNotEmpty) {
          return [customMatches.first];
        }
      }
    }
    throw ShipException(
      'Android APK not found after build (expected '
      '`${primaryCanonical.path}`)',
    );
  }

  if (apkDir.existsSync()) {
    final allRelease =
        apkDir
            .listSync(followLinks: false)
            .whereType<File>()
            .where(
              (f) => p.basename(f.path).toLowerCase().endsWith('-release.apk'),
            )
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    if (lowerFlavorPrefix != null) {
      // Flutter's CopyFlutterApksTask.apkFileName writes
      // `app[-<abi>][-<flavor in lower case>]-<mode>.apk`: the ABI comes
      // before the flavor.
      // https://github.com/flutter/flutter/blob/stable/packages/flutter_tools/gradle/src/main/kotlin/tasks/CopyFlutterApksTask.kt
      final flavorSplitMatches = allRelease.where((f) {
        final base = p.basename(f.path).toLowerCase();
        return androidSupportedAbis.any(
          (abi) => base == 'app-$abi-${flavor!.toLowerCase()}-release.apk',
        );
      }).toList();
      if (flavorSplitMatches.isNotEmpty) {
        return flavorSplitMatches;
      }
    } else {
      final standardSplitMatches = allRelease.where((f) {
        final base = p.basename(f.path).toLowerCase();
        return base != 'app-release.apk' &&
            androidSupportedAbis.any((abi) => base == 'app-$abi-release.apk');
      }).toList();
      if (standardSplitMatches.isNotEmpty) {
        return standardSplitMatches;
      }
      final customSplitMatches = allRelease.where((f) {
        final base = p.basename(f.path).toLowerCase();
        return base != 'app-release.apk' &&
            !base.startsWith('app-') &&
            _hasAbiSegment(base);
      }).toList();
      if (customSplitMatches.isNotEmpty) {
        return customSplitMatches;
      }
    }
  }

  throw ShipException(
    'no split-per-ABI release APKs found after build in `${apkDir.path}`',
  );
}

bool _hasAbiSegment(String lowerFileName) =>
    androidSupportedAbis.any((abi) => lowerFileName.contains('-$abi-'));

String _capitalize(String value) =>
    value.isEmpty ? value : value[0].toUpperCase() + value.substring(1);
