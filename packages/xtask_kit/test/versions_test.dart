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
}
