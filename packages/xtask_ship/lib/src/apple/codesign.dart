/// Inside-out code signing of a macOS bundle, over its Mach-O binaries.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/platform.dart';
import '../common/process.dart';
import 'common.dart';
import 'plist.dart';
import 'verify.dart';

const _entitlementPreservingBundleExtensions = <String>{
  '.appex',
  '.xpc',
  '.app',
};

const _otherCodeBundleExtensions = <String>{
  '.appex',
  '.xpc',
  '.app',
  '.plugin',
};

/// 4-byte big-endian magic headers identifying Mach-O and Universal (Fat)
/// binaries on Apple platforms.
const _machOMagicNumbers = <int>{
  0xFEEDFACE, // MH_MAGIC (32-bit big-endian)
  0xCEFAEDFE, // MH_CIGAM (32-bit little-endian)
  0xFEEDFACF, // MH_MAGIC_64 (64-bit big-endian)
  0xCFFAEDFE, // MH_CIGAM_64 (64-bit little-endian)
  0xCAFEBABE, // FAT_MAGIC (Universal big-endian)
  0xBEBAFECA, // FAT_CIGAM (Universal little-endian)
  0xCAFEBABF, // FAT_MAGIC_64 (Universal 64-bit big-endian)
  0xBFBAFECA, // FAT_CIGAM_64 (Universal 64-bit little-endian)
};

/// Signs a macOS `.app` bundle inside-out (deepest nested Mach-O
/// binaries, framework versions, and sub-bundles first, outer `.app` bundle
/// last) without ever passing `--deep`.
///
/// Walks [appBundle] with `followLinks: false`:
/// - detects standalone Mach-O and Universal binaries by inspecting their
///   4-byte magic header (ignoring shell scripts, `.pak`, `.DS_Store`, and
///   non-Mach-O resource files);
/// - resolves each bundle's main executable from `Info.plist`
///   (`CFBundleExecutable`, falling back to the bundle stem) so it is signed
///   with its owning bundle rather than separately;
/// - signs non-symlink framework version directories (`Versions/A`, etc.)
///   before signing their enclosing `.framework` wrapper;
/// - skips resource-only `*.bundle` directories that contain neither a
///   `CFBundleExecutable` nor a Mach-O binary;
/// - applies explicit [nestedEntitlements] overrides (keyed by relative POSIX
///   path inside [appBundle] or basename) and passes
///   `--preserve-metadata=entitlements` when re-signing nested `.appex`,
///   `.xpc`, and `.app` bundles without an explicit override;
/// - finally signs [appBundle] itself with `--force --timestamp` (plus
///   `--options runtime` when [hardenedRuntime] is `true`, and optional
///   `--keychain`), using `--entitlements` for [entitlementsPath] or
///   `--preserve-metadata=entitlements` when none is given.
Future<void> codesignInsideOut(
  VerbContext context,
  Directory appBundle, {
  required String identity,
  String? keychainPath,
  String? entitlementsPath,
  Map<String, String> nestedEntitlements = const {},
  bool hardenedRuntime = true,
  ShipHost? host,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isMacOS) {
    throw ShipException(
      'macOS codesigning requires macOS '
      '(current host: ${effectiveHost.operatingSystem})',
      exitCode: ExitCode.invalidFile,
    );
  }
  final trimmedIdentity = identity.trim();
  if (trimmedIdentity.isEmpty) {
    throw const ShipException(
      'codesign identity must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (!appBundle.existsSync()) {
    throw ShipException(
      'macOS app bundle `${appBundle.path}` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  final trimmedEntitlements = nonEmptyOrNull(entitlementsPath);
  if (trimmedEntitlements != null && !File(trimmedEntitlements).existsSync()) {
    throw ShipException(
      'entitlements file `$trimmedEntitlements` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  final normalizedNestedEntitlements = <String, String>{};
  for (final MapEntry(:key, :value) in nestedEntitlements.entries) {
    final normalizedKey = nonEmptyOrNull(key)?.replaceAll(r'\', '/');
    if (normalizedKey == null) {
      throw const ShipException(
        'nestedEntitlements key must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final trimmedPath = nonEmptyOrNull(value);
    if (trimmedPath == null || !File(trimmedPath).existsSync()) {
      throw ShipException(
        'nested entitlements file `$value` for `$key` does not exist',
        exitCode: ExitCode.invalidFile,
      );
    }
    normalizedNestedEntitlements[normalizedKey] = trimmedPath;
  }
  final trimmedKeychain = nonEmptyOrNull(keychainPath);

  ensureToolAvailable(
    context,
    'codesign',
    installHint: 'requires macOS `codesign` CLI',
  );

  final nestedTargets = _collectNestedSignTargets(appBundle);

  Future<void> signPath(
    String targetPath, {
    String? entitlements,
    bool preserveEntitlements = false,
  }) async {
    if (context.isInterrupted) {
      throw const ShipException('interrupted during codesign');
    }
    final argv = <String>[
      'codesign',
      '--force',
      '--sign',
      trimmedIdentity,
      '--timestamp',
      if (hardenedRuntime) ...['--options', 'runtime'],
      if (entitlements != null) ...[
        '--entitlements',
        entitlements,
      ] else if (preserveEntitlements)
        '--preserve-metadata=entitlements',
      if (trimmedKeychain != null) ...['--keychain', trimmedKeychain],
      targetPath,
    ];
    final result = await context.capture(argv);
    if (context.isInterrupted) {
      throw const ShipException('interrupted during codesign');
    }
    if (result.exitCode == ExitCode.missingTool) {
      throw const ShipException(
        'macOS `codesign` CLI not found on PATH',
        exitCode: ExitCode.missingTool,
      );
    }
    if (result.exitCode != ExitCode.success) {
      final detail = result.stderr.trim();
      throw ShipException(
        '`codesign` failed for `${p.basename(targetPath)}` '
        '(exit ${result.exitCode})${detail.isEmpty ? '' : ': $detail'}',
      );
    }
  }

  for (final target in nestedTargets) {
    final posixRel = p.posix.joinAll(p.split(target.relativePath));
    final overrideEntitlements =
        normalizedNestedEntitlements[posixRel] ??
        normalizedNestedEntitlements[p.basename(target.path)];
    await signPath(
      target.path,
      entitlements: overrideEntitlements,
      preserveEntitlements:
          overrideEntitlements == null && target.preserveEntitlements,
    );
  }
  await signPath(
    appBundle.path,
    entitlements: trimmedEntitlements,
    preserveEntitlements: trimmedEntitlements == null,
  );

  context.log(
    'signed ${nestedTargets.length} nested item(s) and '
    '${p.basename(appBundle.path)} inside-out',
  );
}

final class _SignTarget {
  const _SignTarget({
    required this.path,
    required this.relativePath,
    required this.depth,
    required this.isBundleDir,
    this.preserveEntitlements = false,
  });

  final String path;
  final String relativePath;
  final int depth;
  final bool isBundleDir;
  final bool preserveEntitlements;
}

List<_SignTarget> _collectNestedSignTargets(Directory appBundle) {
  final rootPath = p.normalize(appBundle.path);
  final targets = <_SignTarget>[];

  void addTarget(
    String targetPath, {
    required bool isBundleDir,
    bool preserveEntitlements = false,
  }) {
    final rel = p.relative(targetPath, from: rootPath);
    targets.add(
      _SignTarget(
        path: targetPath,
        relativePath: rel,
        depth: p.split(rel).length,
        isBundleDir: isBundleDir,
        preserveEntitlements: preserveEntitlements,
      ),
    );
  }

  void walk(Directory dir, {required String? mainExecutablePath}) {
    final children = dir.listSync(followLinks: false)
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final entity in children) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        continue;
      }
      final base = p.basename(entity.path);
      final ext = p.extension(base).toLowerCase();

      if (type == FileSystemEntityType.directory) {
        final childDir = Directory(entity.path);
        if (ext == '.framework') {
          _walkFramework(childDir, walk: walk, addTarget: addTarget);
        } else if (ext == '.bundle') {
          if (_isCodeBundle(childDir)) {
            final bundleMainExec = _resolveBundleMainExecutablePath(childDir);
            walk(childDir, mainExecutablePath: bundleMainExec);
            addTarget(childDir.path, isBundleDir: true);
          }
        } else if (_otherCodeBundleExtensions.contains(ext)) {
          final bundleMainExec = _resolveBundleMainExecutablePath(childDir);
          walk(childDir, mainExecutablePath: bundleMainExec);
          addTarget(
            childDir.path,
            isBundleDir: true,
            preserveEntitlements: _entitlementPreservingBundleExtensions
                .contains(ext),
          );
        } else {
          walk(childDir, mainExecutablePath: mainExecutablePath);
        }
      } else if (type == FileSystemEntityType.file) {
        final normalizedPath = p.normalize(entity.path);
        if (mainExecutablePath != null &&
            normalizedPath == mainExecutablePath) {
          continue;
        }
        if (_isMachOBinary(File(entity.path))) {
          addTarget(entity.path, isBundleDir: false);
        }
      }
    }
  }

  final outerMainExec = _resolveBundleMainExecutablePath(appBundle);
  walk(appBundle, mainExecutablePath: outerMainExec);

  // Deepest first; at the same depth, sign standalone files before bundles,
  // then sort lexicographically for deterministic invocation order.
  targets.sort((a, b) {
    final byDepth = b.depth.compareTo(a.depth);
    if (byDepth != 0) {
      return byDepth;
    }
    if (a.isBundleDir != b.isBundleDir) {
      return a.isBundleDir ? 1 : -1;
    }
    return a.relativePath.compareTo(b.relativePath);
  });
  return targets;
}

void _walkFramework(
  Directory frameworkDir, {
  required void Function(Directory dir, {required String? mainExecutablePath})
  walk,
  required void Function(
    String targetPath, {
    required bool isBundleDir,
    bool preserveEntitlements,
  })
  addTarget,
}) {
  final versionsPath = p.join(frameworkDir.path, 'Versions');
  final versionsType = FileSystemEntity.typeSync(
    versionsPath,
    followLinks: false,
  );
  if (versionsType == FileSystemEntityType.directory) {
    final children = frameworkDir.listSync(followLinks: false)
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final entity in children) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        continue;
      }
      if (p.normalize(entity.path) == p.normalize(versionsPath) &&
          type == FileSystemEntityType.directory) {
        final versionEntries = Directory(versionsPath).listSync(
          followLinks: false,
        )..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
        for (final versionEntity in versionEntries) {
          final vType = FileSystemEntity.typeSync(
            versionEntity.path,
            followLinks: false,
          );
          if (vType == FileSystemEntityType.directory) {
            final versionDir = Directory(versionEntity.path);
            final versionMainExec = _resolveFrameworkMainExecutablePath(
              versionDir,
              frameworkDir: frameworkDir,
            );
            walk(versionDir, mainExecutablePath: versionMainExec);
            addTarget(versionDir.path, isBundleDir: true);
          } else if (vType == FileSystemEntityType.file &&
              _isMachOBinary(File(versionEntity.path))) {
            addTarget(versionEntity.path, isBundleDir: false);
          }
        }
      } else if (type == FileSystemEntityType.directory) {
        walk(Directory(entity.path), mainExecutablePath: null);
      } else if (type == FileSystemEntityType.file &&
          _isMachOBinary(File(entity.path))) {
        addTarget(entity.path, isBundleDir: false);
      }
    }
  } else {
    final mainExec = _resolveFrameworkMainExecutablePath(
      frameworkDir,
      frameworkDir: frameworkDir,
    );
    walk(frameworkDir, mainExecutablePath: mainExec);
  }
  addTarget(frameworkDir.path, isBundleDir: true);
}

bool _isMachOBinary(File file) {
  RandomAccessFile? raf;
  try {
    raf = file.openSync();
    if (raf.lengthSync() < 4) {
      return false;
    }
    final header = Uint8List(4);
    if (raf.readIntoSync(header, 0, 4) < 4) {
      return false;
    }
    final magic =
        (header[0] << 24) | (header[1] << 16) | (header[2] << 8) | header[3];
    if (magic == 0xCAFEBABE || magic == 0xBEBAFECA) {
      // Java `.class` files share the fat magic; a fat header counts
      // architectures (a handful), a class file has a version here (45+).
      if (raf.readIntoSync(header, 0, 4) < 4) {
        return false;
      }
      final count =
          (header[0] << 24) | (header[1] << 16) | (header[2] << 8) | header[3];
      final countLittle =
          (header[3] << 24) | (header[2] << 16) | (header[1] << 8) | header[0];
      final n = magic == 0xCAFEBABE ? count : countLittle;
      return n >= 1 && n < 45;
    }
    return _machOMagicNumbers.contains(magic);
  } on FileSystemException {
    return false;
  } finally {
    raf?.closeSync();
  }
}

bool _isCodeBundle(Directory bundleDir) {
  if (_readBundleExecutableFromPlist(bundleDir) != null) {
    return true;
  }
  return _directoryContainsMachO(bundleDir);
}

bool _directoryContainsMachO(Directory dir) {
  for (final entity in dir.listSync(followLinks: false)) {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      continue;
    }
    if (type == FileSystemEntityType.file &&
        _isMachOBinary(File(entity.path))) {
      return true;
    }
    if (type == FileSystemEntityType.directory &&
        _directoryContainsMachO(Directory(entity.path))) {
      return true;
    }
  }
  return false;
}

String? _readBundleExecutableFromPlist(Directory bundleDir) {
  for (final candidate in [
    File(p.join(bundleDir.path, 'Contents', 'Info.plist')),
    File(p.join(bundleDir.path, 'Resources', 'Info.plist')),
    File(p.join(bundleDir.path, 'Info.plist')),
  ]) {
    if (!candidate.existsSync()) {
      continue;
    }
    final exec = _tryReadExecutableKey(candidate);
    if (exec != null) {
      return exec;
    }
  }
  return null;
}

String? _tryReadExecutableKey(File infoPlistFile) {
  try {
    final parsed = parsePlistBytes(infoPlistFile.readAsBytesSync());
    if (parsed is! Map<String, Object?>) {
      return null;
    }
    final exec = plistStringValue(parsed, 'CFBundleExecutable');
    if (exec == null ||
        exec == '.' ||
        exec == '..' ||
        exec.contains('/') ||
        exec.contains(r'\') ||
        exec.contains('\x00')) {
      return null;
    }
    return exec;
  } on Object {
    return null;
  }
}

String _resolveBundleMainExecutablePath(Directory bundleDir) {
  final stem = p.basenameWithoutExtension(bundleDir.path);
  final contentsPlist = File(p.join(bundleDir.path, 'Contents', 'Info.plist'));
  if (contentsPlist.existsSync()) {
    final exec = _tryReadExecutableKey(contentsPlist) ?? stem;
    return p.normalize(p.join(bundleDir.path, 'Contents', 'MacOS', exec));
  }
  final rootPlist = File(p.join(bundleDir.path, 'Info.plist'));
  if (rootPlist.existsSync()) {
    final exec = _tryReadExecutableKey(rootPlist) ?? stem;
    final macosCandidate = p.normalize(
      p.join(bundleDir.path, 'Contents', 'MacOS', exec),
    );
    if (File(macosCandidate).existsSync()) {
      return macosCandidate;
    }
    return p.normalize(p.join(bundleDir.path, exec));
  }
  if (Directory(p.join(bundleDir.path, 'Contents')).existsSync()) {
    return p.normalize(p.join(bundleDir.path, 'Contents', 'MacOS', stem));
  }
  return p.normalize(p.join(bundleDir.path, stem));
}

String _resolveFrameworkMainExecutablePath(
  Directory containerDir, {
  required Directory frameworkDir,
}) {
  final stem = p.basenameWithoutExtension(frameworkDir.path);
  for (final candidate in [
    File(p.join(containerDir.path, 'Resources', 'Info.plist')),
    File(p.join(containerDir.path, 'Info.plist')),
  ]) {
    if (candidate.existsSync()) {
      final exec = _tryReadExecutableKey(candidate);
      if (exec != null) {
        return p.normalize(p.join(containerDir.path, exec));
      }
    }
  }
  return p.normalize(p.join(containerDir.path, stem));
}
