/// Version verification and synchronized bumping across packages and extra
/// files.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:xtask/xtask.dart';

import 'changelog.dart';
import 'markdown.dart';
import 'paths.dart';
import 'pubspec.dart';

/// Semantic bump granularity for [nextVersion] and [parseNextVersion].
enum VersionBump { major, minor, patch }

/// Computes the next semver from [current] under [bump].
///
/// A build number is carried over and counted up, `1.2.3+45` to `1.2.4+46`:
/// an app store takes a release only where the number has grown. Build
/// metadata that is not one integer has no next value, and is a
/// [FormatException].
Version nextVersion(Version current, VersionBump bump) {
  final next = switch (bump) {
    VersionBump.major => current.nextMajor,
    VersionBump.minor => current.nextMinor,
    VersionBump.patch => current.nextPatch,
  };
  return switch (current.build) {
    [] => next,
    [final int number] => Version(
      next.major,
      next.minor,
      next.patch,
      build: '${number + 1}',
    ),
    final build => throw FormatException(
      'build `+${build.join('.')}` of $current is not one integer to count '
      'up; name the next version explicitly',
    ),
  };
}

/// Resolves [spec] (`major`, `minor`, `patch`, or an explicit semver string)
/// against [current].
///
/// The three words bump as [nextVersion] does; an explicit version is taken
/// as given, with the build it names or none.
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
  }) : _formatMatch = null;

  const VersionFile._({
    required this.path,
    required this.pattern,
    required this.format,
    required this._formatMatch,
  });

  /// Matches `"version": "x.y.z"` in a JSON manifest (for example
  /// `package.json`).
  factory VersionFile.jsonVersion(String path) => VersionFile(
    path: path,
    pattern: RegExp(r'"version"\s*:\s*"([^"\r\n]+)"'),
    format: (version) => '"version": "$version"',
  );

  /// Matches `const <name> = 'x.y.z';` (with optional `static` / `String` type
  /// and single or double quotes) on its own line in a Dart source file.
  factory VersionFile.dartConst(String path, {String name = 'version'}) {
    if (!RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(name)) {
      throw ArgumentError.value(
        name,
        'name',
        'must be a valid Dart identifier',
      );
    }
    return VersionFile._(
      path: path,
      pattern: RegExp(
        r'^[ \t]*(?:static[ \t]+)?const[ \t]+(?:String[ \t]+)?' +
            RegExp.escape(name) +
            r'''[ \t]*=[ \t]*['"]([^'"\r\n]+)['"][ \t]*;''',
        multiLine: true,
      ),
      format: (version) => "const $name = '$version';",
      formatMatch: (match, version) {
        final full = match.group(0)!;
        final eq = full.indexOf('=');
        final rhs = full.substring(eq + 1);
        final oldVersion = match.group(1)!;
        return '${full.substring(0, eq + 1)}'
            '${rhs.replaceFirst(oldVersion, version)}';
      },
    );
  }

  /// Repository-relative file path.
  final String path;

  /// Pattern whose capture group 1 matches the current version string.
  final RegExp pattern;

  /// Replacement formatter for the matched substring given the new version.
  final String Function(String version) format;

  final String Function(Match match, String version)? _formatMatch;
}

const _scalarValuePattern =
    r'(?:\x27[^\x27]*\x27|"[^"]*"|'
    r'[^\s#{}\[\]\x27"](?:[^{}\[\]#]*?[^\s#{}\[\]])?)';

final _topVersionLine = RegExp(
  r'^version:\s*'
  '$_scalarValuePattern'
  r'(\s*(?:#.*)?)$',
);
final _depScalarLine = RegExp(
  r'^(\s+)([a-z_][a-z0-9_]*):(\s*)'
  '$_scalarValuePattern'
  r'(\s*(?:#.*)?)$',
);
final _depMapHeaderLine = RegExp(r'^(\s+)([a-z_][a-z0-9_]*):\s*(?:#.*)?$');
final _nestedVersionLine = RegExp(
  r'^(\s+)version:(\s*)'
  '$_scalarValuePattern'
  r'(\s*(?:#.*)?)$',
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
  if (newVersion != newVersion.trim()) {
    throw FormatException(
      'invalid version `$newVersion`: must not have surrounding whitespace',
    );
  }
  Version.parse(newVersion);

  final hasBom = text.startsWith('\uFEFF');
  final body = stripBom(text);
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
  final activeMapLines = <String>[];
  final out = <String>[];

  void flushActiveMapDep() {
    if (activeMapDep == null) {
      return;
    }
    final next = dependencyConstraints[activeMapDep!];
    if (!activeMapHasExternalSource && next != null) {
      final formatted = _formatYamlScalar(next);
      for (final buffered in activeMapLines) {
        if (_nestedVersionLine.firstMatch(buffered) case final verMatch?) {
          out.add(
            '${verMatch.group(1)}version:${verMatch.group(2)}'
            '$formatted${verMatch.group(3) ?? ''}',
          );
        } else {
          out.add(buffered);
        }
      }
    } else {
      out.addAll(activeMapLines);
    }
    activeMapLines.clear();
    activeMapDep = null;
    activeMapDepIndent = 0;
    activeMapHasExternalSource = false;
  }

  for (final line in rawLines) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) {
      if (activeMapDep != null) {
        activeMapLines.add(line);
      } else {
        out.add(line);
      }
      continue;
    }

    final indent = line.length - line.trimLeft().length;
    if (indent == 0) {
      flushActiveMapDep();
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
        }
        activeMapLines.add(line);
        continue;
      }
      flushActiveMapDep();

      sectionDepIndent ??= indent;
      if (indent == sectionDepIndent) {
        if (_depMapHeaderLine.firstMatch(line) case final mapMatch?) {
          final depName = mapMatch.group(2)!;
          if (dependencyConstraints.containsKey(depName)) {
            activeMapDep = depName;
            activeMapDepIndent = indent;
            activeMapHasExternalSource = false;
            activeMapLines.add(line);
          } else {
            out.add(line);
          }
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
    out.add(line);
  }
  flushActiveMapDep();

  if (!updatedVersion) {
    throw const FormatException(
      'no top-level `version:` line found in pubspec.yaml',
    );
  }

  final rebuilt =
      '${out.join(lineEnding)}${hadTrailingNewline ? lineEnding : ''}';
  return hasBom ? '\uFEFF$rebuilt' : rebuilt;
}

String _formatYamlScalar(String value) {
  if (value.contains('\n') || value.contains('\r')) {
    throw ArgumentError.value(
      value,
      'dependencyConstraints',
      'must not contain newlines',
    );
  }
  return _needsYamlQuotes(value) ? "'${value.replaceAll("'", "''")}'" : value;
}

bool _needsYamlQuotes(String constraint) =>
    constraint.contains(' ') ||
    constraint.contains('\t') ||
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
    return ExitCode.invalidFile;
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
  final invalidManifests = <String>[];

  for (final dir in dirs) {
    final resolved = context.directory(dir);
    final pubspecFile = File(p.join(resolved.path, 'pubspec.yaml'));
    if (!pubspecFile.existsSync()) {
      invalidManifests.add('$dir: missing pubspec.yaml');
      continue;
    }
    try {
      final manifest = PackageManifest.read(pubspecFile.readAsStringSync());
      manifests[dir] = manifest.fields;
      final name = manifest.name;
      final rawVersion = manifest.version;
      if (name is! String || name.trim().isEmpty) {
        invalidManifests.add('$dir: missing `name:` in pubspec.yaml');
        continue;
      }
      if (rawVersion is! String || rawVersion.trim().isEmpty) {
        invalidManifests.add(
          '$dir ($name): missing `version:` in pubspec.yaml',
        );
        continue;
      }
      if (paddedVersionRefusal(rawVersion) case final why?) {
        invalidManifests.add('$dir ($name): $why');
        continue;
      }
      pkgNames[dir] = name;
      versions[dir] = Version.parse(rawVersion);
    } on FormatException catch (error) {
      invalidManifests.add('$dir: invalid pubspec.yaml: ${error.message}');
    } on FileSystemException catch (error) {
      invalidManifests.add(
        '$dir: cannot read pubspec.yaml: '
        '${error.osError?.message ?? error.message}',
      );
    }
  }

  if (invalidManifests.isNotEmpty) {
    for (final problem in invalidManifests) {
      context.log('✗ $problem');
    }
    return ExitCode.invalidFile;
  }

  final problems = <String>[];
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
    final String text;
    try {
      text = file.readAsStringSync();
    } on FileSystemException catch (error) {
      problems.add(
        '${extra.path}: cannot read file: '
        '${error.osError?.message ?? error.message}',
      );
      continue;
    }
    final match = extra.pattern.firstMatch(text);
    final captured = match != null && match.groupCount >= 1
        ? match.group(1)
        : null;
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

/// Bumps versions across every package in [packages] and every file in
/// [extraFiles] according to [spec] (`major`, `minor`, `patch`, or an explicit
/// semver string).
///
/// Nothing is written until every change has been worked out. The files are
/// then written one at a time, and where one cannot be, those already written
/// are put back as far as they can be: a run killed between two writes leaves
/// some bumped and some not.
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
    return ExitCode.invalidFile;
  }

  String? normalizedChangelog;
  if (updateChangelog) {
    normalizedChangelog = changelogPath(changelog);
    if (normalizedChangelog == null) {
      context.log('invalid changelog path `$changelog`');
      return ExitCode.invalidFile;
    }
  }

  final pubspecFiles = <String, File>{};
  final pubspecTexts = <String, String>{};
  final packageNames = <String, String>{};
  final parsedVersions = <String, Version>{};

  for (final dir in dirs) {
    final resolved = context.directory(dir);
    final file = File(p.join(resolved.path, 'pubspec.yaml'));
    if (!file.existsSync()) {
      context.log('$dir: missing pubspec.yaml');
      return ExitCode.invalidFile;
    }
    final String text;
    try {
      text = file.readAsStringSync();
    } on FileSystemException catch (error) {
      context.log(
        '$dir: cannot read pubspec.yaml: '
        '${error.osError?.message ?? error.message}',
      );
      return ExitCode.invalidFile;
    }
    final PackageManifest manifest;
    try {
      manifest = PackageManifest.read(text);
    } on FormatException catch (error) {
      context.log('$dir: invalid pubspec.yaml: ${error.message}');
      return ExitCode.invalidFile;
    }
    final name = manifest.name;
    final rawVersion = manifest.version;
    if (name is! String ||
        name.trim().isEmpty ||
        rawVersion is! String ||
        rawVersion.trim().isEmpty) {
      context.log(
        '$dir: pubspec.yaml must declare non-empty string `name:` and '
        '`version:`',
      );
      return ExitCode.invalidFile;
    }
    if (paddedVersionRefusal(rawVersion) case final why?) {
      context.log('$dir: $why');
      return ExitCode.invalidFile;
    }
    final Version parsed;
    try {
      parsed = Version.parse(rawVersion);
    } on FormatException catch (error) {
      context.log(
        '$dir: invalid `version:` `$rawVersion`: ${error.message}',
      );
      return ExitCode.invalidFile;
    }
    pubspecFiles[dir] = file;
    pubspecTexts[dir] = text;
    packageNames[dir] = name;
    parsedVersions[dir] = parsed;
  }

  final isRelativeSpec = switch (spec.trim()) {
    'major' || 'minor' || 'patch' => true,
    _ => false,
  };
  if (isRelativeSpec) {
    final baseline = parsedVersions[dirs.first]!;
    final mismatched = [
      for (final dir in dirs)
        if (parsedVersions[dir]! != baseline)
          '$dir (${packageNames[dir]}: ${parsedVersions[dir]})',
    ];
    if (mismatched.isNotEmpty) {
      context.log(
        'cannot apply relative bump `$spec` because packages are not at '
        'the same version (baseline $baseline): ${mismatched.join(', ')}',
      );
      return ExitCode.invalidFile;
    }
  }

  final Version next;
  try {
    next = parseNextVersion('${parsedVersions[dirs.first]!}', spec);
  } on FormatException catch (error) {
    context.log('cannot resolve version spec `$spec`: ${error.message}');
    return ExitCode.invalidFile;
  }
  final nextStr = '$next';

  final internalConstraints = updateInternalConstraints
      ? {for (final name in packageNames.values) name: '^$nextStr'}
      : const <String, String>{};

  final writes = <String, ({File file, String original, String content})>{};
  void stageWrite(File file, String original, String content) {
    writes[p.canonicalize(file.path)] = (
      file: file,
      original: writes[p.canonicalize(file.path)]?.original ?? original,
      content: content,
    );
  }

  ({String original, String text}) currentContent(File file) {
    final key = p.canonicalize(file.path);
    if (writes[key] case final existing?) {
      return (original: existing.original, text: existing.content);
    }
    final disk = file.readAsStringSync();
    return (original: disk, text: disk);
  }

  try {
    for (final dir in dirs) {
      stageWrite(
        pubspecFiles[dir]!,
        pubspecTexts[dir]!,
        updatePubspecVersion(
          pubspecTexts[dir]!,
          nextStr,
          dependencyConstraints: internalConstraints,
        ),
      );
      if (updateChangelog) {
        final pkgRel = p.relative(
          pubspecFiles[dir]!.parent.path,
          from: context.root,
        );
        final relLog = pkgRel.isEmpty || pkgRel == '.'
            ? normalizedChangelog!
            : '${p.posix.joinAll(p.split(pkgRel))}/$normalizedChangelog';
        final logFile = context.file(relLog);
        if (!logFile.existsSync()) {
          context.log('$dir: missing $changelog for updateChangelog');
          return ExitCode.invalidFile;
        }
        final (:original, text: logText) = currentContent(logFile);
        if (!changelogNames(logText, nextStr)) {
          stageWrite(
            logFile,
            original,
            _insertChangelogHeading(logText, nextStr),
          );
        }
      }
    }

    for (final extra in extraFiles) {
      final file = context.file(extra.path);
      if (!file.existsSync()) {
        context.log('${extra.path}: file not found');
        return ExitCode.invalidFile;
      }
      final (:original, :text) = currentContent(file);
      final match = extra.pattern.firstMatch(text);
      if (match == null || match.groupCount < 1 || match.group(1) == null) {
        context.log('${extra.path}: version pattern did not match');
        return ExitCode.invalidFile;
      }
      final replacement = extra._formatMatch != null
          ? extra._formatMatch(match, nextStr)
          : extra.format(nextStr);
      final replaced = text.replaceRange(match.start, match.end, replacement);
      stageWrite(file, original, replaced);
    }
  } on FormatException catch (error) {
    context.log(error.message);
    return ExitCode.invalidFile;
  } on FileSystemException catch (error) {
    context.log(
      '${error.path ?? 'file'}: ${error.osError?.message ?? error.message}',
    );
    return ExitCode.invalidFile;
  }

  final written = <({File file, String original, String content})>[];
  try {
    for (final write in writes.values) {
      write.file.writeAsStringSync(write.content);
      written.add(write);
    }
  } on FileSystemException catch (error) {
    for (final prev in written.reversed) {
      try {
        prev.file.writeAsStringSync(prev.original);
      } on FileSystemException {
        // Best-effort rollback on partial write failure.
      }
    }
    context.log(
      '${error.path ?? 'file'}: failed to write bumped version: '
      '${error.osError?.message ?? error.message}',
    );
    return ExitCode.taskFailed;
  }

  context.log('✓ bumped ${dirs.length} packages to $nextStr');
  return ExitCode.success;
}

String _insertChangelogHeading(String text, String version) {
  final hasBom = text.startsWith('\uFEFF');
  final body = stripBom(text);
  final eol = body.contains('\r\n') ? '\r\n' : '\n';
  final lines = markdownLines(text);
  final headings = markdownHeadingsInLines(lines).toList();
  final firstHeading = headings.firstOrNull;
  final updated = StringBuffer();
  if (hasBom) {
    updated.write('\uFEFF');
  }
  if (firstHeading != null && firstHeading.level == 1) {
    final firstH2 = headings
        .where((h) => h.lineIndex > firstHeading.lineIndex && h.level == 2)
        .firstOrNull;
    final insertAt = firstH2?.lineIndex ?? (firstHeading.lineIndex + 1);
    for (var i = 0; i < insertAt; i++) {
      updated
        ..write(lines[i])
        ..write(eol);
    }
    if (insertAt == firstHeading.lineIndex + 1 ||
        (insertAt > 0 && lines[insertAt - 1].isNotEmpty)) {
      updated.write(eol);
    }
    updated.write('## $version$eol');
    if (firstH2 != null) {
      updated.write(eol);
    }
    for (var i = insertAt; i < lines.length; i++) {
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
