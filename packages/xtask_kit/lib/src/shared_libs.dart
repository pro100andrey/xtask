/// The libraries the copies on Windows load from `~/.local/lib`, a directory
/// every installed tool shares: which of them are one tool's alone, to replace
/// and remove, and which are not.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import 'dart_cli.dart';
import 'held_files.dart';
import 'ownership.dart';

/// The copies in [CliPlaces.bindirLib] that are [name]'s alone: of a library
/// its installed `lib/` has and no other tool's does, holding the same bytes.
/// Those named in [except] are left out.
///
/// Read as it is asked for, one library at a time, so that a removal stopped
/// by a failure has removed what came before it.
Iterable<String> ownSharedLibraries(
  CliPlaces places,
  String name, {
  Set<String> except = const {},
}) sync* {
  final installed = Directory(places.lib);
  if (!installed.existsSync()) {
    return;
  }
  for (final library
      in installed.listSync(followLinks: false).whereType<File>()) {
    final file = p.basename(library.path);
    if (except.contains(file) ||
        otherInstalledCarries(places, name, file) != null) {
      continue;
    }
    final shared = p.join(places.bindirLib, file);
    if (_isCopy(shared, library)) {
      yield shared;
    }
  }
}

/// Whether [path] is a file, not a link to one, holding what [original] does.
bool _isCopy(String path, File original) =>
    FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.file &&
    sameBytes(original, File(path));

/// Who another `cli <name>` install under the shared parent directory is if
/// it carries [libraryName] in its `lib/`, or null when none does.
String? otherInstalledCarries(
  CliPlaces places,
  String cliName,
  String libraryName,
) {
  final parent = Directory(p.dirname(places.share));
  if (!parent.existsSync()) {
    return null;
  }
  final stageOrOld = RegExp(r'\.(new|old-[0-9]+)$');
  for (final sibling in parent.listSync(followLinks: false)) {
    if (sibling is! Directory) {
      continue;
    }
    final siblingName = p.basename(sibling.path);
    final sameCli = places.windows
        ? siblingName.toLowerCase() == cliName.toLowerCase()
        : siblingName == cliName;
    if (sameCli || stageOrOld.hasMatch(siblingName)) {
      continue;
    }
    final mark = File(p.join(sibling.path, ownerMark));
    if (!mark.existsSync()) {
      continue;
    }
    final String owner;
    try {
      owner = mark.readAsStringSync().trim();
    } on FileSystemException {
      continue;
    }
    if (!owner.startsWith('cli ')) {
      continue;
    }
    if (File(p.join(sibling.path, 'lib', libraryName)).existsSync()) {
      return owner.substring('cli '.length);
    }
  }
  return null;
}

/// Why installing [bundles] on Windows would overwrite a differing native
/// library in [CliPlaces.bindirLib] that is shared with another tool or was
/// placed there by something else, or null when safe.
String? sharedLibraryConflict(
  DartCli cli,
  CliPlaces places,
  List<String> bundles,
) {
  for (final bundle in bundles) {
    final directory = Directory(p.join(bundle, 'lib'));
    if (!directory.existsSync()) {
      continue;
    }
    for (final file in directory.listSync().whereType<File>()) {
      final name = p.basename(file.path);
      final destPath = p.join(places.bindirLib, name);
      final destType = FileSystemEntity.typeSync(destPath, followLinks: false);
      if (destType == FileSystemEntityType.notFound) {
        continue;
      }
      final dest = File(destPath);
      if (destType == FileSystemEntityType.file && sameBytes(file, dest)) {
        continue;
      }
      final other = otherInstalledCarries(places, cli.name, name);
      final previous = File(p.join(places.lib, name));
      final exclusiveOld =
          other == null && previous.existsSync() && _isCopy(destPath, previous);
      if (exclusiveOld) {
        continue;
      }
      if (other != null) {
        return '$name in ${places.bindirLib} differs from $bundle and is '
            'shared with $other — uninstall $other first or align their '
            'dependencies';
      }
      return '$name in ${places.bindirLib} differs from $bundle and does not '
          'belong to ${cli.name}; move it away first';
    }
  }
  return null;
}
