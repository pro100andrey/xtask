/// Version verification and synchronized bumping across packages and extra
/// files.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:xtask/xtask.dart';

import 'markdown.dart';
import 'publish.dart';
import 'pubspec.dart';

/// Semantic bump granularity for [nextVersion] and [parseNextVersion].
enum VersionBump { major, minor, patch }

/// Computes the next semver from [current] under [bump].
Version nextVersion(Version current, VersionBump bump) => switch (bump) {
  VersionBump.major => current.nextMajor,
  VersionBump.minor => current.nextMinor,
  VersionBump.patch => current.nextPatch,
};

/// Resolves [spec] (`major`, `minor`, `patch`, or an explicit semver string)
/// against [current].
Version parseNextVersion(String current, String spec) {
  final parsed = Version.parse(current.trim());
  return switch (spec.trim()) {
    'major' => nextVersion(parsed, VersionBump.major),
    'minor' => nextVersion(parsed, VersionBump.minor),
    'patch' => nextVersion(parsed, VersionBump.patch),
    final explicit => Version.parse(explicit),
  };
}

/// An extra non-pubspec file containing a synchronized version string.
final class VersionFile {
  const VersionFile({
    required this.path,
    required this.pattern,
    required this.format,
  });

  /// Matches `"version": "x.y.z"` in a JSON manifest (for example
  /// `package.json`).
  factory VersionFile.jsonVersion(String path) => VersionFile(
    path: path,
    pattern: RegExp(r'"version"\s*:\s*"([^"\r\n]+)"'),
    format: (version) => '"version": "$version"',
  );

  /// Matches `const <name> = 'x.y.z';` in a Dart source file.
  factory VersionFile.dartConst(String path, {String name = 'version'}) {
    if (!RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(name)) {
      throw ArgumentError.value(
        name,
        'name',
        'must be a valid Dart identifier',
      );
    }
    return VersionFile(
      path: path,
      pattern: RegExp(
        "const\\s+${RegExp.escape(name)}\\s*=\\s*'([^'\\r\\n]+)'\\s*;",
      ),
      format: (version) => "const $name = '$version';",
    );
  }

  /// Repository-relative file path.
  final String path;

  /// Pattern whose capture group 1 matches the current version string.
  final RegExp pattern;

  /// Replacement formatter for the matched substring given the new version.
  final String Function(String version) format;
}

final _topVersionLine = RegExp(
  r'^version:\s*(?:[^\s#]+|\x27[^\x27]*\x27|"[^"]*")(\s*(?:#.*)?)$',
);
final _depScalarLine = RegExp(
  r'^(\s+)([a-z_][a-z0-9_]*):(\s*)'
  r'(?:[^\s#{}\[\]]+|\x27[^\x27]*\x27|"[^"]*")(\s*(?:#.*)?)$',
);
final _depMapHeaderLine = RegExp(r'^(\s+)([a-z_][a-z0-9_]*):\s*(?:#.*)?$');
final _nestedVersionLine = RegExp(
  r'^(\s+)version:(\s*)(?:[^\s#]+|\x27[^\x27]*\x27|"[^"]*")(\s*(?:#.*)?)$',
);
final _nestedSourceLine = RegExp(r'^\s+(path|git|sdk):');
final _topSectionLine = RegExp(r'^([A-Za-z0-9_-]+):\s*(?:#.*)?$');

/// Surgically updates the `version:` field (and any scalar or hosted map
/// [dependencyConstraints] under `dependencies:` / `dev_dependencies:`) in
/// pubspec [text], preserving comments, UTF-8 BOM, and LF/CRLF line endings.
String updatePubspecVersion(
  String text,
  String newVersion, {
  Map<String, String> dependencyConstraints = const {},
}) {
  final hasBom = text.startsWith('\uFEFF');
  final body = hasBom ? text.substring(1) : text;
  final lineEnding = body.contains('\r\n') ? '\r\n' : '\n';
  final hadTrailingNewline = body.endsWith('\n');
  final rawLines = body.split(RegExp(r'\r?\n'));
  if (hadTrailingNewline && rawLines.isNotEmpty && rawLines.last.isEmpty) {
    rawLines.removeLast();
  }

  var updatedVersion = false;
  var inDependencySection = false;
  int? sectionDepIndent;
  String? activeMapDep;
  var activeMapDepIndent = 0;
  var activeMapHasExternalSource = false;
  final out = <String>[];

  for (final line in rawLines) {
    final trimmed = line.trim();
    if (trimmed.isNotEmpty && !trimmed.startsWith('#')) {
      final indent = line.length - line.trimLeft().length;
      if (indent == 0) {
        activeMapDep = null;
        sectionDepIndent = null;
        if (_topVersionLine.firstMatch(line) case final match?) {
          inDependencySection = false;
          updatedVersion = true;
          out.add('version: $newVersion${match.group(1) ?? ''}');
          continue;
        }
        final section = _topSectionLine.firstMatch(line)?.group(1);
        inDependencySection =
            section == 'dependencies' || section == 'dev_dependencies';
        out.add(line);
        continue;
      }

      if (inDependencySection && dependencyConstraints.isNotEmpty) {
        if (activeMapDep != null && indent > activeMapDepIndent) {
          if (_nestedSourceLine.hasMatch(line)) {
            activeMapHasExternalSource = true;
          } else if (!activeMapHasExternalSource) {
            if (_nestedVersionLine.firstMatch(line) case final verMatch?) {
              if (dependencyConstraints[activeMapDep] case final next?) {
                final formatted = _formatYamlScalar(next);
                out.add(
                  '${verMatch.group(1)}version:${verMatch.group(2)}'
                  '$formatted${verMatch.group(3) ?? ''}',
                );
                continue;
              }
            }
          }
          out.add(line);
          continue;
        }
        activeMapDep = null;
        activeMapHasExternalSource = false;

        sectionDepIndent ??= indent;
        if (indent == sectionDepIndent) {
          if (_depMapHeaderLine.firstMatch(line) case final mapMatch?) {
            final depName = mapMatch.group(2)!;
            if (dependencyConstraints.containsKey(depName)) {
              activeMapDep = depName;
              activeMapDepIndent = indent;
              activeMapHasExternalSource = false;
            }
            out.add(line);
            continue;
          }
          if (_depScalarLine.firstMatch(line) case final depMatch?) {
            final depName = depMatch.group(2)!;
            if (dependencyConstraints[depName] case final nextConstraint?) {
              final formatted = _formatYamlScalar(nextConstraint);
              out.add(
                '${depMatch.group(1)}$depName:${depMatch.group(3)}'
                '$formatted${depMatch.group(4) ?? ''}',
              );
              continue;
            }
          }
        }
      }
    }
    out.add(line);
  }

  if (!updatedVersion) {
    throw const FormatException(
      'no top-level `version:` line found in pubspec.yaml',
    );
  }

  final rebuilt =
      '${out.join(lineEnding)}${hadTrailingNewline ? lineEnding : ''}';
  return hasBom ? '\uFEFF$rebuilt' : rebuilt;
}

String _formatYamlScalar(String value) =>
    _needsYamlQuotes(value) ? "'$value'" : value;

bool _needsYamlQuotes(String constraint) =>
    constraint.contains(' ') ||
    RegExp(r'''^[><=!&*%@`{\[\x27"#|-]''').hasMatch(constraint);

/// Verifies that every package in [packages] and every entry in [extraFiles]
/// shares the same version (and matches [expected] if provided).
Future<int> verifyVersions(
  VerbContext context, {
  required Iterable<String> packages,
  String? expected,
  List<VersionFile> extraFiles = const [],
  bool checkInternalConstraints = true,
}) async {
  final dirs = packages.toList();
  if (dirs.isEmpty) {
    context.log('no packages specified to check versions');
    return ExitCode.taskFailed;
  }

  final targetExpected = expected?.trim();
  if (targetExpected != null) {
    try {
      Version.parse(targetExpected);
    } on FormatException catch (error) {
      context.log(
        'invalid expected version `$targetExpected`: ${error.message}',
      );
      return ExitCode.invalidFile;
    }
  }

  final manifests = <String, Map<Object?, Object?>>{};
  final pkgNames = <String, String>{};
  final versions = <String, Version>{};
  final problems = <String>[];

  for (final dir in dirs) {
    final resolved = context.directory(dir);
    final pubspecFile = File(p.join(resolved.path, 'pubspec.yaml'));
    if (!pubspecFile.existsSync()) {
      problems.add('$dir: missing pubspec.yaml');
      continue;
    }
    try {
      final manifest = readPubspec(pubspecFile.readAsStringSync());
      manifests[dir] = manifest;
      final name = manifest['name'];
      final rawVersion = manifest['version'];
      if (name is! String || name.trim().isEmpty) {
        problems.add('$dir: missing `name:` in pubspec.yaml');
        continue;
      }
      if (rawVersion is! String || rawVersion.trim().isEmpty) {
        problems.add('$dir ($name): missing `version:` in pubspec.yaml');
        continue;
      }
      pkgNames[dir] = name;
      versions[dir] = Version.parse(rawVersion.trim());
    } on FormatException catch (error) {
      problems.add('$dir: invalid pubspec.yaml: ${error.message}');
    }
  }

  if (problems.isNotEmpty) {
    problems.forEach(context.log);
    return ExitCode.taskFailed;
  }

  final baseline = targetExpected != null
      ? Version.parse(targetExpected)
      : versions[dirs.first]!;

  for (final dir in dirs) {
    final actual = versions[dir]!;
    if (actual != baseline) {
      problems.add(
        '$dir (${pkgNames[dir]}): expected $baseline, found $actual',
      );
    }
  }

  for (final extra in extraFiles) {
    final file = context.file(extra.path);
    if (!file.existsSync()) {
      problems.add('${extra.path}: file not found');
      continue;
    }
    final text = file.readAsStringSync();
    final match = extra.pattern.firstMatch(text);
    final captured = match?.group(1);
    if (match == null || captured == null) {
      problems.add('${extra.path}: version pattern did not match');
      continue;
    }
    try {
      final parsed = Version.parse(captured.trim());
      if (parsed != baseline) {
        problems.add('${extra.path}: expected $baseline, found $parsed');
      }
    } on FormatException catch (error) {
      problems.add(
        '${extra.path}: invalid version `$captured`: ${error.message}',
      );
    }
  }

  if (checkInternalConstraints) {
    final nameToVersion = {
      for (final dir in dirs) pkgNames[dir]!: versions[dir]!,
    };
    for (final dir in dirs) {
      final manifest = manifests[dir]!;
      for (final section in const ['dependencies', 'dev_dependencies']) {
        if (manifest[section] case final Map<Object?, Object?> deps) {
          for (final entry in deps.entries) {
            final depName = entry.key;
            if (depName is! String || !nameToVersion.containsKey(depName)) {
              continue;
            }
            final rawConstraint = switch (entry.value) {
              final String text => text,
              final Map<Object?, Object?> map
                  when !map.containsKey('path') &&
                      !map.containsKey('git') &&
                      !map.containsKey('sdk') =>
                switch (map['version']) {
                  final String text => text,
                  _ => null,
                },
              _ => null,
            };
            if (rawConstraint != null) {
              try {
                final constraint = VersionConstraint.parse(rawConstraint);
                final depVer = nameToVersion[depName]!;
                if (!constraint.allows(depVer)) {
                  problems.add(
                    '$dir ($section.$depName): constraint `$rawConstraint` '
                    'does not allow $depVer',
                  );
                }
              } on FormatException {
                problems.add(
                  '$dir ($section.$depName): invalid constraint '
                  '`$rawConstraint`',
                );
              }
            }
          }
        }
      }
    }
  }

  if (problems.isNotEmpty) {
    for (final problem in problems) {
      context.log('✗ $problem');
    }
    return ExitCode.taskFailed;
  }

  context.log('✓ ${dirs.length} packages synchronized at $baseline');
  return ExitCode.success;
}

/// `do:` verb verifying that package versions and [extraFiles] stay aligned.
Verb checkVersions({
  required Iterable<String> packages,
  String? expected,
  List<VersionFile> extraFiles = const [],
  bool checkInternalConstraints = true,
}) => (context) {
  var target = expected;
  if (context.args.length == 2 && context.args.first == '--expected') {
    target = context.args[1];
  } else if (context.args.length == 1 && !context.args.single.startsWith('-')) {
    target = context.args.single;
  } else if (context.args.isNotEmpty) {
    context.log('usage: checkVersions [<version> | --expected <version>]');
    return Future<int>.value(ExitCode.invalidFile);
  }
  return verifyVersions(
    context,
    packages: packages,
    expected: target,
    extraFiles: extraFiles,
    checkInternalConstraints: checkInternalConstraints,
  );
};

/// Atomically bumps versions across every package in [packages] and every
/// file in [extraFiles] according to [spec] (`major`, `minor`, `patch`, or an
/// explicit semver string).
Future<int> applyVersionBump(
  VerbContext context, {
  required Iterable<String> packages,
  required String spec,
  List<VersionFile> extraFiles = const [],
  bool updateInternalConstraints = true,
  bool updateChangelog = false,
  String changelog = 'CHANGELOG.md',
}) async {
  final dirs = packages.toList();
  if (dirs.isEmpty) {
    context.log('no packages specified to bump');
    return ExitCode.taskFailed;
  }

  final pubspecFiles = <String, File>{};
  final pubspecTexts = <String, String>{};
  final packageNames = <String, String>{};
  final currentVersions = <String, String>{};

  for (final dir in dirs) {
    final resolved = context.directory(dir);
    final file = File(p.join(resolved.path, 'pubspec.yaml'));
    if (!file.existsSync()) {
      context.log('$dir: missing pubspec.yaml');
      return ExitCode.invalidFile;
    }
    final text = file.readAsStringSync();
    final Map<Object?, Object?> manifest;
    try {
      manifest = readPubspec(text);
    } on FormatException catch (error) {
      context.log('$dir: invalid pubspec.yaml: ${error.message}');
      return ExitCode.invalidFile;
    }
    final name = manifest['name'];
    final version = manifest['version'];
    if (name is! String ||
        name.trim().isEmpty ||
        version is! String ||
        version.trim().isEmpty) {
      context.log(
        '$dir: pubspec.yaml must declare non-empty string `name:` and '
        '`version:`',
      );
      return ExitCode.invalidFile;
    }
    pubspecFiles[dir] = file;
    pubspecTexts[dir] = text;
    packageNames[dir] = name;
    currentVersions[dir] = version.trim();
  }

  final Version next;
  try {
    next = parseNextVersion(currentVersions[dirs.first]!, spec);
  } on FormatException catch (error) {
    context.log('cannot resolve version spec `$spec`: ${error.message}');
    return ExitCode.invalidFile;
  }
  final nextStr = '$next';

  final internalConstraints = updateInternalConstraints
      ? {for (final name in packageNames.values) name: '^$nextStr'}
      : const <String, String>{};

  final writes = <String, ({File file, String content})>{};
  void stageWrite(File file, String content) {
    writes[p.canonicalize(file.path)] = (file: file, content: content);
  }

  String currentContent(File file) {
    final key = p.canonicalize(file.path);
    return writes[key]?.content ?? file.readAsStringSync();
  }

  try {
    for (final dir in dirs) {
      stageWrite(
        pubspecFiles[dir]!,
        updatePubspecVersion(
          pubspecTexts[dir]!,
          nextStr,
          dependencyConstraints: internalConstraints,
        ),
      );
      if (updateChangelog) {
        final normLog = p.posix.normalize(changelog.trim());
        if (p.isAbsolute(changelog) ||
            p.windows.isAbsolute(changelog) ||
            changelog.contains(r'\') ||
            p.posix.split(normLog).contains('..')) {
          context.log('$dir: invalid changelog path `$changelog`');
          return ExitCode.invalidFile;
        }
        final logFile = context.file(
          p.join(context.directory(dir).path, changelog),
        );
        if (!logFile.existsSync()) {
          context.log('$dir: missing $changelog for updateChangelog');
          return ExitCode.invalidFile;
        }
        final logText = currentContent(logFile);
        if (!changelogNames(logText, nextStr)) {
          stageWrite(logFile, _insertChangelogHeading(logText, nextStr));
        }
      }
    }

    for (final extra in extraFiles) {
      final file = context.file(extra.path);
      if (!file.existsSync()) {
        context.log('${extra.path}: file not found');
        return ExitCode.invalidFile;
      }
      final text = currentContent(file);
      final match = extra.pattern.firstMatch(text);
      if (match == null || match.groupCount < 1 || match.group(1) == null) {
        context.log('${extra.path}: version pattern did not match');
        return ExitCode.invalidFile;
      }
      final replaced = text.replaceRange(
        match.start,
        match.end,
        extra.format(nextStr),
      );
      stageWrite(file, replaced);
    }
  } on FormatException catch (error) {
    context.log(error.message);
    return ExitCode.invalidFile;
  }

  for (final write in writes.values) {
    write.file.writeAsStringSync(write.content);
  }

  context.log('✓ bumped ${dirs.length} packages to $nextStr');
  return ExitCode.success;
}

String _insertChangelogHeading(String text, String version) {
  final hasBom = text.startsWith('\uFEFF');
  final body = hasBom ? text.substring(1) : text;
  final eol = body.contains('\r\n') ? '\r\n' : '\n';
  final lines = markdownLines(text);
  final firstHeading = markdownHeadingsInLines(lines).firstOrNull;
  final updated = StringBuffer();
  if (hasBom) {
    updated.write('\uFEFF');
  }
  if (firstHeading != null && firstHeading.level == 1) {
    for (var i = 0; i <= firstHeading.lineIndex; i++) {
      updated
        ..write(lines[i])
        ..write(eol);
    }
    updated.write('$eol## $version$eol');
    for (var i = firstHeading.lineIndex + 1; i < lines.length; i++) {
      updated.write(lines[i]);
      if (i + 1 < lines.length || body.endsWith('\n')) {
        updated.write(eol);
      }
    }
  } else {
    updated.write('## $version$eol$eol$body');
  }
  return updated.toString();
}

/// `do:` verb bumping versions cleanly across [packages] and [extraFiles].
///
/// Uses [spec] when given, or reads `context.args.single` (e.g.
/// `xtask bump -- minor` or `xtask bump -- 1.4.0`).
Verb bumpVersions({
  required Iterable<String> packages,
  String? spec,
  List<VersionFile> extraFiles = const [],
  bool updateInternalConstraints = true,
  bool updateChangelog = false,
  String changelog = 'CHANGELOG.md',
}) => (context) {
  if (spec != null && context.args.isNotEmpty) {
    context.log('usage: bumpVersions -- <major|minor|patch|x.y.z>');
    return Future<int>.value(ExitCode.invalidFile);
  }
  final resolvedSpec =
      spec ?? (context.args.length == 1 ? context.args.single : null);
  if (resolvedSpec == null || resolvedSpec.trim().isEmpty) {
    context.log('usage: bumpVersions -- <major|minor|patch|x.y.z>');
    return Future<int>.value(ExitCode.invalidFile);
  }
  return applyVersionBump(
    context,
    packages: packages,
    spec: resolvedSpec,
    extraFiles: extraFiles,
    updateInternalConstraints: updateInternalConstraints,
    updateChangelog: updateChangelog,
    changelog: changelog,
  );
};
