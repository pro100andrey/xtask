/// Dependency-ordered publishing of multi-package workspaces.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'publish.dart';
import 'pubspec.dart';

typedef _WorkspacePackage = ({
  String directory,
  String name,
  Set<String> dependencies,
});

/// Computes a deterministic topological publish order for [directories] under
/// [root] from internal `dependencies:`.
///
/// Packages declaring `publish_to: none` are omitted when [skipPrivate] is
/// true, or raise [FormatException] when false. Throws [FormatException] on
/// missing manifests, duplicate package names, path escapes, or cycles.
List<String> workspacePublishOrder(
  String root,
  Iterable<String> directories, {
  bool skipPrivate = true,
}) => _orderedWorkspace(
  root,
  directories,
  skipPrivate: skipPrivate,
).map((pkg) => pkg.directory).toList(growable: false);

List<_WorkspacePackage> _orderedWorkspace(
  String root,
  Iterable<String> directories, {
  required bool skipPrivate,
}) {
  final nodes = <_WorkspacePackage>[];
  final byName = <String, int>{};

  for (final rawDir in directories) {
    final trimmed = rawDir.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('package directory must not be empty');
    }
    final normalized = p.posix.normalize(trimmed);
    if (p.isAbsolute(trimmed) ||
        p.windows.isAbsolute(trimmed) ||
        RegExp('^[A-Za-z]:').hasMatch(trimmed) ||
        trimmed.contains(r'\') ||
        p.posix.split(normalized).contains('..')) {
      throw FormatException('package directory `$rawDir` escapes root');
    }
    final pkgDir = Directory(
      p.join(root, p.joinAll(p.posix.split(normalized))),
    );
    final pubspecFile = File(p.join(pkgDir.path, 'pubspec.yaml'));
    if (!pubspecFile.existsSync()) {
      throw FormatException('no pubspec.yaml in `$rawDir`');
    }
    final manifest = readPubspec(pubspecFile.readAsStringSync());
    final name = manifest['name'];
    if (name is! String || name.trim().isEmpty) {
      throw FormatException('`$rawDir/pubspec.yaml` declares no `name:`');
    }
    final publishTo = manifest['publish_to'];
    if (publishTo == 'none') {
      if (skipPrivate) {
        continue;
      }
      throw FormatException(
        '`$name` at `$rawDir` specifies `publish_to: none`',
      );
    }
    if (byName.containsKey(name)) {
      throw FormatException('duplicate workspace package name `$name`');
    }
    final deps = <String>{};
    if (manifest['dependencies'] case final Map<Object?, Object?> rawDeps) {
      for (final key in rawDeps.keys) {
        if (key is String) {
          deps.add(key);
        }
      }
    }
    byName[name] = nodes.length;
    nodes.add((directory: normalized, name: name, dependencies: deps));
  }

  if (nodes.isEmpty) {
    return const [];
  }

  final dependents = List<List<int>>.generate(nodes.length, (_) => <int>[]);
  final indegree = List<int>.filled(nodes.length, 0);
  for (var i = 0; i < nodes.length; i++) {
    for (final dep in nodes[i].dependencies) {
      final target = byName[dep];
      if (target != null && target != i) {
        dependents[target].add(i);
        indegree[i]++;
      }
    }
  }

  final ready = [
    for (var i = 0; i < nodes.length; i++)
      if (indegree[i] == 0) i,
  ];
  final ordered = <_WorkspacePackage>[];
  while (ready.isNotEmpty) {
    ready.sort();
    final next = ready.removeAt(0);
    ordered.add(nodes[next]);
    for (final dep in dependents[next]) {
      indegree[dep]--;
      if (indegree[dep] == 0) {
        ready.add(dep);
      }
    }
  }

  if (ordered.length != nodes.length) {
    final stuck = [
      for (var i = 0; i < nodes.length; i++)
        if (indegree[i] > 0) nodes[i].name,
    ]..sort();
    throw FormatException(
      'dependency cycle among workspace packages: ${stuck.join(', ')}',
    );
  }

  return List.unmodifiable(ordered);
}

/// Publishes every package in [directories] in dependency order.
///
/// Any package depended on by a later publishable package waits until the
/// registry serves it ([PubPackage.waitUntilServed] = true) so downstream
/// uploads resolve cleanly; leaves wait only if [waitForLeaves] is true.
Future<int> publishWorkspace(
  VerbContext context,
  Iterable<String> directories, {
  String changelog = 'CHANGELOG.md',
  bool requireChangelog = true,
  List<Duration> waits = registryWaits,
  AlreadyServed alreadyServed = AlreadyServed.skip,
  bool waitForLeaves = false,
  bool skipPrivate = true,
  String? tag,
  RegistryProbe? probe,
  RegistryProbe Function(VerbContext)? probeFor,
  Future<void> Function(Duration delay)? pause,
}) async {
  final targets = directories.toList();
  if (targets.isEmpty) {
    context.log('no packages specified to publish');
    return ExitCode.taskFailed;
  }
  for (final dir in targets) {
    context.directory(dir);
  }

  final List<_WorkspacePackage> ordered;
  try {
    ordered = _orderedWorkspace(
      context.root,
      targets,
      skipPrivate: skipPrivate,
    );
  } on FormatException catch (error) {
    context.log(error.message);
    return ExitCode.invalidFile;
  }

  if (ordered.isEmpty) {
    context.log('nothing to publish in workspace');
    return ExitCode.success;
  }

  final namesInOrder = {for (final pkg in ordered) pkg.name};
  final dependedOn = <String>{};
  for (final pkg in ordered) {
    for (final dep in pkg.dependencies) {
      if (dep != pkg.name && namesInOrder.contains(dep)) {
        dependedOn.add(dep);
      }
    }
  }

  final activeProbe = probeFor?.call(context) ?? probe ?? askRegistry;
  for (final pkg in ordered) {
    if (context.isInterrupted) {
      return ExitCode.taskFailed;
    }
    final waitUntilServed = waitForLeaves || dependedOn.contains(pkg.name);
    final code = await publishToPub(
      context,
      PubPackage(
        pkg.directory,
        changelog: changelog,
        requireChangelog: requireChangelog,
        waits: waits,
        alreadyServed: alreadyServed,
        waitUntilServed: waitUntilServed,
        tag: tag,
      ),
      probe: activeProbe,
      pause: pause,
    );
    if (code != ExitCode.success) {
      return code;
    }
  }

  return ExitCode.success;
}

/// `do:` verb publishing multiple workspace packages in topological order.
Verb pubPublishWorkspace({
  Iterable<String>? packages,
  String changelog = 'CHANGELOG.md',
  bool requireChangelog = true,
  List<Duration> waits = registryWaits,
  AlreadyServed alreadyServed = AlreadyServed.skip,
  bool waitForLeaves = false,
  bool skipPrivate = true,
  String? tag,
  RegistryProbe? probe,
  RegistryProbe Function(VerbContext)? probeFor,
  Future<void> Function(Duration delay)? pause,
}) =>
    (context) => publishWorkspace(
      context,
      packages ?? context.args,
      changelog: changelog,
      requireChangelog: requireChangelog,
      waits: waits,
      alreadyServed: alreadyServed,
      waitForLeaves: waitForLeaves,
      skipPrivate: skipPrivate,
      tag: tag,
      probe: probe,
      probeFor: probeFor,
      pause: pause,
    );
