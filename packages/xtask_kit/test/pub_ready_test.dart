import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

void main() {
  late Directory root;
  late List<String> logged;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_kit_pub_ready_');
    logged = <String>[];
    addTearDown(() => root.deleteSync(recursive: true));
  });

  Directory makeValidPackage(
    String rel, {
    String name = 'demo',
    String ver = '1.2.0',
  }) {
    final dir = Directory(p.join(root.path, rel))..createSync(recursive: true);
    File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('''
name: $name
version: $ver
description: A well-formed test package.
environment:
  sdk: ^3.12.0
dependencies:
  path: ^1.9.1
''');
    File(p.join(dir.path, 'README.md')).writeAsStringSync('# $name\n');
    File(p.join(dir.path, 'LICENSE')).writeAsStringSync('MIT License\n');
    File(p.join(dir.path, 'CHANGELOG.md')).writeAsStringSync(
      '# Changelog\n\n## $ver\n\n- Initial release.\n',
    );
    return dir;
  }

  VerbContext context({
    List<String> args = const [],
    String? member,
    String? workingDirectory,
    int dryRunCode = 0,
    String dryRunStderr = '',
    List<List<String>>? capturedCommands,
  }) => VerbContext(
    args: args,
    env: const {},
    root: root.path,
    workingDirectory: workingDirectory ?? root.path,
    member: member,
    log: logged.add,
    start: (_, {workingDirectory}) async => ExitCode.success,
    collectWith:
        (
          argv, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
          timeout,
          stdin,
        }) async {
          capturedCommands?.add(argv);
          return (exitCode: dryRunCode, stdout: '', stderr: dryRunStderr);
        },
  );

  group('inspectPubPackage', () {
    test('accepts a valid package and respects LICENSE.md / LICENSE.txt', () {
      for (final license in ['LICENSE', 'LICENSE.md', 'LICENSE.txt']) {
        final dir = makeValidPackage('pkg_$license');
        File(p.join(dir.path, 'LICENSE')).deleteSync();
        File(p.join(dir.path, license)).writeAsStringSync('MIT\n');
        expect(inspectPubPackage(dir), isEmpty, reason: license);
      }
    });

    test('reports missing manifest, metadata, license, readme, changelog, '
        'and non-hosted deps', () {
      final missingDir = Directory(p.join(root.path, 'empty'))..createSync();
      expect(
        inspectPubPackage(missingDir).single.message,
        contains('pubspec.yaml'),
      );

      final broken = Directory(p.join(root.path, 'broken'))..createSync();
      File(p.join(broken.path, 'pubspec.yaml')).writeAsStringSync('''
name: broken
version: not_semver
description: "   "
publish_to: none
dependencies:
  local_dep:
    path: ../local_dep
  git_dep:
    git: https://example.com/repo.git
dependency_overrides:
  foo: ^1.0.0
''');
      final issues = inspectPubPackage(
        broken,
        label: 'broken',
      ).map((e) => e.toString()).join('\n');
      expect(issues, contains('invalid semver'));
      expect(issues, contains('description'));
      expect(issues, contains('publish_to: none'));
      expect(issues, contains('environment.sdk'));
      expect(issues, contains('uses `path:`'));
      expect(issues, contains('uses `git:`'));
      expect(issues, contains('dependency_overrides'));
      expect(issues, contains('README.md'));
      expect(issues, contains('license'));
      expect(issues, contains('CHANGELOG.md'));
    });

    test('checks changelog version heading and allows disabling checks', () {
      final dir = makeValidPackage('stale', ver: '2.0.0');
      File(p.join(dir.path, 'CHANGELOG.md')).writeAsStringSync('## 1.0.0\n');
      expect(
        inspectPubPackage(dir).single.message,
        contains('does not list version 2.0.0'),
      );
      expect(
        inspectPubPackage(
          dir,
          options: const PubReadyOptions(requireChangelogVersion: false),
        ),
        isEmpty,
      );
    });
  });

  group('checkPubReady & pubReady verb', () {
    test(
      'runs dry-run when static checks pass and fails on non-zero dry-run',
      () async {
        makeValidPackage('packages/a');
        final ran = <List<String>>[];
        expect(
          await checkPubReady(
            context(capturedCommands: ran),
            const ['packages/a'],
          ),
          ExitCode.success,
        );
        expect(ran, [
          ['dart', 'pub', 'publish', '--dry-run'],
        ]);
        expect(logged.last, contains('✓ packages/a is pub-ready'));

        logged.clear();
        expect(
          await checkPubReady(
            context(dryRunCode: 65, dryRunStderr: 'warning: missing homepage'),
            const ['packages/a'],
          ),
          ExitCode.taskFailed,
        );
        expect(logged.join('\n'), contains('warning: missing homepage'));
      },
    );

    test(
      'resolves targets from packages, args, member, and workingDirectory',
      () async {
        makeValidPackage('packages/one');
        makeValidPackage('packages/two');
        makeValidPackage('.');

        final explicit = pubReady(
          packages: const ['packages/one'],
          options: const PubReadyOptions(runDryRun: false),
        );
        expect(await explicit(context()), ExitCode.success);
        expect(logged, ['✓ packages/one is pub-ready']);

        logged.clear();
        final verb = pubReady(options: const PubReadyOptions(runDryRun: false));
        expect(
          await verb(context(args: const ['packages/one', 'packages/two'])),
          ExitCode.success,
        );
        expect(logged, [
          '✓ packages/one is pub-ready',
          '✓ packages/two is pub-ready',
        ]);

        logged.clear();
        expect(await verb(context(member: 'packages/one')), ExitCode.success);
        expect(logged, ['✓ packages/one is pub-ready']);

        logged.clear();
        expect(
          await verb(
            context(workingDirectory: p.join(root.path, 'packages', 'two')),
          ),
          ExitCode.success,
        );
        expect(logged, ['✓ packages/two is pub-ready']);

        logged.clear();
        expect(await verb(context()), ExitCode.success);
        expect(logged, ['✓ . is pub-ready']);
      },
    );

    test('handles non-string types, invalid sdk constraint, directory '
        'changelog, option toggles, empty list, and cancellation', () async {
      final dir = Directory(p.join(root.path, 'odd'))..createSync();
      File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('''
name: odd
version: 1.0
description: ok
environment:
  sdk: not a constraint
''');
      File(
        p.join(dir.path, 'CHANGELOG.md'),
      ).writeAsBytesSync(const [0xff, 0xfe]);
      File(p.join(dir.path, 'README.md')).writeAsStringSync('  ');
      File(p.join(dir.path, 'LICENSE')).writeAsStringSync('MIT');

      final issues = inspectPubPackage(dir).map((i) => i.message).join('\n');
      expect(issues, contains('`version:` in pubspec.yaml must be a string'));
      expect(issues, contains('invalid `environment.sdk` constraint'));
      expect(issues, contains('missing or empty README.md'));
      expect(issues, contains('cannot read CHANGELOG.md'));

      final relaxed = inspectPubPackage(
        dir,
        options: const PubReadyOptions(
          requireReadme: false,
          requireChangelog: false,
        ),
      );
      expect(relaxed.map((i) => i.message), hasLength(2));

      expect(await checkPubReady(context(), const []), ExitCode.invalidFile);
      makeValidPackage('packages/ok');
      final interruptedCtx = VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: logged.add,
        start: (_, {workingDirectory}) async => 0,
        isInterrupted: () => true,
      );
      expect(
        await checkPubReady(interruptedCtx, const ['packages/ok']),
        ExitCode.taskFailed,
      );
    });

    test('rejects escaping directory paths', () async {
      await expectLater(
        () => checkPubReady(context(), const ['../outside']),
        throwsException,
      );
    });

    test('validates package name, version whitespace, publish_to URL, '
        'changelog traversal, unexpected args, and flutter SDK', () async {
      final badDir = Directory(p.join(root.path, 'bad_pkg'))..createSync();
      File(p.join(badDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: Bad-Pkg!
version: " 1.0.0 "
publish_to: not-a-url
description: ok
environment:
  sdk: ^3.12.0
''');
      File(p.join(badDir.path, 'README.md')).writeAsStringSync('# hi\n');
      File(p.join(badDir.path, 'LICENSE')).writeAsStringSync('MIT\n');
      final issues = inspectPubPackage(
        badDir,
        options: const PubReadyOptions(changelog: '../CHANGELOG.md'),
      ).map((i) => i.message).join('\n');
      expect(issues, contains('invalid package `name:`'));
      expect(issues, contains('must not have surrounding whitespace'));
      expect(issues, contains('invalid `publish_to:` URL'));
      expect(issues, contains('invalid changelog path'));

      expect(
        await pubReady(packages: const ['bad_pkg'])(context(args: ['extra'])),
        ExitCode.invalidFile,
      );
      expect(
        await pubReady()(context(args: ['--bad'])),
        ExitCode.invalidFile,
      );

      final flDir = makeValidPackage(
        'flutter_pkg',
        name: 'flutter_pkg',
        ver: '1.0.0',
      );
      File(p.join(flDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: flutter_pkg
version: 1.0.0
description: Flutter plugin test.
environment:
  sdk: ^3.12.0
dependencies:
  flutter:
    sdk: flutter
''');
      final commands = <List<String>>[];
      expect(
        await checkPubReady(
          context(capturedCommands: commands),
          const ['flutter_pkg'],
        ),
        ExitCode.success,
      );
      expect(commands.single, ['flutter', 'pub', 'publish', '--dry-run']);
    });
  });
}
