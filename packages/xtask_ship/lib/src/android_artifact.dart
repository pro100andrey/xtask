/// What a finished Android build left behind: finding the APK and AAB files,
/// checking the archive and its signature, and packing native debug symbols.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'common/errors.dart';
import 'common/paths.dart';
import 'common/process.dart';
import 'platform.dart';
import 'zip.dart';

/// Standard Android NDK ABI directory names recognized by Google Play Console
/// when uploading native debug symbols.
const androidSupportedAbis = <String>{
  'arm64-v8a',
  'armeabi-v7a',
  'x86_64',
  'x86',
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

/// Verifies the cryptographic signature of an Android `.apk` or `.aab`
/// artifact.
///
/// Uses `apksigner verify` for `.apk` files (with an optional fallback to
/// `jarsigner -verify -strict` when [fallbackToJarsigner] is `true` and
/// `apksigner` is missing) and `jarsigner -verify -strict` for `.aab` files.
/// `apksigner` is looked up on `PATH` first, then in the highest
/// `build-tools/<version>` under `ANDROID_HOME` and `ANDROID_SDK_ROOT`.
/// Preserves [ExitCode.missingTool] (`3`) when the required tool is absent.
Future<void> verifyAndroidSignature(
  VerbContext context,
  String artifactPath, {
  bool fallbackToJarsigner = false,
  ShipHost? host,
}) async {
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted before verifying Android artifact signature',
    );
  }
  final resolvedPath = resolveAgainstRoot(
    context,
    artifactPath,
    label: 'Android artifact path',
  );
  final file = File(resolvedPath);
  if (!file.existsSync()) {
    throw ShipException(
      'Android artifact `$artifactPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }

  final ext = p.extension(resolvedPath).toLowerCase();
  if (ext == '.apk') {
    var apksigner = 'apksigner';
    try {
      apksigner = ensureToolAvailable(
        context,
        'apksigner',
        workingDirectory: context.root,
        installHint:
            'install Android SDK Build-Tools or pass '
            '`fallbackToJarsigner: true` to fall back to `jarsigner`',
      );
    } on ShipException catch (error) {
      if (error.exitCode != ExitCode.missingTool) {
        rethrow;
      }
      // Build-tools is rarely on PATH, but the SDK that holds it is usually
      // named by an environment variable.
      final inSdk = findApksignerInAndroidSdk(
        host ?? ShipHost.current(),
        env: context.env,
      );
      if (inSdk != null) {
        apksigner = inSdk;
      } else if (fallbackToJarsigner) {
        await _verifyWithJarsigner(context, artifactPath, resolvedPath);
        return;
      } else {
        rethrow;
      }
    }
    final result = await context.capture([
      apksigner,
      'verify',
      resolvedPath,
    ], workingDirectory: context.root);
    if (context.isInterrupted) {
      throw const ShipException('interrupted while verifying APK signature');
    }
    if (result.exitCode == ExitCode.success) {
      return;
    }
    if (result.exitCode == ExitCode.missingTool) {
      if (!fallbackToJarsigner) {
        throw const ShipException(
          '`apksigner` was not found on PATH or in the Android SDK '
          'build-tools; install Android SDK Build-Tools or pass '
          '`fallbackToJarsigner: true` to fall back to `jarsigner`',
          exitCode: ExitCode.missingTool,
        );
      }
      await _verifyWithJarsigner(context, artifactPath, resolvedPath);
      return;
    }
    final detail = summarizeProcessOutput(result);
    throw ShipException(
      'APK signature verification failed for `$artifactPath` '
      '(`apksigner verify` exit ${result.exitCode})'
      '${detail.isEmpty ? '' : ': $detail'}',
    );
  }

  if (ext == '.aab') {
    await _verifyWithJarsigner(context, artifactPath, resolvedPath);
    return;
  }

  throw ShipException(
    'unsupported Android artifact `$artifactPath`: expected `.aab` or `.apk`',
    exitCode: ExitCode.invalidFile,
  );
}

Future<void> _verifyWithJarsigner(
  VerbContext context,
  String displayPath,
  String resolvedPath,
) async {
  ensureToolAvailable(
    context,
    'jarsigner',
    workingDirectory: context.root,
    installHint: 'install a JDK to verify Android signatures',
  );
  final result = await context.capture([
    'jarsigner',
    '-J-Duser.language=en',
    '-J-Duser.country=US',
    '-verify',
    '-strict',
    resolvedPath,
  ], workingDirectory: context.root);
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted while verifying Android artifact signature',
    );
  }
  if (result.exitCode == ExitCode.missingTool) {
    throw const ShipException(
      '`jarsigner` was not found on PATH; install a JDK to verify Android '
      'signatures',
      exitCode: ExitCode.missingTool,
    );
  }

  final stdoutLower = result.stdout.toLowerCase();
  final combinedLower = '${result.stdout}\n${result.stderr}'.toLowerCase();
  final hasVerified = stdoutLower.contains('jar verified');
  final isUnsigned = combinedLower.contains('jar is unsigned');

  // `jarsigner -verify -strict` exits with a bit mask (OpenJDK 17 and 21,
  // src/jdk.jartool/share/classes/sun/security/tools/jarsigner/Main.java,
  // end of `run`): 4 is any of a disabled algorithm, an invalid certificate
  // chain, an expired or not yet valid certificate, or a self-signed signer
  // (which a real upload keystore is); 8 is a key-usage problem; 16 is
  // unsigned entries; 32 is an alias mismatch; 64 is an invalid TSA chain.
  // Bit 2 is never set, and 1 is any other error. 4 covers expiry as well as
  // self-signing, so the message of the `Error:` section tells them apart:
  // "jar verified, with signer errors." and, for an expired or not yet valid
  // certificate, "... signer certificate has expired." / "... is not yet
  // valid." (Resources.java). A signature made with a disabled algorithm
  // prints "The jar will be treated as unsigned ..." and no "jar verified".
  // Legacy algorithms are warnings without an exit bit, worded "... is
  // considered a security risk. ... will be disabled in a future update."
  const warningBits = 4 | 8;
  if (result.exitCode & ~warningBits == 0 && hasVerified && !isUnsigned) {
    const disallowedWarnings = <String>[
      'has expired',
      'not yet valid',
      'treated as unsigned',
      'considered a security risk',
    ];
    if (!disallowedWarnings.any(combinedLower.contains)) {
      return;
    }
  }

  final detail = summarizeProcessOutput(result);
  throw ShipException(
    'Android signature verification failed for `$displayPath` '
    '(`jarsigner -verify -strict` exit ${result.exitCode})'
    '${detail.isEmpty ? '' : ': $detail'}',
  );
}

/// Finds `apksigner` in the highest `build-tools/<version>` directory that has
/// it, under `ANDROID_HOME` and then `ANDROID_SDK_ROOT`; `null` when there is
/// none.
String? findApksignerInAndroidSdk(ShipHost host, {Map<String, String>? env}) {
  final fileName = host.isWindows ? 'apksigner.bat' : 'apksigner';
  for (final variable in const ['ANDROID_HOME', 'ANDROID_SDK_ROOT']) {
    final sdk = host.envValue(variable, env: env);
    if (sdk == null || sdk.trim().isEmpty) {
      continue;
    }
    final buildTools = Directory(p.join(sdk, 'build-tools'));
    if (!buildTools.existsSync()) {
      continue;
    }
    final versions = <(List<int>, Directory)>[];
    final List<FileSystemEntity> listing;
    try {
      listing = buildTools.listSync();
    } on FileSystemException {
      continue;
    }
    for (final entry in listing.whereType<Directory>()) {
      final parts = p.basename(entry.path).split('.');
      final numbers = parts.map(int.tryParse).toList();
      if (numbers.contains(null)) {
        continue;
      }
      versions.add((numbers.cast<int>(), entry));
    }
    versions.sort((a, b) {
      for (var i = 0; i < a.$1.length && i < b.$1.length; i++) {
        final byPart = b.$1[i].compareTo(a.$1[i]);
        if (byPart != 0) {
          return byPart;
        }
      }
      return b.$1.length.compareTo(a.$1.length);
    });
    for (final (_, dir) in versions) {
      final candidate = File(p.join(dir.path, fileName));
      if (candidate.existsSync()) {
        return candidate.path;
      }
    }
  }
  return null;
}

/// [found] under the name its directory lists it by. A disk that ignores case
/// (macOS, Windows) says `app-prodFree-release.aab` exists when the file is
/// `app-prodfree-release.aab`, and the name answered goes into logs and
/// release assets.
File asNamedOnDisk(File found) {
  final asked = p.basename(found.path);
  final names = found.parent
      .listSync(followLinks: false)
      .map((e) => p.basename(e.path))
      .toList();
  if (!names.contains(asked)) {
    for (final name in names) {
      if (name.toLowerCase() == asked.toLowerCase()) {
        return File(p.join(found.parent.path, name));
      }
    }
  }
  return found;
}

/// The `.aab` a bundle build left, or [outputPath] when the caller names it.
File locateBundleArtifact(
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
        return asNamedOnDisk(canonical);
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

/// The APK(s) an APK build left, or [outputPath] when the caller names it.
List<File> locateApkArtifacts(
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
        return [asNamedOnDisk(candidate)];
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
