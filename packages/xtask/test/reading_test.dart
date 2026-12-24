/// The read-only view a project's own entry point asks in-process.
///
/// Imported from `package:xtask/xtask.dart` and nowhere deeper, because the
/// point of these functions is that a project can reach them: a test that
/// imported `src/` would pass the day the export went missing.
///
/// Every answer is held against what `--gate-members` says for the same file,
/// members and refusals both. The two are one implementation, and these tests
/// are what notices the day somebody makes them two again.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/src/cli.dart' show runCli;
import 'package:xtask/src/executables.dart';
import 'package:xtask/src/model.dart';
import 'package:xtask/src/process.dart';
import 'package:xtask/xtask.dart';

import 'helpers.dart';

void main() {
  late Directory root;

  setUp(() => root = tempRepo('reading'));

  void writeFile(String yaml) =>
      File(p.join(root.path, xtaskFileName)).writeAsStringSync(yaml);

  /// What `xtask --gate-members [gate]` prints and refuses, from [from].
  Future<({int code, List<String> out, List<String> err})> cli(
    String gate, {
    String? from,
  }) async {
    final out = <String>[];
    final err = <String>[];
    final code = await runCli(
      ['--gate-members', gate],
      workingDirectory: from ?? root.path,
      environment: const {},
      out: out.add,
      err: err.add,
      resolver: ExecutableResolver(
        environment: const {'PATH': '/bin'},
        windows: false,
        isRunnable: (_) => true,
      ),
      starter: SystemProcessStarter(),
    );
    return (code: code, out: out, err: err);
  }

  /// The refusal [gateMembers] throws for [gate], as a person reads it.
  String thrown(String gate, {String? from}) {
    try {
      gateMembers(gate, workingDirectory: from ?? root.path);
    } on XtaskFormatException catch (e) {
      return '$e';
    }
    fail('expected a refusal, got none');
  }

  const lake = '''
version: 1
gates: [check, ci-web]
tasks:
  zebra: {desc: cheap, gate: [check], run: [dart]}
  web: {desc: browser, gate: [ci-web], run: [dart]}
  alpha: {desc: slow, gate: [check, ci-web], run: [dart]}
''';

  group('findRoot', () {
    test('is the directory holding the file, found from below it', () {
      writeFile(lake);
      final deep = Directory(p.join(root.path, 'packages', 'lake'))
        ..createSync(recursive: true);
      expect(findRoot(deep.path), p.absolute(root.path));
    });

    test('and null where there is none, rather than a guess', () {
      expect(findRoot(root.path), isNull);
    });
  });

  group('gateMembers', () {
    test("answers what `--gate-members` prints, in the file's order", () async {
      writeFile(lake);
      final deep = Directory(p.join(root.path, 'sub'))..createSync();
      for (final gate in ['check', 'ci-web']) {
        final printed = await cli(gate, from: deep.path);
        expect(printed.code, ExitCode.success);
        expect(
          gateMembers(gate, workingDirectory: deep.path),
          printed.out,
          reason: 'the members of `$gate`',
        );
      }
      expect(gateMembers('check', workingDirectory: root.path), [
        'zebra',
        'alpha',
      ]);
    });

    group('refuses with the words `--gate-members` refuses with', () {
      Future<void> same(String gate) async {
        final printed = await cli(gate);
        expect(printed.code, ExitCode.invalidFile);
        expect(printed.out, isEmpty);
        expect(thrown(gate), printed.err.join('\n'));
      }

      test('when there is no file here or above', () async {
        await same('check');
        expect(thrown('check'), contains('no `$xtaskFileName`'));
      });

      test('when the file cannot be read', () async {
        writeFile(lake);
        final file = File(p.join(root.path, xtaskFileName));
        Process.runSync('chmod', ['000', file.path]);
        addTearDown(() => Process.runSync('chmod', ['644', file.path]));
        // Somebody for whom a mode is no obstacle reads it anyway, and then
        // there is no unreadable file to test.
        try {
          file.readAsStringSync();
          markTestSkipped('this user reads a file with mode 000');
          return;
        } on FileSystemException {
          // As intended.
        }
        await same('check');
        expect(thrown('check'), contains('cannot read'));
      }, testOn: '!windows');

      test('when the file does not parse', () async {
        writeFile('version: 1\ntasks:\n  a: {desc: x, colour: red}\n');
        await same('check');
      });

      test('when the gate set is not declared, with the near name', () async {
        writeFile(lake);
        await same('chek');
        expect(thrown('chek'), contains('did you mean `check`?'));
      });
    });
  });

  group('TaskInfo', () {
    test('answers for every key a task may carry', () {
      // Each key with what reads it back, and with a task below that sets it:
      // a key the parser takes and nothing here reads is a key a project's
      // entry cannot see.
      final getters = <String, Object? Function(TaskInfo)>{
        'desc': (task) => task.desc,
        'run': (task) => task.run,
        'do': (task) => task.verb,
        'args': (task) => task.args,
        'all': (task) => task.all,
        'each': (task) => task.each,
        'in': (task) => task.workingDirectory,
        'env': (task) => task.env,
        'env-required': (task) => task.envRequired,
        'env-unset': (task) => task.envUnset,
        'env-paths': (task) => task.envPaths,
        'needs': (task) => task.needs,
        'then': (task) => task.then,
        'gate': (task) => task.gate,
        'serial': (task) => task.serial,
        'interruptible': (task) => task.interruptible,
        'exclusive': (task) => task.exclusive,
        'alone': (task) => task.alone,
        'interactive': (task) => task.interactive,
        'platforms': (task) => task.platforms,
        'timeout': (task) => task.timeout,
        'unchanged': (task) => task.unchanged,
      };
      expect(getters.keys, unorderedEquals(taskKeys));

      writeFile(r'''
version: 1
gates: [check]
sets:
  pkgs: [packages/a]
  flags: {values: [--fast]}
tasks:
  each:
    desc: one per member
    gate: [check]
    args: [--output=none, $each]
    env: {MODE: strict}
    env-required: [CI]
    env-unset: [TEMP]
    env-paths: {CACHE: .dart_tool}
    exclusive: [repo]
    platforms: [linux]
    each: pkgs
    serial: true
    timeout: 30
    unchanged: pkgs
    run: [dart, format]
  all:
    desc: all at once
    alone: true
    all: flags
    in: packages/a
    interruptible: true
    run: [dart, analyze, $all]
  verb:
    desc: a verb
    do: remove
  server:
    desc: interactive
    interactive: true
    needs: [each]
    then: [verb]
    run: [dart, run]
''');
      final tasks = readTaskFile(workingDirectory: root.path).tasks.values;
      for (final MapEntry(:key, value: read) in getters.entries) {
        final said = tasks
            .map(read)
            .where(
              (value) => switch (value) {
                null || false => false,
                final List<Object?> list => list.isNotEmpty,
                final Map<Object?, Object?> map => map.isNotEmpty,
                _ => true,
              },
            );
        expect(said, isNotEmpty, reason: key);
      }
    });
  });

  group('readTaskFile and planMembers', () {
    test(
      'returns immutable metadata matching xtask.yaml from subdirectories',
      () {
        writeFile(r'''
version: 1
entry: tool/xtask.dart
env:
  SHARED: yes
gates: [check, empty-gate]
sets:
  pkgs: [packages/a]
  flags: {values: [--fast]}
tasks:
  fmt:
    desc: check formatting
    gate: [check]
    args: [--output=none, $each]
    env: {MODE: strict}
    env-required: [CI]
    env-unset: [TEMP]
    env-paths: {CACHE: .dart_tool}
    exclusive: [repo]
    platforms: [linux, macos]
    each: pkgs
    serial: true
    timeout: 30
    unchanged: pkgs
    run: [dart, format]
  bench:
    desc: timed check
    alone: true
    all: flags
    in: packages/a
    interruptible: true
    run: [dart, analyze, $all]
  clean:
    desc: clean dirs
    do: remove
  dev:
    desc: interactive server
    interactive: true
    needs: [fmt]
    then: [clean]
    run: [dart, run, bin/dev.dart]
  all:
    desc: gate composite
    needs: [fmt]
''');
        final sub = Directory(p.join(root.path, 'nested', 'dir'))
          ..createSync(recursive: true);

        final info = readTaskFile(workingDirectory: sub.path);
        expect(info.root, p.absolute(root.path));
        expect(info.path, p.join(info.root, xtaskFileName));
        expect(info.entry, 'tool/xtask.dart');
        expect(info.env, {'SHARED': 'yes'});
        expect(info.gates, ['check', 'empty-gate']);
        expect(info.sets, ['pkgs', 'flags']);
        expect(info.tasks.keys.toList(), [
          'fmt',
          'bench',
          'clean',
          'dev',
          'all',
        ]);

        final fmt = info.tasks['fmt']!;
        expect(fmt.desc, 'check formatting');
        expect(fmt.gate, ['check']);
        expect(fmt.args, ['--output=none', r'$each']);
        expect(fmt.env, {'MODE': 'strict'});
        expect(fmt.envRequired, ['CI']);
        expect(fmt.envUnset, ['TEMP']);
        expect(fmt.envPaths, {'CACHE': '.dart_tool'});
        expect(fmt.exclusive, ['repo']);
        expect(fmt.platforms, ['linux', 'macos']);
        expect(fmt.each, 'pkgs');
        expect(fmt.serial, isTrue);
        expect(fmt.timeout, 30);
        expect(fmt.unchanged, 'pkgs');
        expect(fmt.hasBody, isTrue);
        expect(fmt.run, ['dart', 'format']);
        expect(fmt.verb, isNull);
        expect(fmt.interactive, isFalse);

        final bench = info.tasks['bench']!;
        expect(bench.alone, isTrue);
        expect(bench.all, 'flags');
        expect(bench.workingDirectory, 'packages/a');
        expect(bench.interruptible, isTrue);

        final clean = info.tasks['clean']!;
        expect(clean.verb, 'remove');
        expect(clean.run, isNull);

        final dev = info.tasks['dev']!;
        expect(dev.interactive, isTrue);
        expect(dev.needs, ['fmt']);
        expect(dev.then, ['clean']);

        final composite = info.tasks['all']!;
        expect(composite.hasBody, isFalse);

        expect(() => info.gates.add('x'), throwsUnsupportedError);
        expect(() => info.sets.add('x'), throwsUnsupportedError);
        expect(() => info.env['X'] = 'y', throwsUnsupportedError);
        expect(() => info.tasks['x'] = fmt, throwsUnsupportedError);
        expect(() => fmt.gate.add('x'), throwsUnsupportedError);
        expect(() => fmt.platforms.add('windows'), throwsUnsupportedError);
        expect(() => fmt.args.add('x'), throwsUnsupportedError);
        expect(() => fmt.env['X'] = 'y', throwsUnsupportedError);
        expect(fmt.name, 'fmt');
        expect(fmt.hasBody, isTrue);
        expect(dev.name, 'dev');
        expect(dev.hasBody, isTrue);
        expect(composite.name, 'all');
        expect(composite.hasBody, isFalse);
        expect(() => fmt.envRequired.add('X'), throwsUnsupportedError);
        expect(() => fmt.envUnset.add('X'), throwsUnsupportedError);
        expect(() => fmt.envPaths['X'] = 'y', throwsUnsupportedError);
        expect(() => fmt.exclusive.add('x'), throwsUnsupportedError);
        expect(() => fmt.run!.add('z'), throwsUnsupportedError);
        expect(() => dev.needs.add('x'), throwsUnsupportedError);
        expect(() => dev.then.add('x'), throwsUnsupportedError);

        expect(planMembers('dev', workingDirectory: sub.path), [
          'fmt',
          'dev',
          'clean',
        ]);
        expect(planMembers('check', workingDirectory: sub.path), ['fmt']);
        expect(gateMembers('empty-gate', workingDirectory: sub.path), isEmpty);
        expect(
          () => planMembers('empty-gate', workingDirectory: sub.path),
          throwsA(isA<XtaskFormatException>()),
        );
      },
    );

    test(
      'throws XtaskFormatException on unknown task, cycle, or collision',
      () {
        writeFile('''
version: 1
gates: [dup]
tasks:
  dup: {desc: collides, run: [dart]}
  a: {desc: a, needs: [b], run: [dart]}
  b: {desc: b, needs: [a], run: [dart]}
''');
        expect(
          () => planMembers('missing', workingDirectory: root.path),
          throwsA(isA<XtaskFormatException>()),
        );
        expect(
          () => planMembers('a', workingDirectory: root.path),
          throwsA(isA<XtaskFormatException>()),
        );
        expect(
          () => planMembers('dup', workingDirectory: root.path),
          throwsA(isA<XtaskFormatException>()),
        );
        expect(
          () => readTaskFile(workingDirectory: tempRepo('no_xtask').path),
          throwsA(isA<XtaskFormatException>()),
        );
      },
    );
  });
}
