/// Dependency-ordered publishing of multi-package workspaces.
///
/// @docImport 'pub_ready.dart';
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:xtask/xtask.dart';

import 'changelog.dart';
import 'paths.dart';
import 'publish.dart';
import 'pubspec.dart';
import 'release_tag.dart';

/// Options configuring [publishWorkspace] and [pubPublishWorkspace].
final class WorkspacePublishOptions {
  const WorkspacePublishOptions({
    this.policy = const PublishPolicy(),
    this.tag,
    this.waitForLeaves = false,
    this.skipPrivate = true,
  });

  /// How each package's publish goes. A version already served is skipped
  /// unless its [PublishPolicy.alreadyServed] says otherwise.
  final PublishPolicy policy;

  /// The tag each package uploaded gets ([PubPackage.tag]); null for none.
  final ReleaseTag? tag;

  /// Whether a package nothing later needs the new version of also waits
  /// until the registry serves it.
  final bool waitForLeaves;

  /// Whether packages declaring `publish_to: none` are omitted rather than
  /// refused.
  final bool skipPrivate;
}

typedef _WorkspacePackage = ({
  String directory,
  String name,
  Set<String> dependencies,
  String manifest,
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
    final PackageManifest manifest;
    final String text;
    try {
      text = pubspecFile.readAsStringSync();
      manifest = PackageManifest.read(text);
    } on FileSystemException catch (error) {
      throw FormatException(
        'cannot read `$rawDir/pubspec.yaml`: '
        '${error.osError?.message ?? error.message}',
      );
    }
    final name = manifest.name;
    if (name is! String || name.trim().isEmpty) {
      throw FormatException('`$rawDir/pubspec.yaml` declares no `name:`');
    }
    final publishTo = manifest.publishTo;
    if (manifest.isPrivate) {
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
      final rawVersion = manifest.version;
      if (rawVersion is! String ||
          rawVersion.trim().isEmpty ||
          paddedVersionRefusal(rawVersion) != null) {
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
    if (manifest.fields['dependencies']
        case final Map<Object?, Object?> rawDeps) {
      for (final key in rawDeps.keys) {
        if (key is String) {
          deps.add(key);
        }
      }
    }
    byName[name] = nodes.length;
    nodes.add((
      directory: normalized,
      name: name,
      dependencies: deps,
      manifest: text,
    ));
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
/// A package is waited for until the registry serves it where another of
/// [directories] needs the version uploaded ([needsUnserved]): one whose
/// constraint a served version satisfies resolves without it. With
/// [WorkspacePublishOptions.waitForLeaves] every package uploaded is waited
/// for. The first failure stops the run, so nothing that depends on the
/// failed package is uploaded.
Future<int> publishWorkspace(
  VerbContext context,
  Iterable<String> directories, {
  WorkspacePublishOptions options = const WorkspacePublishOptions(),
}) async {
  final targets = directories.toList();
  if (targets.isEmpty) {
    context.log('no packages specified to publish');
    return ExitCode.invalidFile;
  }
  if (changelogPath(options.policy.changelog) == null) {
    context.log(changelogPathRefusal(options.policy.changelog));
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
    final outcome = await publishToPubWithOutcome(
      context,
      PubPackage(pkg.directory, policy: options.policy, tag: options.tag),
      unsaid: AlreadyServed.skip,
      needed: (served) =>
          options.waitForLeaves || _needed(pkg, ordered, served),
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

/// Whether another of [all] needs a version of [package] beyond [served].
/// Anything that cannot be read — a constraint, a version — is a wait, which
/// costs minutes, where guessing wrong costs a broken release.
bool _needed(
  _WorkspacePackage package,
  List<_WorkspacePackage> all,
  Set<String> served,
) {
  try {
    return needsUnserved(
      package.name,
      manifests: [
        for (final other in all)
          if (other.name != package.name) other.manifest,
      ],
      served: served,
    );
  } on Object {
    return true;
  }
}

/// `do:` verb publishing multiple workspace packages in topological order.
///
/// The packages are resolved as [pubReady]'s are: [packages] if supplied, else
/// those after `--`, else the member under `each:`, else the task's directory.
/// One found the last two ways and saying `publish_to: none` is refused, `2`,
/// rather than left out: with nothing else named, there would be nothing to
/// publish, and `0` would say there had been.
Verb pubPublishWorkspace({
  Iterable<String>? packages,
  WorkspacePublishOptions options = const WorkspacePublishOptions(),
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
  final named = packages != null || context.args.isNotEmpty;
  return publishWorkspace(
    context,
    targetPackages(context, packages),
    options: named
        ? options
        : WorkspacePublishOptions(
            policy: options.policy,
            tag: options.tag,
            waitForLeaves: options.waitForLeaves,
            skipPrivate: false,
          ),
  );
};
