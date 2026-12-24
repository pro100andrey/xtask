/// Why the bundles of a [DartCli] cannot be installed together, found before
/// anything is copied.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'dart_cli.dart';
import 'held_files.dart';

/// Why [DartCli.forbiddenLibraries] names a bundle [cli] has none of, or null
/// where each of them is one: a mistake in the description, whatever was
/// built.
String? unknownForbiddenBundle(DartCli cli) {
  for (final bundle in cli.forbiddenLibraries.keys) {
    if (!cli.bundles.contains(bundle)) {
      return 'forbiddenLibraries names $bundle, which is not one of the '
          'bundles';
    }
  }
  return null;
}

/// Why one of [cli]'s bundles, read from [context]'s root, must not be
/// installed — it carries a library [DartCli.forbiddenLibraries] keeps out
/// of it — or null where none does.
String? forbiddenLibrary(DartCli cli, VerbContext context) {
  for (final MapEntry(key: bundle, value: libraries)
      in cli.forbiddenLibraries.entries) {
    final lib = p.join(context.directory(bundle).path, 'lib');
    for (final library in libraries) {
      if (File(p.join(lib, library)).existsSync()) {
        return '$bundle carries $library in its lib/, which it must not — '
            'check what its package depends on';
      }
    }
  }
  return null;
}

/// Why [bundles] cannot share one `lib/`, or null when they can: a library
/// two of them carry under one name must be the same file, since one `lib/`
/// holds only one of them and every executable then loads that one.
String? conflictingLibraries(List<String> bundles) =>
    conflictingFiles(bundles, 'lib');

/// Why [bundles] cannot share one [part] — `bin/` or `lib/` — or null when
/// they can: a file two of them carry there under one name must be the same
/// file, since the second copied would silently replace the first.
String? conflictingFiles(List<String> bundles, String part) {
  final seen = <String, File>{};
  for (final bundle in bundles) {
    final directory = Directory(p.join(bundle, part));
    if (!directory.existsSync()) {
      continue;
    }
    for (final file in directory.listSync().whereType<File>()) {
      final name = p.basename(file.path);
      final earlier = seen[name];
      if (earlier == null) {
        seen[name] = file;
      } else if (!sameBytes(earlier, file)) {
        return '$name differs between ${p.dirname(earlier.parent.path)} and '
            '$bundle';
      }
    }
  }
  return null;
}
