/// Pre-release validation of Dart/Flutter packages before publishing.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:xtask/xtask.dart';

import 'package_tests.dart';
import 'paths.dart';
import 'publish.dart';
import 'pubspec.dart';

/// Options controlling [inspectPubPackage], [checkPubReady], and [pubReady].
final class PubReadyOptions {
  const PubReadyOptions({
    this.requireLicense = true,
    this.requireReadme = true,
    this.requireChangelog = true,
    this.requireChangelogVersion = true,
    this.checkHostedDependencies = true,
    this.runDryRun = true,
    this.changelog = 'CHANGELOG.md',
  });

  /// Require a non-empty `LICENSE`, `LICENSE.md`, or `LICENSE.txt` file.
  final bool requireLicense;

  /// Require a non-empty `README.md` file.
  final bool requireReadme;

  /// Require [changelog] to exist and be non-empty.
  final bool requireChangelog;

  /// Require [changelog] to contain a heading naming the manifest's `version`.
  final bool requireChangelogVersion;

  /// Reject `path:` or `git:` entries in `dependencies:` and any non-empty
  /// `dependency_overrides:`.
  final bool checkHostedDependencies;

  /// Also invoke `dart pub publish --dry-run` on packages that pass static
  /// checks.
  final bool runDryRun;

  /// Relative changelog filename inside each package directory.
  final String changelog;
}

/// One readiness failure found in a package directory.
final class PubReadyIssue {
  const PubReadyIssue(this.package, this.message);

  /// Label identifying the inspected package.
  final String package;

  /// Human-readable description of what is missing or invalid.
  final String message;

  @override
  String toString() => '$package: $message';
}

const _licenseNames = ['LICENSE', 'LICENSE.md', 'LICENSE.txt'];
final _dartPackageName = RegExp(r'^[a-z_][a-z0-9_]*$');

/// Inspects [directory] synchronously against [options] and returns every
/// readiness issue found.
List<PubReadyIssue> inspectPubPackage(
  Directory directory, {
  String? label,
  PubReadyOptions options = const PubReadyOptions(),
}) {
  final pkg = label ?? directory.path;
  final issues = <PubReadyIssue>[];
  final pubspecFile = File(p.join(directory.path, 'pubspec.yaml'));
  if (!pubspecFile.existsSync()) {
    return [PubReadyIssue(pkg, 'missing pubspec.yaml')];
  }

  final Map<Object?, Object?> manifest;
  try {
    manifest = readPubspec(pubspecFile.readAsStringSync());
  } on FormatException catch (error) {
    return [PubReadyIssue(pkg, 'invalid pubspec.yaml: ${error.message}')];
  } on FileSystemException catch (error) {
    return [
      PubReadyIssue(
        pkg,
        'cannot read pubspec.yaml: ${error.osError?.message ?? error}',
      ),
    ];
  }

  final name = manifest['name'];
  if (name == null) {
    issues.add(PubReadyIssue(pkg, 'missing `name:` in pubspec.yaml'));
  } else if (name is! String || name.trim().isEmpty) {
    issues.add(
      PubReadyIssue(pkg, '`name:` in pubspec.yaml must be a non-empty string'),
    );
  } else if (!_dartPackageName.hasMatch(name)) {
    issues.add(
      PubReadyIssue(
        pkg,
        'invalid package `name:` `$name` (must match ^[a-z_][a-z0-9_]*\$)',
      ),
    );
  }

  final rawVersion = manifest['version'];
  String? versionText;
  if (rawVersion == null) {
    issues.add(PubReadyIssue(pkg, 'missing `version:` in pubspec.yaml'));
  } else if (rawVersion is! String) {
    issues.add(
      PubReadyIssue(pkg, '`version:` in pubspec.yaml must be a string'),
    );
  } else if (rawVersion.trim().isEmpty) {
    issues.add(PubReadyIssue(pkg, 'empty `version:` in pubspec.yaml'));
  } else if (rawVersion != rawVersion.trim()) {
    issues.add(
      PubReadyIssue(
        pkg,
        '`version:` `$rawVersion` must not have surrounding whitespace',
      ),
    );
  } else {
    try {
      Version.parse(rawVersion);
      versionText = rawVersion;
    } on FormatException {
      issues.add(
        PubReadyIssue(pkg, 'invalid semver `version`: `$rawVersion`'),
      );
    }
  }

  final description = manifest['description'];
  if (description == null) {
    issues.add(PubReadyIssue(pkg, 'missing `description:` in pubspec.yaml'));
  } else if (description is! String || description.trim().isEmpty) {
    issues.add(
      PubReadyIssue(
        pkg,
        '`description:` in pubspec.yaml must be a non-empty string',
      ),
    );
  }

  final publishTo = manifest['publish_to'];
  if (publishTo == 'none') {
    issues.add(PubReadyIssue(pkg, 'specifies `publish_to: none`'));
  } else if (publishTo != null) {
    if (publishTo is! String || publishTo.trim().isEmpty) {
      issues.add(
        PubReadyIssue(
          pkg,
          '`publish_to:` in pubspec.yaml must be a hosted registry URL '
          'or `none`',
        ),
      );
    } else {
      final uri = Uri.tryParse(publishTo);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        issues.add(
          PubReadyIssue(
            pkg,
            'invalid `publish_to:` URL `$publishTo` in pubspec.yaml',
          ),
        );
      }
    }
  }

  final environment = manifest['environment'];
  final sdk = environment is Map ? environment['sdk'] : null;
  if (sdk == null) {
    issues.add(
      PubReadyIssue(
        pkg,
        'missing `environment.sdk` constraint in pubspec.yaml',
      ),
    );
  } else if (sdk is! String || sdk.trim().isEmpty) {
    issues.add(
      PubReadyIssue(
        pkg,
        '`environment.sdk` in pubspec.yaml must be a non-empty string',
      ),
    );
  } else {
    try {
      VersionConstraint.parse(sdk.trim());
    } on FormatException catch (error) {
      issues.add(
        PubReadyIssue(
          pkg,
          'invalid `environment.sdk` constraint `$sdk`: ${error.message}',
        ),
      );
    }
  }

  if (options.checkHostedDependencies) {
    if (manifest['dependencies'] case final Map<Object?, Object?> deps) {
      for (final MapEntry(:key, :value) in deps.entries) {
        if (value is Map<Object?, Object?>) {
          if (value.containsKey('path')) {
            issues.add(
              PubReadyIssue(
                pkg,
                'dependency `$key` uses `path:` instead of a hosted constraint',
              ),
            );
          } else if (value.containsKey('git')) {
            issues.add(
              PubReadyIssue(
                pkg,
                'dependency `$key` uses `git:` instead of a hosted constraint',
              ),
            );
          }
        }
      }
    }
    if (manifest['dependency_overrides']
        case final Map<Object?, Object?> overrides when overrides.isNotEmpty) {
      issues.add(
        PubReadyIssue(pkg, 'contains non-empty `dependency_overrides:`'),
      );
    }
  }

  if (options.requireReadme && !_hasNonEmptyFile(directory.path, 'README.md')) {
    issues.add(PubReadyIssue(pkg, 'missing or empty README.md'));
  }

  if (options.requireLicense &&
      !_licenseNames.any((name) => _hasNonEmptyFile(directory.path, name))) {
    issues.add(
      PubReadyIssue(
        pkg,
        'missing or empty license file (expected ${_licenseNames.join(', ')})',
      ),
    );
  }

  if (options.requireChangelog) {
    final normalizedLog = normalizeRelativePosixPath(
      options.changelog,
      allowDot: false,
    );
    if (normalizedLog == null) {
      issues.add(
        PubReadyIssue(
          pkg,
          'invalid changelog path `${options.changelog}`: must stay inside '
          'the package',
        ),
      );
    } else {
      final changelogFile = File(
        p.joinAll([directory.path, ...p.posix.split(normalizedLog)]),
      );
      if (!changelogFile.existsSync()) {
        issues.add(PubReadyIssue(pkg, 'missing ${options.changelog}'));
      } else {
        try {
          final text = changelogFile.readAsStringSync();
          if (text.trim().isEmpty) {
            issues.add(PubReadyIssue(pkg, '${options.changelog} is empty'));
          } else if (options.requireChangelogVersion &&
              versionText != null &&
              !changelogNames(text, versionText)) {
            issues.add(
              PubReadyIssue(
                pkg,
                '${options.changelog} does not list version $versionText',
              ),
            );
          }
        } on FileSystemException catch (error) {
          issues.add(
            PubReadyIssue(
              pkg,
              'cannot read ${options.changelog}: '
              '${error.osError?.message ?? error}',
            ),
          );
        }
      }
    }
  }

  return issues;
}

bool _hasNonEmptyFile(String root, String name) {
  final file = File(p.join(root, name));
  if (!file.existsSync()) {
    return false;
  }
  try {
    return file.readAsStringSync().trim().isNotEmpty;
  } on FileSystemException {
    return false;
  }
}

/// Checks every package in [directories] for pub release readiness under
/// [options].
Future<int> checkPubReady(
  VerbContext context,
  Iterable<String> directories, {
  PubReadyOptions options = const PubReadyOptions(),
}) async {
  final targets = directories.toList();
  if (targets.isEmpty) {
    context.log('no packages specified to check');
    return ExitCode.invalidFile;
  }

  var failed = false;
  for (final dir in targets) {
    if (context.isInterrupted) {
      return ExitCode.taskFailed;
    }
    final resolved = context.directory(dir);
    final issues = inspectPubPackage(resolved, label: dir, options: options);
    if (issues.isNotEmpty) {
      failed = true;
      for (final issue in issues) {
        context.log('✗ $issue');
      }
      continue;
    }

    if (options.runDryRun) {
      var pubTool = 'dart';
      try {
        final pubspecText = File(
          p.join(resolved.path, 'pubspec.yaml'),
        ).readAsStringSync();
        if (usesFlutter(pubspecText)) {
          pubTool = 'flutter';
        }
      } on Object {
        // Static inspection above already guarantees readable valid YAML.
      }
      final dryRun = await context.capture([
        pubTool,
        'pub',
        'publish',
        '--dry-run',
      ], workingDirectory: dir);
      if (context.isInterrupted) {
        return ExitCode.taskFailed;
      }
      if (dryRun.exitCode != ExitCode.success) {
        failed = true;
        final detail = [
          dryRun.stderr.trim(),
          dryRun.stdout.trim(),
        ].where((s) => s.isNotEmpty).join('\n');
        context.log(
          '✗ $dir: `$pubTool pub publish --dry-run` failed (exit '
          '${dryRun.exitCode})${detail.isEmpty ? '' : '\n$detail'}',
        );
        continue;
      }
    }

    context.log('✓ $dir is pub-ready');
  }

  return failed ? ExitCode.taskFailed : ExitCode.success;
}

/// `do:` verb checking that packages are ready to publish to pub.
///
/// Targets resolve from [packages] if supplied, else `context.args`, else
/// `[context.member!]` under `each:`, else [VerbContext.workingDirectory]
/// relative to [VerbContext.root].
Verb pubReady({
  Iterable<String>? packages,
  PubReadyOptions options = const PubReadyOptions(),
}) => (context) async {
  if (packages != null && context.args.isNotEmpty) {
    context.log(
      'pubReady has configured packages and takes no `--` arguments',
    );
    return ExitCode.invalidFile;
  }
  if (packages == null && context.args.any((arg) => arg.startsWith('-'))) {
    context.log('usage: pubReady -- <package> [<package> ...]');
    return ExitCode.invalidFile;
  }
  final targets = _resolveTargetDirectories(context, packages);
  return checkPubReady(context, targets, options: options);
};

List<String> _resolveTargetDirectories(
  VerbContext context,
  Iterable<String>? packages,
) {
  if (packages != null) {
    return packages.toList();
  }
  if (context.args.isNotEmpty) {
    return context.args;
  }
  if (context.member case final member?) {
    return [member];
  }
  final rel = p.relative(context.workingDirectory, from: context.root);
  if (rel.isEmpty || rel == '.') {
    return const ['.'];
  }
  return [p.posix.joinAll(p.split(rel))];
}
