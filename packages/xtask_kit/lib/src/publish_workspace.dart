/// Dependency-ordered publishing of multi-package workspaces.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:xtask/xtask.dart';

import 'paths.dart';
import 'publish.dart';
import 'pubspec.dart';

/// Options configuring [publishWorkspace] and [pubPublishWorkspace].
final class WorkspacePublishOptions {
  const WorkspacePublishOptions({
    this.changelog = 'CHANGELOG.md',
    this.requireChangelog = true,
    this.waits = registryWaits,
    this.alreadyServed = AlreadyServed.skip,
    this.waitForLeaves = false,
    this.skipPrivate = true,
    this.tag,
    this.remote = 'origin',
    this.prerelease,
    this.latest,
  });

  /// Relative changelog filename inside each package directory.
  final String changelog;

  /// Whether each package's [changelog] must exist and name its version.
  final bool requireChangelog;

  /// Pauses between registry polls after uploading a package.
  final List<Duration> waits;

  /// Behavior when the registry already serves a package's version.
  final AlreadyServed alreadyServed;

  /// Whether leaf packages (not depended on by later packages) also wait
  /// until the registry serves their newly uploaded version.
  final bool waitForLeaves;

  /// Whether packages declaring `publish_to: none` are omitted rather than
  /// refused.
  final bool skipPrivate;

  /// Optional git tag pattern (`releaseTagPattern`, e.g.
  /// `{{name}}-v{{version}}`).
  final String? tag;

  /// Git remote used when pushing [tag], defaulting to `origin`.
  final String remote;

  /// Optional GitHub release `--prerelease` override forwarded when [tag] is
  /// set.
  final bool? prerelease;

  /// Optional GitHub release `--latest` / `--latest=false` override forwarded
  /// when [tag] is set.
  final bool? latest;
}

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
  bool validateManifests = false,
}) {
  final nodes = <_WorkspacePackage>[];
  final byName = <String, int>{};

  for (final rawDir in directories) {
    final trimmed = rawDir.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('package directory must not be empty');
    }
    final normalized = normalizeRelativePosixPath(trimmed);
    if (normalized == null) {
      throw FormatException('package directory `$rawDir` escapes root');
    }
    final pkgDir = normalized == '.'
        ? Directory(root)
        : Directory(p.joinAll([root, ...p.posix.split(normalized)]));
    final pubspecFile = File(p.join(pkgDir.path, 'pubspec.yaml'));
    if (!pubspecFile.existsSync()) {
      throw FormatException('no pubspec.yaml in `$rawDir`');
    }
    final Map<Object?, Object?> manifest;
    try {
      manifest = readPubspec(pubspecFile.readAsStringSync());
    } on FileSystemException catch (error) {
      throw FormatException(
        'cannot read `$rawDir/pubspec.yaml`: '
        '${error.osError?.message ?? error.message}',
      );
    }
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
    if (publishTo != null &&
        (publishTo is! String || publishTo.trim().isEmpty)) {
      throw FormatException(
        '`$rawDir/pubspec.yaml` declares an invalid `publish_to:`',
      );
    }
    if (validateManifests) {
      final rawVersion = manifest['version'];
      if (rawVersion is! String ||
          rawVersion.trim().isEmpty ||
          rawVersion != rawVersion.trim()) {
        throw FormatException(
          '`$rawDir/pubspec.yaml` ($name) declares no valid `version:`',
        );
      }
      try {
        Version.parse(rawVersion);
      } on FormatException catch (error) {
        throw FormatException(
          '`$rawDir/pubspec.yaml` ($name) has invalid `version: '
          '$rawVersion`: ${error.message}',
        );
      }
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

/// Publishes every package in [directories] in dependency order under
/// [options].
///
/// Any package depended on by a later publishable package waits until the
/// registry serves it ([PubPackage.waitUntilServed] = true) so downstream
/// uploads resolve cleanly; leaves wait only if
/// [WorkspacePublishOptions.waitForLeaves] is true.
Future<int> publishWorkspace(
  VerbContext context,
  Iterable<String> directories, {
  WorkspacePublishOptions options = const WorkspacePublishOptions(),
  RegistryProbe probe = askRegistry,
  RegistryProbe Function(VerbContext)? probeFor,
  Future<void> Function(Duration delay)? pause,
}) async {
  final targets = directories.toList();
  if (targets.isEmpty) {
    context.log('no packages specified to publish');
    return ExitCode.invalidFile;
  }
  final normalizedChangelog = normalizeRelativePosixPath(
    options.changelog,
    allowDot: false,
  );
  if (normalizedChangelog == null) {
    context.log(
      'invalid changelog path `${options.changelog}`: must stay inside '
      'the package',
    );
    return ExitCode.invalidFile;
  }

  final List<_WorkspacePackage> ordered;
  try {
    ordered = _orderedWorkspace(
      context.root,
      targets,
      skipPrivate: options.skipPrivate,
      validateManifests: true,
    );
  } on FormatException catch (error) {
    context.log(error.message);
    return ExitCode.invalidFile;
  }
  for (final pkg in ordered) {
    context.directory(pkg.directory);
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

  final activeProbe = probeFor?.call(context) ?? probe;
  final uploadedPackages = <String>[];
  for (var i = 0; i < ordered.length; i++) {
    final pkg = ordered[i];
    if (context.isInterrupted) {
      if (uploadedPackages.isNotEmpty) {
        context.log(
          'workspace publish interrupted after uploading '
          '${uploadedPackages.join(', ')}',
        );
      }
      return ExitCode.taskFailed;
    }
    final waitUntilServed =
        options.waitForLeaves || dependedOn.contains(pkg.name);
    final outcome = await publishToPubWithOutcome(
      context,
      PubPackage(
        pkg.directory,
        changelog: normalizedChangelog,
        requireChangelog: options.requireChangelog,
        waits: options.waits,
        alreadyServed: options.alreadyServed,
        waitUntilServed: waitUntilServed,
        tag: options.tag,
        remote: options.remote,
        prerelease: options.prerelease,
        latest: options.latest,
      ),
      probe: activeProbe,
      pause: pause,
    );
    if (outcome.uploaded) {
      uploadedPackages.add(pkg.name);
    }
    if (outcome.code != ExitCode.success) {
      if (uploadedPackages.isNotEmpty) {
        final remaining = ordered.skip(i + 1).map((p) => p.name).toList();
        context.log(
          'workspace publish stopped after uploading '
          '${uploadedPackages.join(', ')}: ${pkg.name} failed with exit '
          '${outcome.code}',
        );
        if (remaining.isNotEmpty) {
          context.log(
            '  remaining unpublished packages: ${remaining.join(', ')}',
          );
        }
        return ExitCode.continuationFailed;
      }
      return outcome.code;
    }
  }

  return ExitCode.success;
}

/// `do:` verb publishing multiple workspace packages in topological order.
Verb pubPublishWorkspace({
  Iterable<String>? packages,
  WorkspacePublishOptions options = const WorkspacePublishOptions(),
  RegistryProbe probe = askRegistry,
  RegistryProbe Function(VerbContext)? probeFor,
  Future<void> Function(Duration delay)? pause,
}) => (context) async {
  if (packages != null && context.args.isNotEmpty) {
    context.log(
      'pubPublishWorkspace has configured packages and takes no `--` arguments',
    );
    return ExitCode.invalidFile;
  }
  if (packages == null && context.args.any((arg) => arg.startsWith('-'))) {
    context.log(
      'usage: pubPublishWorkspace -- <package> [<package> ...]',
    );
    return ExitCode.invalidFile;
  }
  return publishWorkspace(
    context,
    packages ?? context.args,
    options: options,
    probe: probe,
    probeFor: probeFor,
    pause: pause,
  );
};
