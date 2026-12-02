/// Android App Bundle (`.aab`) and APK build helpers/verbs, Google Play
/// native debug symbols packaging, and ZIP/signature artifact verification.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'android_config.dart';
import 'android_signing.dart';
import 'platform.dart';
import 'secret.dart';
import 'version.dart';
import 'zip.dart';

/// Standard Android NDK ABI directory names recognized by Google Play Console
/// when uploading native debug symbols.
const androidSupportedAbis = <String>{
  'arm64-v8a',
  'armeabi-v7a',
  'x86_64',
  'x86',
};

/// Environment variable set alongside `ORG_GRADLE_PROJECT_keyPropertiesPath`
/// when a scratch `key.properties` file is generated for a build.
const androidKeyPropertiesPathEnvVar = 'ANDROID_KEY_PROPERTIES_PATH';

/// Gradle project-property environment variable automatically read by Gradle
/// as `-PkeyPropertiesPath=<path>`.
const gradleKeyPropertiesProjectEnvVar = 'ORG_GRADLE_PROJECT_keyPropertiesPath';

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
  String? dartDefineFromFile,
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
  if (context.isInterrupted) {
    throw const ShipException('interrupted before Android bundle build');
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

  if (useGradle) {
    if (obfuscate ||
        splitDebugInfo != null ||
        dartDefines.isNotEmpty ||
        dartDefineFromFile != null ||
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

  Future<AndroidBuildResult> runBuild(AndroidSigningSession? session) async {
    final childEnv = _buildChildEnv(session);
    final String runDir;
    final List<String> argv;

    if (useGradle) {
      runDir = _resolveGradleWorkingDir(projectDir, effectiveHost);
      final gradleExecutable = effectiveHost.isWindows
          ? r'.\gradlew.bat'
          : './gradlew';
      final taskName = effectiveFlavor == null
          ? 'bundleRelease'
          : 'bundle${_capitalize(effectiveFlavor)}Release';
      argv = <String>[
        gradleExecutable,
        taskName,
        if (validatedVersion != null) ...[
          '-PversionName=${validatedVersion.androidVersionName}',
          '-PversionCode=${validatedVersion.androidVersionCode}',
        ],
        if (session?.keyPropertiesFile case final keyProps?)
          '-PkeyPropertiesPath=${keyProps.path}',
        ...extraArgs,
      ];
    } else {
      runDir = projectDir.path;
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
      requireExisting: verifyArtifact,
    );

    if (verifyArtifact) {
      await verifyAndroidArtifact(
        context,
        artifact.path,
        verifySignature: verifySignature,
        fallbackToJarsigner: fallbackToJarsigner,
      );
    }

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
  String? dartDefineFromFile,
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
  String? dartDefineFromFile,
  String? target,
  bool verifyKeystore = true,
  bool verifyArtifact = true,
  bool verifySignature = false,
  bool fallbackToJarsigner = false,
  String? outputPath,
  List<String> extraArgs = const [],
  ShipHost? host,
}) async {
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
      requireExisting: verifyArtifact,
    );

    if (verifyArtifact) {
      for (final apk in artifacts) {
        await verifyAndroidArtifact(
          context,
          apk.path,
          verifySignature: verifySignature,
          fallbackToJarsigner: fallbackToJarsigner,
        );
      }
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
  String? dartDefineFromFile,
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
  final canonicalOut = _canonicalOrNearestAncestor(outZip.path);
  if (p.equals(canonicalOut, canonicalRoot) ||
      p.isWithin(canonicalRoot, canonicalOut)) {
    throw ShipException(
      'output native debug symbols ZIP `${outZip.path}` must not be inside '
      'source directory `${nativeLibsDir.path}`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final entries = <ZipEntry>[];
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
      entries.add(
        ZipEntry(
          name: '$abi/$base',
          bytes: file.readAsBytesSync(),
          lastModified: stat.modified.toUtc(),
        ),
      );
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
    ZipWriter.writeFile(outZip, entries);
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
}) async {
  if (context.isInterrupted) {
    throw const ShipException('interrupted before verifying Android artifact');
  }
  final trimmed = artifactPath.trim();
  if (trimmed.isEmpty) {
    throw const ShipException(
      'Android artifact path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  final resolvedPath = p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(context.root, trimmed));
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
    );
  }
}

String? _resolveFlavor(String? flavor) =>
    flavor == null ? null : validateAndroidFlavor(flavor);

Directory _resolveProjectDir(VerbContext context, String projectDir) {
  try {
    return Directory(p.normalize(context.directory(projectDir).path));
  } on Object catch (error) {
    throw ShipException(
      'invalid Android project directory `$projectDir`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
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
  required String? dartDefineFromFile,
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
    if (value.contains('\x00')) {
      throw ShipException(
        'invalid `--dart-define` value for `$key`: must not contain NUL bytes',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  if (dartDefineFromFile != null &&
      (dartDefineFromFile.trim().isEmpty ||
          dartDefineFromFile.contains('\n') ||
          dartDefineFromFile.contains('\r') ||
          dartDefineFromFile.contains('\x00'))) {
    throw const ShipException(
      '`dartDefineFromFile` must be a non-empty single-line path',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (target != null &&
      (target.trim().isEmpty ||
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
  required String? dartDefineFromFile,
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
    if (dartDefineFromFile != null)
      '--dart-define-from-file=$dartDefineFromFile',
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
  required bool requireExisting,
}) {
  if (outputPath != null) {
    final resolved = p.isAbsolute(outputPath)
        ? p.normalize(outputPath)
        : p.normalize(p.join(context.root, outputPath));
    final file = File(resolved);
    if (requireExisting && !file.existsSync()) {
      throw ShipException(
        'expected Android App Bundle not found at `$outputPath`',
      );
    }
    return file;
  }

  final variantDir = flavor == null ? 'release' : '${flavor}Release';
  final fileName = flavor == null
      ? 'app-release.aab'
      : 'app-${flavor.toLowerCase()}-release.aab';

  final candidateDirs = <Directory>[
    if (gradleDir != null)
      Directory(
        p.join(gradleDir.path, 'app', 'build', 'outputs', 'bundle', variantDir),
      ),
    Directory(
      p.join(projectDir.path, 'build', 'app', 'outputs', 'bundle', variantDir),
    ),
  ];

  for (final dir in candidateDirs) {
    final canonical = File(p.join(dir.path, fileName));
    if (canonical.existsSync()) {
      return canonical;
    }
  }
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
    if (found.isNotEmpty) {
      return found.first;
    }
  }

  final expected = File(p.join(candidateDirs.first.path, fileName));
  if (requireExisting) {
    throw ShipException(
      'Android App Bundle not found after build (expected `${expected.path}`)',
    );
  }
  return expected;
}

List<File> _locateApkArtifacts(
  VerbContext context, {
  required Directory projectDir,
  required String? flavor,
  required bool splitPerAbi,
  required String? outputPath,
  required bool requireExisting,
}) {
  if (outputPath != null) {
    final resolved = p.isAbsolute(outputPath)
        ? p.normalize(outputPath)
        : p.normalize(p.join(context.root, outputPath));
    final file = File(resolved);
    if (requireExisting && !file.existsSync()) {
      throw ShipException('expected Android APK not found at `$outputPath`');
    }
    return [file];
  }

  final apkDir = Directory(
    p.join(projectDir.path, 'build', 'app', 'outputs', 'flutter-apk'),
  );
  final flavorPrefix = flavor == null ? 'app-' : 'app-${flavor.toLowerCase()}-';
  final canonical = File(p.join(apkDir.path, '${flavorPrefix}release.apk'));

  if (!splitPerAbi) {
    if (canonical.existsSync()) {
      return [canonical];
    }
    if (apkDir.existsSync()) {
      final matches =
          apkDir
              .listSync(followLinks: false)
              .whereType<File>()
              .where(
                (f) =>
                    p.basename(f.path).toLowerCase().endsWith('-release.apk'),
              )
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      if (matches.isNotEmpty) {
        return [matches.first];
      }
    }
    if (requireExisting) {
      throw ShipException(
        'Android APK not found after build (expected `${canonical.path}`)',
      );
    }
    return [canonical];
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
    final flavorMatches = allRelease
        .where(
          (f) => p.basename(f.path).toLowerCase().startsWith(flavorPrefix),
        )
        .toList();
    if (flavorMatches.isNotEmpty) {
      return flavorMatches;
    }
    if (allRelease.isNotEmpty) {
      return allRelease;
    }
  }

  if (requireExisting) {
    throw ShipException(
      'no split-per-ABI release APKs found after build in `${apkDir.path}`',
    );
  }
  return [canonical];
}

String _capitalize(String value) =>
    value.isEmpty ? value : value[0].toUpperCase() + value.substring(1);

String _canonicalOrNearestAncestor(String path) {
  var probe = p.normalize(path);
  final tail = <String>[];
  while (true) {
    try {
      final resolved = FileSystemEntity.isDirectorySync(probe)
          ? Directory(probe).resolveSymbolicLinksSync()
          : File(probe).resolveSymbolicLinksSync();
      return tail.isEmpty
          ? resolved
          : p.normalize(p.joinAll([resolved, ...tail.reversed]));
    } on FileSystemException {
      final parent = p.dirname(probe);
      if (parent == probe) {
        return p.canonicalize(path);
      }
      tail.add(p.basename(probe));
      probe = parent;
    }
  }
}
