/// Where the Windows SDK tools are: `PATH`, then the Windows Kits.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/paths.dart';
import '../common/platform.dart';

/// Default Windows Kits root directory searched when a SDK tool is not on
/// `PATH`.
const defaultWindowsKitsRoot = r'C:\Program Files (x86)\Windows Kits';

final _dottedVersionPattern = RegExp(r'^[0-9]+(?:\.[0-9]+)*$');

/// Locates a Windows SDK executable such as `signtool.exe` or `MakeAppx.exe`.
///
/// Checks [VerbContext.which] first; when not found on `PATH`, scans
/// `<kitsRoot>/10/bin/<version>/<architecture>/<toolName>` (defaulting
/// [kitsRoot] to `ProgramFiles(x86)\Windows Kits` or [defaultWindowsKitsRoot])
/// and returns the match from the highest dotted numeric SDK version. When
/// [architecture] is `'x64'` and no `x64` binary is present, falls back to
/// `'arm64'` and then `'x86'`.
String? locateWindowsSdkTool(
  VerbContext context,
  String toolName, {
  ShipHost? host,
  Directory? kitsRoot,
  String architecture = 'x64',
}) {
  validateFlatFileName(toolName, 'toolName');
  validateFlatFileName(architecture, 'architecture');

  final effectiveHost = host ?? ShipHost.current();
  final onPath = context.which(toolName);
  if (onPath != null && onPath.isNotEmpty) {
    return onPath;
  }
  if (toolName.toLowerCase().endsWith('.exe')) {
    final bare = toolName.substring(0, toolName.length - 4);
    if (bare.isNotEmpty) {
      final bareOnPath = context.which(bare);
      if (bareOnPath != null && bareOnPath.isNotEmpty) {
        return bareOnPath;
      }
    }
  }

  final effectiveKitsRoot =
      kitsRoot ?? _defaultKitsDirectory(context, effectiveHost);
  final binDir = Directory(p.join(effectiveKitsRoot.path, '10', 'bin'));
  if (!binDir.existsSync()) {
    return null;
  }

  final List<FileSystemEntity> entries;
  try {
    entries = binDir.listSync(followLinks: false);
  } on FileSystemException {
    return null;
  }

  final versionDirs = <({List<int> version, Directory dir})>[];
  for (final entity in entries) {
    if (entity is! Directory) {
      continue;
    }
    final base = p.basename(entity.path);
    final parsed = _parseDottedVersion(base);
    if (parsed != null) {
      versionDirs.add((version: parsed, dir: entity));
    }
  }

  versionDirs.sort((a, b) => _compareVersionLists(b.version, a.version));
  final candidateArchs = <String>[
    architecture,
    if (architecture.toLowerCase() == 'x64') ...const ['arm64', 'x86'],
  ];
  for (final arch in candidateArchs) {
    for (final entry in versionDirs) {
      final candidate = p.join(entry.dir.path, arch, toolName);
      if (FileSystemEntity.isFileSync(candidate)) {
        return candidate;
      }
    }
  }
  return null;
}

Directory _defaultKitsDirectory(VerbContext context, ShipHost host) {
  final pf86 = host.envValue('ProgramFiles(x86)', env: context.env)?.trim();
  if (pf86 != null && pf86.isNotEmpty) {
    return Directory(p.join(pf86, 'Windows Kits'));
  }
  return Directory(defaultWindowsKitsRoot);
}

List<int>? _parseDottedVersion(String text) {
  if (!_dottedVersionPattern.hasMatch(text)) {
    return null;
  }
  final parts = text.split('.');
  final values = <int>[];
  for (final part in parts) {
    final parsed = int.tryParse(part, radix: 10);
    if (parsed == null) {
      return null;
    }
    values.add(parsed);
  }
  return values;
}

int _compareVersionLists(List<int> a, List<int> b) {
  final maxLen = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < maxLen; i++) {
    final av = i < a.length ? a[i] : 0;
    final bv = i < b.length ? b[i] : 0;
    if (av != bv) {
      return av.compareTo(bv);
    }
  }
  return a.length.compareTo(b.length);
}
