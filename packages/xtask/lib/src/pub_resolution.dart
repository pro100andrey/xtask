/// What the package resolutions on disk say: whose resolution a package has,
/// whether it names the package, whether it is current, and marking it got.
///
/// Decided from the files alone — the pubspecs, the lock and
/// `.dart_tool/package_config.json` — with no `dart` run to ask.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'read_yaml.dart';

/// The `name:` of the package at [root], or null where it has none to read.
String? packageName(String root) =>
    switch (readYaml(p.join(root, 'pubspec.yaml'))) {
      {'name': final String name} => name,
      _ => null,
    };

/// The directory whose `.dart_tool/package_config.json` is the resolution
/// of the package at [package]: the package itself, or the root of its
/// workspace where its pubspec says `resolution: workspace`.
///
/// The workspace root is the nearest directory above with a pubspec that
/// has a `workspace:` list, past one that is itself a member of a workspace
/// further up. Whether the list names this package is not read here — it
/// may be a glob — and need not be: a member the list leaves out is one
/// `dart pub get` refuses, and the file form runs that and says why. Null
/// where no such directory is there to name.
String? resolutionOf(String package) {
  if (!_inWorkspace(package)) {
    return package;
  }
  for (var directory = p.dirname(package); ; directory = p.dirname(directory)) {
    if (_pubspec(directory) case {'workspace': _}) {
      if (!_inWorkspace(directory)) {
        return directory;
      }
    }
    if (p.dirname(directory) == directory) {
      return null;
    }
  }
}

bool _inWorkspace(String directory) => switch (_pubspec(directory)) {
  {'resolution': 'workspace'} => true,
  _ => false,
};

/// The `pubspec.yaml` at [directory], read, or null where there is none that
/// reads as YAML.
Object? _pubspec(String directory) =>
    readYaml(p.join(directory, 'pubspec.yaml'));

/// The directory with the package resolution nearest to [from], at or above
/// it: the one `dart run` reads there.
String? nearestResolution(String from) {
  for (var directory = p.absolute(from); ; directory = p.dirname(directory)) {
    if (File(_config(directory)).existsSync()) {
      return directory;
    }
    if (p.dirname(directory) == directory) {
      return null;
    }
  }
}

String _config(String directory) =>
    p.join(directory, '.dart_tool', 'package_config.json');

/// Marks the resolution of [package] as got now, as `dart run` does when it
/// finds it current.
///
/// **`dart pub get` leaves a resolution it did not change as it was** —
/// measured: after `touch pubspec.lock`, neither the lock nor
/// `.dart_tool/package_config.json` is written — so a lock a checkout or a
/// pull had touched stayed newer than the resolution, [isCurrent] answered
/// no on every run after, and every run paid a `pub get` again. `dart run
/// :name` sets the time of `package_config.json` for this very reason, and
/// so is it set here — to now, or to the newest of [_sources] where a clock
/// put one ahead of now: the `pub get` that has just succeeded read them as
/// they are, and a resolution marked older than one of them would be got
/// again on every run, the very thing this is for. A time that cannot be
/// set changes nothing but the next run's `pub get`.
void markResolved(String package) {
  final home = resolutionOf(package);
  if (home == null) {
    return;
  }
  try {
    var at = DateTime.now();
    for (final source in _sources(home, package)) {
      final file = File(source);
      if (file.existsSync() && file.lastModifiedSync().isAfter(at)) {
        at = file.lastModifiedSync();
      }
    }
    File(_config(home)).setLastModifiedSync(at);
  } on FileSystemException {
    // Not there, or not ours to touch: the next run gets it again.
  }
}

/// The files a resolution at [home], of the entry point's [package], is got
/// from: what [isCurrent] holds its time against.
Set<String> _sources(String home, String package) => {
  p.join(home, 'pubspec.lock'),
  p.join(home, 'pubspec.yaml'),
  p.join(home, 'pubspec_overrides.yaml'),
  p.join(package, 'pubspec.yaml'),
};

/// Whether the resolution at [home] is no older than what it was got from,
/// as `dart run` judges it for the name form: a `pubspec.lock` there, and
/// neither it nor the `pubspec.yaml` and `pubspec_overrides.yaml` beside
/// it, nor the pubspec of the [package] the entry point is in, written
/// since.
///
/// By the files' times alone — what `pub` looks at before anything else —
/// and not by what they say. A clock that went backwards, or a dependency
/// by path whose own pubspec changed, is not noticed here; the compile that
/// follows says what is missing.
bool isCurrent(String home, String package) {
  final DateTime resolved;
  final lock = File(p.join(home, 'pubspec.lock'));
  try {
    if (!lock.existsSync()) {
      return false;
    }
    resolved = File(_config(home)).lastModifiedSync();
    for (final source in _sources(home, package)) {
      final file = File(source);
      if (file.existsSync() && file.lastModifiedSync().isAfter(resolved)) {
        return false;
      }
    }
  } on FileSystemException {
    // Gone or unreadable between the look and the read: get it again, which
    // says what is wrong if anything is.
    return false;
  }
  return true;
}

/// Whether the package resolution at [home] has [name] in it, as the
/// package at [root] — not merely a package of that name.
///
/// A resolution that cannot be read, or names the package somewhere that is
/// not a directory on this machine, answers no: the file form needs none of
/// it, and a run must not fail here before the engine has said a word.
bool resolutionNames(String home, String name, String root) {
  final config = File(_config(home));
  try {
    final packages = switch (jsonDecode(config.readAsStringSync())) {
      {'packages': final List<Object?> packages} => packages,
      _ => const <Object?>[],
    };
    for (final package in packages) {
      if (package case {
        'name': final String named,
        'rootUri': final String uri,
      } when named == name) {
        final at = Uri.directory(p.dirname(config.path)).resolve(uri);
        return at.isScheme('file') &&
            p.equals(p.normalize(p.fromUri(at)), root);
      }
    }
  } on FormatException {
    // Not JSON, or a `rootUri` that is not a URI.
  } on FileSystemException {
    // Not there, or there and not readable.
  }
  return false;
}
