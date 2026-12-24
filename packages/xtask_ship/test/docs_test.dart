import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart' show changelogNames, manifestField;
import 'package:xtask_ship/src/vault/backend.dart' show MemoryVaultBackend;
import 'package:xtask_ship/xtask_ship.dart';
import 'package:yaml/yaml.dart';

import 'guide/sync_then_build.dart' as guide;
import 'support/verb_context.dart';

/// Documentation integrity checks for `packages/xtask_ship`:
/// - Every `xtask.yaml` block in `README.md` and `doc/*.md` passes
///   `runXtask(['--validate'])`.
/// - The "Sync, then build" example is the code in `test/guide/`, and what its
///   sync exports is what its build reads.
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

  /// The code of the examples: the files of `test/guide/`, below their marker,
  /// and `example/`. `dart analyze` checks all of them against the package.
  final examples = [
    for (final file
        in Directory('test/guide').listSync().whereType<File>().toList()
          ..sort((a, b) => a.path.compareTo(b.path)))
      file.readAsStringSync().split('// --- example\n').last,
    File('example/bin/xtask.dart').readAsStringSync(),
  ];

  List<String> dartBlocks(File page) => RegExp(
    r'^```dart\n(.*?)^```',
    multiLine: true,
    dotAll: true,
  ).allMatches(page.readAsStringSync()).map((match) => match[1]!).toList();

  test('every Dart block of the pages is code that is analyzed', () {
    for (final page in pages) {
      for (final block in dartBlocks(page)) {
        expect(examples, contains(block), reason: page.path);
      }
    }
  });

  test('every file of test/guide is on a page', () {
    final shown = pages.expand(dartBlocks).toSet();
    for (final example in examples) {
      expect(shown, contains(example));
    }
  });

  test("what a page's xtask.yaml runs, its Dart registers", () {
    for (final page in pages) {
      final content = page.readAsStringSync();
      final code = dartBlocks(page).join();
      for (final match in RegExp(
        r'^    do: (\S+)$',
        multiLine: true,
      ).allMatches(content)) {
        expect(code, contains("'${match[1]}':"), reason: page.path);
      }
    }
  });

  test('every verb has an example in Dart', () {
    final code = pages.expand(dartBlocks).join();
    for (final verb in [
      'appleBuildIpa',
      'appleBuildMacosPkg',
      'appleBuildMacosArchive',
      'appleNotarize',
      'appStoreUpload',
      'androidBuildBundle',
      'androidBuildApk',
      'googlePlayUpload',
      'windowsBuildMsix',
      'windowsBuildInstaller',
      'microsoftStoreUpload',
      'microsoftStoreCliUpload',
      'directReleaseUpload',
      'certsSync',
      'certsCheck',
      'appleDevicesRegister',
    ]) {
      expect(code, contains('$verb('), reason: verb);
    }
  });

  test("the README's quick start is the code in example/", () {
    final readme = File('README.md').readAsStringSync();
    for (final (language, path) in [
      ('dart', 'example/bin/xtask.dart'),
      ('yaml', 'example/xtask.yaml'),
    ]) {
      expect(
        readme,
        contains('```$language\n${File(path).readAsStringSync()}```'),
        reason: path,
      );
    }
  });

  test("the example's sync writes every file its build reads", () async {
    final root = Directory.systemTemp.createTempSync('xtask_ship_docs_');
    addTearDown(() => root.deleteSync(recursive: true));
    final backend = MemoryVaultBackend();
    await _seedVault(backend, guide.appStore);
    final log = <String>[];
    final context = testContext(root: root.path, logs: log);

    final code = await certsSync(
      CertSyncConfig.backend(
        backend: backend,
        passphrase: const InlineSecret('passphrase'),
        appleTargets: guide.certSync.appleTargets,
        exportDirectory: guide.certSync.exportDirectory,
      ),
      now: () => DateTime.utc(2026, 12),
    )(context);

    expect(code, ExitCode.success, reason: log.join('\n'));
    final signing = guide.iosApp.signing!;
    for (final source in [
      signing.certificateP12,
      signing.certificatePassword,
      ...signing.provisioningProfiles,
    ]) {
      final path = (source as FileSecret).path;
      expect(File(p.join(root.path, path)).existsSync(), isTrue, reason: path);
    }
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

/// What a sync with `readonly: false` would have left in the vault for
/// [target], with a certificate and profile under ids of Apple's making.
Future<void> _seedVault(
  VaultBackend backend,
  AppleCertSyncTarget target,
) async {
  final vault = CertVault(backend: backend, passphrase: 'passphrase');
  final type = target.certificateType.apiValue.toLowerCase();
  final certPath = CertVault.appleCertPath(type, 'QX7R2K9D4M');
  final p12Path = CertVault.appleP12Path(type, 'QX7R2K9D4M');
  final profilePath = CertVault.appleProfilePath(
    target.profileType.apiValue.toLowerCase(),
    target.bundleId,
  );
  for (final path in [certPath, p12Path, '$p12Path.pass', profilePath]) {
    await vault.writeBytes(path, Uint8List.fromList([1]));
  }
  await vault.writeMetadata(
    certPath,
    CertMetadata(
      id: 'QX7R2K9D4M',
      platform: VaultPlatform.apple,
      kind: VaultEntryKind.appleCertificate,
      identifier: target.bundleId,
      displayName: 'Apple Distribution',
      expiresAt: DateTime.utc(2027, 6),
      teamId: target.teamId,
      extra: {
        'certificateType': target.certificateType.apiValue,
        'p12Path': p12Path,
        'p12PassPath': '$p12Path.pass',
      },
    ),
  );
  await vault.writeMetadata(
    profilePath,
    CertMetadata(
      id: 'PROF',
      platform: VaultPlatform.apple,
      kind: VaultEntryKind.appleProfile,
      identifier: target.bundleId,
      displayName: target.profileName,
      expiresAt: DateTime.utc(2027, 6),
      teamId: target.teamId,
      extra: {
        'profileType': target.profileType.apiValue,
        'certificateId': 'QX7R2K9D4M',
      },
    ),
  );
}
