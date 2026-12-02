import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart' show changelogNames, manifestField;
import 'package:yaml/yaml.dart';

/// Documentation integrity checks for `packages/xtask_ship`:
/// - Every `xtask.yaml` block in `README.md` and `doc/*.md` passes
///   `runXtask(['--validate'])`.
/// - Every local relative markdown link (and `#anchor` when present) resolves.
/// - `pubspec.yaml` metadata, `LICENSE`, `README.md`, and `CHANGELOG.md` stay
///   in sync.
void main() {
  final docPages =
      Directory('doc')
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.md'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final pages = [File('README.md'), ...docPages];

  test('documentation pages exist', () {
    expect(pages.length, greaterThanOrEqualTo(5));
    expect(File('LICENSE').existsSync(), isTrue);
    expect(File('CHANGELOG.md').existsSync(), isTrue);
  });

  test('pubspec.yaml metadata and CHANGELOG.md version stay in sync', () {
    final pubspecText = File('pubspec.yaml').readAsStringSync();
    final version = manifestField(pubspecText, 'version');
    final description = manifestField(pubspecText, 'description');
    expect(version, isNotNull);
    expect(description, isNotNull);
    expect(
      description!.length,
      inInclusiveRange(60, 180),
      reason: 'pub.dev expects package descriptions between 60 and 180 chars',
    );
    final changelogText = File('CHANGELOG.md').readAsStringSync();
    expect(
      changelogNames(changelogText, version!),
      isTrue,
      reason: 'CHANGELOG.md must contain a heading for $version',
    );
  });

  for (final page in pages) {
    final content = page.readAsStringSync();

    final yamlBlocks = RegExp(
      r'^```yaml\n(.*?)^```',
      multiLine: true,
      dotAll: true,
    ).allMatches(content).map((match) => match[1]!).toList();

    for (final (index, yaml) in yamlBlocks.indexed) {
      test('${page.path}, YAML example ${index + 1} validates', () async {
        final root = Directory.systemTemp.createTempSync('xtask_ship_docs_');
        addTearDown(() => root.deleteSync(recursive: true));
        File(p.join(root.path, 'xtask.yaml')).writeAsStringSync(yaml);

        final tasks = (loadYaml(yaml) as YamlMap)['tasks'] as YamlMap;
        final verbs = <String, Verb>{
          for (final task in tasks.values.cast<YamlMap>())
            if (task['do'] case final String name)
              name: (_) async => ExitCode.success,
        };

        final code = await runXtask(
          ['--validate'],
          verbs: verbs,
          workingDirectory: root.path,
        );
        expect(code, ExitCode.success, reason: yaml);
      });
    }

    test('${page.path} local markdown links resolve', () {
      final stripped = _stripFencedCodeBlocks(content);
      final linkPattern = RegExp(r'\[[^\]]+\]\(([^)]+)\)');
      for (final match in linkPattern.allMatches(stripped)) {
        final rawTarget = match.group(1)!.trim();
        if (rawTarget.startsWith('http://') ||
            rawTarget.startsWith('https://') ||
            rawTarget.startsWith('mailto:')) {
          continue;
        }
        final hashIndex = rawTarget.indexOf('#');
        final relFile = hashIndex < 0
            ? rawTarget
            : rawTarget.substring(0, hashIndex);
        final anchor = hashIndex < 0
            ? null
            : rawTarget.substring(hashIndex + 1);

        final targetFile = relFile.isEmpty
            ? page
            : File(p.normalize(p.join(page.parent.path, relFile)));
        expect(
          targetFile.existsSync(),
          isTrue,
          reason: 'broken link `$rawTarget` in ${page.path}',
        );
        if (anchor != null && anchor.isNotEmpty) {
          final targetHeadings = _markdownHeadingSlugs(
            targetFile.readAsStringSync(),
          );
          expect(
            targetHeadings,
            contains(anchor),
            reason:
                'missing heading anchor `#$anchor` in ${targetFile.path} '
                '(linked from ${page.path})',
          );
        }
      }
    });
  }
}

String _stripFencedCodeBlocks(String markdown) => markdown.replaceAll(
  RegExp(r'^```[^\n]*\n.*?^```', multiLine: true, dotAll: true),
  '',
);

Set<String> _markdownHeadingSlugs(String markdown) {
  final stripped = _stripFencedCodeBlocks(markdown);
  final slugs = <String>{};
  for (final match in RegExp(
    r'^#{1,6}\s+(.+?)\s*$',
    multiLine: true,
  ).allMatches(stripped)) {
    final raw = match.group(1)!;
    final slug = raw
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s-]'), '')
        .trim()
        .replaceAll(RegExp(r'\s+'), '-');
    if (slug.isNotEmpty) {
      slugs.add(slug);
    }
  }
  return slugs;
}
