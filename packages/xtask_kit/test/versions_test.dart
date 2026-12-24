import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

void main() {
  late Directory root;
  late List<String> logged;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_kit_versions_');
    logged = <String>[];
    addTearDown(() => root.deleteSync(recursive: true));
  });

  VerbContext context([List<String> args = const []]) => VerbContext(
    args: args,
    env: const {},
    root: root.path,
    workingDirectory: root.path,
    log: logged.add,
    start: (_, {workingDirectory}) async => 0,
  );

  void writeFile(String rel, String content) => File(p.join(root.path, rel))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(content);

  String readFile(String rel) =>
      File(p.join(root.path, rel)).readAsStringSync();

  test(
    'nextVersion and parseNextVersion compute bumps and explicit versions',
    () {
      expect(
        nextVersion(Version.parse('1.2.3'), VersionBump.patch).toString(),
        '1.2.4',
      );
      expect(
        nextVersion(Version.parse('1.2.3'), VersionBump.minor).toString(),
        '1.3.0',
      );
      expect(
        nextVersion(Version.parse('1.2.3'), VersionBump.major).toString(),
        '2.0.0',
      );
      expect(parseNextVersion('1.2.3-dev.1', 'patch').toString(), '1.2.3');
      expect(parseNextVersion('1.2.3', '3.0.0-rc.1').toString(), '3.0.0-rc.1');
    },
  );

  test('a relative bump counts an integer build number up', () {
    expect(parseNextVersion('1.2.3+45', 'patch').toString(), '1.2.4+46');
    expect(parseNextVersion('1.2.3+45', 'minor').toString(), '1.3.0+46');
    expect(parseNextVersion('1.2.3+45', 'major').toString(), '2.0.0+46');
    expect(parseNextVersion('1.2.3-dev.1+4', 'patch').toString(), '1.2.3+5');
    expect(
      nextVersion(Version.parse('1.2.3+9'), VersionBump.patch).toString(),
      '1.2.4+10',
    );
    expect(parseNextVersion('1.2.3+45', '2.0.0').toString(), '2.0.0');
    expect(parseNextVersion('1.2.3+abc', '2.0.0+7').toString(), '2.0.0+7');
  });

  test('a relative bump refuses a build number it cannot count', () async {
    for (final version in ['1.2.3+abc', '1.2.3+1.2']) {
      final manifest = 'name: app\nversion: $version\n';
      writeFile('app/pubspec.yaml', manifest);

      expect(
        await applyVersionBump(context(), packages: ['app'], spec: 'patch'),
        ExitCode.invalidFile,
        reason: version,
      );
      expect(logged.last, contains('name the next version'), reason: version);
      expect(readFile('app/pubspec.yaml'), manifest);
    }
  });

  test(
    'a `version:` with whitespace around it is refused, as pub does',
    () async {
      const manifest = 'name: app\nversion: " 1.2.3"\n';
      writeFile('app/pubspec.yaml', manifest);

      expect(
        await verifyVersions(context(), packages: ['app']),
        ExitCode.invalidFile,
      );
      expect(logged.join('\n'), contains('surrounding whitespace'));

      logged.clear();
      expect(
        await applyVersionBump(context(), packages: ['app'], spec: 'patch'),
        ExitCode.invalidFile,
      );
      expect(logged.join('\n'), contains('surrounding whitespace'));
      expect(readFile('app/pubspec.yaml'), manifest);
    },
  );

  test('updatePubspecVersion preserves comments, BOM, CRLF, and updates '
      'internal constraints', () {
    const crlfSource =
        '\uFEFF# Header comment\r\n'
        'name: app\r\n'
        'version: 1.0.0 # inline\r\n'
        'dependencies:\r\n'
        '  core: ^1.0.0 # sibling\r\n'
        '  path: ^1.9.0\r\n';
    final updated = updatePubspecVersion(
      crlfSource,
      '1.1.0',
      dependencyConstraints: const {'core': '^1.1.0'},
    );
    expect(
      updated,
      '\uFEFF# Header comment\r\n'
      'name: app\r\n'
      'version: 1.1.0 # inline\r\n'
      'dependencies:\r\n'
      '  core: ^1.1.0 # sibling\r\n'
      '  path: ^1.9.0\r\n',
    );
  });

  test('checkVersions & bumpVersions synchronize packages, extra files, and '
      'changelog atomically', () async {
    writeFile('packages/core/pubspec.yaml', '''
name: core
version: 1.0.0
environment:
  sdk: ^3.12.0
''');
    writeFile(
      'packages/core/CHANGELOG.md',
      '# Changelog\n\n## 1.0.0\n\n- Init.\n',
    );
    writeFile('packages/app/pubspec.yaml', '''
name: app
version: 1.0.0
environment:
  sdk: ^3.12.0
dependencies:
  core: ^1.0.0
''');
    writeFile(
      'packages/app/CHANGELOG.md',
      '# Changelog\n\n## 1.0.0\n\n- Init.\n',
    );
    writeFile(
      'packages/app/lib/src/version.dart',
      "const appVersion = '1.0.0';\n",
    );
    writeFile(
      'vscode/package.json',
      '{\n  "name": "ext",\n  "version": "1.0.0"\n}\n',
    );

    final extras = [
      VersionFile.dartConst(
        'packages/app/lib/src/version.dart',
        name: 'appVersion',
      ),
      VersionFile.jsonVersion('vscode/package.json'),
    ];
    const packages = ['packages/core', 'packages/app'];

    expect(
      await checkVersions(
        packages: packages,
        extraFiles: extras,
      )(context(['1.0.0'])),
      ExitCode.success,
    );

    expect(
      await bumpVersions(
        packages: packages,
        extraFiles: extras,
        updateChangelog: true,
      )(context(['minor'])),
      ExitCode.success,
    );

    expect(readFile('packages/core/pubspec.yaml'), contains('version: 1.1.0'));
    expect(readFile('packages/app/pubspec.yaml'), contains('core: ^1.1.0'));
    expect(
      readFile('packages/app/lib/src/version.dart'),
      "const appVersion = '1.1.0';\n",
    );
    expect(readFile('vscode/package.json'), contains('"version": "1.1.0"'));
    expect(readFile('packages/core/CHANGELOG.md'), contains('## 1.1.0'));

    expect(
      await checkVersions(packages: packages, extraFiles: extras)(context()),
      ExitCode.success,
    );

    // Atomic refusal if an extra file is missing: pubspecs stay at 1.1.0.
    expect(
      await applyVersionBump(
        context(),
        packages: packages,
        spec: 'major',
        extraFiles: [VersionFile.jsonVersion('missing/package.json')],
      ),
      ExitCode.invalidFile,
    );
    expect(readFile('packages/core/pubspec.yaml'), contains('version: 1.1.0'));
  });

  test('supports hosted map dependencies, range quoting, changelog fallback, '
      'and rejects path escapes or extra CLI args', () async {
    const hostedPubspec = '''
name: app
version: 1.0.0
environment:
  sdk: ^3.12.0
dependencies:
  core:
    hosted: https://pub.internal
    version: ^1.0.0
''';
    expect(
      updatePubspecVersion(
        hostedPubspec,
        '1.1.0',
        dependencyConstraints: const {'core': '>=1.1.0 <2.0.0'},
      ),
      contains("version: '>=1.1.0 <2.0.0'"),
    );

    writeFile('packages/core/pubspec.yaml', '''
name: core
version: 1.0.0
environment:
  sdk: ^3.12.0
''');
    writeFile('packages/app/pubspec.yaml', '''
name: app
version: 1.0.0
environment:
  sdk: ^3.12.0
dependencies:
  core:
    hosted: https://pub.internal
    version: ^1.2.0
''');
    const packages = ['packages/core', 'packages/app'];
    expect(
      await verifyVersions(context(), packages: packages),
      ExitCode.taskFailed,
    );

    expect(
      await checkVersions(packages: packages)(
        context(['--expected', '1.0.0', 'extra']),
      ),
      ExitCode.invalidFile,
    );
    expect(
      await bumpVersions(packages: packages, spec: 'minor')(context(['extra'])),
      ExitCode.invalidFile,
    );

    writeFile('packages/app/pubspec.yaml', hostedPubspec);
    writeFile('packages/core/CHANGELOG.md', 'Initial notes without h1.\n');
    writeFile('packages/app/CHANGELOG.md', 'App notes.\n');
    expect(
      await applyVersionBump(
        context(),
        packages: packages,
        spec: '1.1.0',
        updateChangelog: true,
        changelog: '../../outside.md',
      ),
      ExitCode.invalidFile,
    );

    expect(
      await applyVersionBump(
        context(),
        packages: packages,
        spec: '1.1.0',
        updateChangelog: true,
      ),
      ExitCode.success,
    );
    expect(readFile('packages/app/pubspec.yaml'), contains('version: ^1.1.0'));
    expect(
      readFile('packages/core/CHANGELOG.md'),
      startsWith('## 1.1.0\n\nInitial notes'),
    );
    expect(
      () => VersionFile.dartConst('a.dart', name: '1bad'),
      throwsArgumentError,
    );
  });

  test('handles map dep version before source, compound ranges, newline '
      'rejection, dartConst variants, Keep-a-Changelog preamble, verify/bump '
      'guards, and rollback', () async {
    const depBeforeSource = '''
name: app
version: 1.0.0
environment:
  sdk: ^3.12.0
dependencies:
  dep_a:
    version: ^1.0.0
    path: ../dep_a
  dep_b:
    hosted: https://pub.internal
    version: ^1.0.0
''';
    final updatedDeps = updatePubspecVersion(
      depBeforeSource,
      '1.2.0',
      dependencyConstraints: const {
        'dep_a': '>=1.2.0 <2.0.0',
        'dep_b': '>=1.2.0 <2.0.0',
      },
    );
    expect(updatedDeps, contains('version: ^1.0.0\n    path: ../dep_a'));
    expect(
      updatedDeps,
      contains("hosted: https://pub.internal\n    version: '>=1.2.0 <2.0.0'"),
    );

    const compoundUnquoted = '''
name: app
version: 1.0.0
environment:
  sdk: ^3.12.0
dependencies:
  core: ^1.0.0 <2.0.0 # bound
''';
    expect(
      updatePubspecVersion(
        compoundUnquoted,
        '1.2.0',
        dependencyConstraints: const {'core': '^1.2.0'},
      ),
      contains('core: ^1.2.0 # bound'),
    );

    expect(
      () => updatePubspecVersion(depBeforeSource, '1.0.0\nspoof: 1'),
      throwsFormatException,
    );
    expect(
      () => updatePubspecVersion(
        depBeforeSource,
        '1.0.0',
        dependencyConstraints: const {'dep_b': '^1.0.0\nspoof: 1'},
      ),
      throwsArgumentError,
    );

    writeFile('packages/a/pubspec.yaml', '''
name: a
version: 1.0.0
environment:
  sdk: ^3.12.0
''');
    writeFile('packages/b/pubspec.yaml', '''
name: b
version: 2.0.0
environment:
  sdk: ^3.12.0
''');
    expect(
      await applyVersionBump(
        context(),
        packages: const ['packages/a', 'packages/b'],
        spec: 'minor',
      ),
      ExitCode.invalidFile,
    );

    // Verify 0-group regex, mismatch, and invalid extraFile path in
    // verifyVersions.
    writeFile('packages/a/lib/ver.dart', '''
// const version = '0.0.0';
static const String version = "1.0.0";
''');
    final dartFile = VersionFile.dartConst('packages/a/lib/ver.dart');
    expect(
      await verifyVersions(
        context(),
        packages: const ['packages/a'],
        extraFiles: [dartFile],
      ),
      ExitCode.success,
    );
    expect(
      await verifyVersions(
        context(),
        packages: const ['packages/a'],
        extraFiles: [
          VersionFile(
            path: 'packages/a/lib/ver.dart',
            pattern: RegExp('1.0.0'),
            format: (v) => v,
          ),
        ],
      ),
      ExitCode.taskFailed,
    );
    await expectLater(
      () => verifyVersions(
        context(),
        packages: const ['packages/a'],
        extraFiles: [
          VersionFile(
            path: '../outside.dart',
            pattern: RegExp('(.*)'),
            format: (v) => v,
          ),
        ],
      ),
      throwsException,
    );

    writeFile('packages/a/CHANGELOG.md', '''
# Changelog

All notable changes are documented here.

## [1.0.0] - 2026-01-01

- Initial.
''');
    expect(
      await applyVersionBump(
        context(),
        packages: const ['packages/a'],
        spec: 'minor',
        extraFiles: [dartFile],
        updateChangelog: true,
      ),
      ExitCode.success,
    );
    expect(
      readFile('packages/a/lib/ver.dart'),
      contains(
        "// const version = '0.0.0';\n"
        'static const String version = "1.1.0";',
      ),
    );
    expect(
      readFile('packages/a/CHANGELOG.md'),
      startsWith(
        '# Changelog\n\nAll notable changes are documented here.\n\n'
        '## 1.1.0\n\n## [1.0.0]',
      ),
    );

    // Rollback test when an extra file exists and is readable, but cannot be
    // written (chmod 444 on non-root POSIX).
    if (!Platform.isWindows) {
      final roFile = File(p.join(root.path, 'packages', 'a', 'ro_ver.dart'))
        ..writeAsStringSync("const version = '1.1.0';\n");
      Process.runSync('chmod', ['444', roFile.path]);
      addTearDown(() => Process.runSync('chmod', ['644', roFile.path]));
      var canStillWrite = false;
      try {
        roFile.writeAsStringSync("const version = '1.1.0';\n");
        canStillWrite = true;
      } on FileSystemException {
        canStillWrite = false;
      }
      if (!canStillWrite) {
        final beforePubspec = readFile('packages/a/pubspec.yaml');
        expect(
          await applyVersionBump(
            context(),
            packages: const ['packages/a'],
            spec: '1.2.0',
            extraFiles: [
              VersionFile.dartConst('packages/a/ro_ver.dart'),
            ],
          ),
          ExitCode.taskFailed,
        );
        expect(readFile('packages/a/pubspec.yaml'), beforePubspec);
      }
    }
  });
}
