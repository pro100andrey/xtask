import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/src/bodies.dart';
import 'package:xtask/src/context.dart';
import 'package:xtask/src/errors.dart';
import 'package:xtask/src/executables.dart';
import 'package:xtask/src/exit_codes.dart';
import 'package:xtask/src/model.dart';
import 'package:xtask/src/parse.dart';

import 'helpers.dart';

void main() {
  group('a set is read again when its task is about to run', () {
    test('because a task before it may have made the files', () {
      // The whole reason there is no cache by default. A run that answered
      // from memory would hand the second task what the tree looked like
      // before the first one touched it.
      final root = tempRepo('reread');
      final resolver = BodyResolver(
        root: root.path,
        resolver: ExecutableResolver(
          environment: const {'PATH': '/bin'},
          windows: false,
          isRunnable: (_) => true,
        ),
        sets: const {
          'built': GlobSet(include: ['build/*.o'], exclude: []),
        },
      );
      const task = Task(
        name: 'link',
        desc: 'x',
        body: RunBody(['ld']),
        all: 'built',
        args: [r'$all'],
      );

      File(p.join(root.path, 'build', 'a.o'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
      expect(resolver.resolveTask(task).single.arguments, ['build/a.o']);

      File(p.join(root.path, 'build', 'b.o')).writeAsStringSync('');
      expect(
        resolver.resolveTask(task).single.arguments,
        ['build/a.o', 'build/b.o'],
        reason: 'the run answered from memory',
      );
    });

    test('and only a dry run, which runs nothing, may remember it', () {
      final root = tempRepo('cached');
      final resolver = BodyResolver(
        root: root.path,
        resolver: ExecutableResolver(
          environment: const {'PATH': '/bin'},
          windows: false,
          isRunnable: (_) => true,
        ),
        sets: const {
          'built': GlobSet(include: ['build/*.o'], exclude: []),
        },
        cacheSets: true,
      );
      const task = Task(
        name: 'link',
        desc: 'x',
        body: RunBody(['ld']),
        all: 'built',
        args: [r'$all'],
      );

      File(p.join(root.path, 'build', 'a.o'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
      expect(resolver.resolveTask(task).single.arguments, ['build/a.o']);

      File(p.join(root.path, 'build', 'b.o')).writeAsStringSync('');
      expect(
        resolver.resolveTask(task).single.arguments,
        ['build/a.o'],
        reason: 'nothing ran between the two, so nothing could have changed',
      );
    });
  });

  late Directory root;

  setUp(() => root = tempRepo('resolution'));

  ExecutableResolver posix() => ExecutableResolver(
    environment: const {'PATH': '/bin'},
    windows: false,
    isRunnable: (path) => !p.basename(path).startsWith('missing'),
  );

  ExecutableResolver windowsShims() => ExecutableResolver(
    environment: const {'PATH': r'C:\bin', 'PATHEXT': '.BAT'},
    windows: true,
    isRunnable: (path) => path.toLowerCase().endsWith('.bat'),
  );

  /// Everything one task comes to, resolved.
  ///
  /// A whole `Executor`, a fake process starter and a plan used to stand
  /// between a test and this answer — for facts that are about neither.
  List<Resolved> resolve(
    String yaml,
    String task, {
    ExecutableResolver? resolver,
    Map<String, Verb> verbs = const {},
    Map<String, String> environment = const {},
    List<String> passed = const [],
  }) {
    final file = parseXtaskFile(yaml);
    return BodyResolver(
      root: root.path,
      resolver: resolver ?? posix(),
      sets: file.sets,
      verbs: verbs,
      environment: environment,
      passedThrough: (task: task, arguments: passed),
    ).resolveTask(file.tasks[task]!);
  }

  group('a task comes to a list of bodies', () {
    test('one, for an ordinary `run:`', () {
      final bodies = resolve(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart, analyze]}\n',
        'a',
      );
      final body = bodies.single as ResolvedProcess;
      expect(body.executable, '/bin/dart');
      expect(body.arguments, ['analyze']);
      expect(body.workingDirectory, root.path);
      expect(body.member, isNull);
    });

    test("one per member under `each:`, in the set's order", () {
      final bodies = resolve(
        'version: 1\n'
            'sets:\n  pkgs: [one, two]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}'
            '\n',
        'a',
      );
      expect(bodies.map((b) => b.member), ['one', 'two']);
      expect(
        bodies.map((b) => b.workingDirectory),
        [p.join(root.path, 'one'), p.join(root.path, 'two')],
      );
    });

    test('and NONE for a task with no body, not a special case', () {
      // An empty list says "nothing of its own" without the caller needing to
      // ask a second question about the body.
      expect(
        resolve(
          'version: 1\ntasks:\n'
              '  c: {desc: x, needs: [d]}\n'
              '  d: {desc: y, run: [dart]}\n',
          'c',
        ),
        isEmpty,
      );
    });

    test('a verb is found and not called', () {
      var called = false;
      final body =
          resolve(
                'version: 1\ntasks:\n  a: {desc: x, do: regen}\n',
                'a',
                verbs: {
                  'regen': (_) async {
                    called = true;
                    return 0;
                  },
                },
              ).single
              as ResolvedVerb;
      expect(body.verb, 'regen');
      expect(called, isFalse, reason: 'resolving is not running');
    });

    test('and a verb is given the three sources in one list, in order', () {
      // Asked of the document by a reviewer and answerable only here: `args:`,
      // then the expanded `all:`, then whatever the command line passed
      // after `--`. A verb is reached by `--` exactly as a process is, and
      // nothing said so — `VerbContext.args` was documented as the first two.
      for (final member in ['pkg/a', 'pkg/b']) {
        Directory(p.join(root.path, member)).createSync(recursive: true);
      }
      final body =
          resolve(
                'version: 1\n'
                    'sets:\n  packages:\n    include: [pkg/*]\n'
                    'tasks:\n'
                    r'  a: {desc: x, do: regen, args: [--first, $all], '
                    'all: packages}\n',
                'a',
                verbs: {'regen': (_) async => 0},
                passed: ['--last'],
              ).single
              as ResolvedVerb;
      expect(body.arguments, ['--first', 'pkg/a', 'pkg/b', '--last']);
    });
  });

  group('everything that makes a task unrunnable is found here', () {
    Matcher refused(int code, Object message) => throwsA(
      isA<RunFailure>()
          .having((f) => f.code, 'code', code)
          .having((f) => f.message, 'message', message),
    );

    test('an unset `env-required`, before anything else', () {
      expect(
        () => resolve(
          'version: 1\ntasks:\n'
              '  web: {desc: x, env-required: [CHROMEDRIVER], run: [dart]}\n',
          'web',
        ),
        refused(ExitCode.taskFailed, contains('CHROMEDRIVER')),
      );
    });

    test('an `in:` that is a link leading outside the repository', () {
      // What the file wrote is fine; what this machine has there is not. The
      // written fence is lexical, so a directory inside the root that links
      // to one outside it passed it and ran a body wherever the link points.
      final outside = Directory.systemTemp.createTempSync('xtask_outside_');
      addTearDown(() => outside.deleteSync(recursive: true));
      Link(p.join(root.path, 'out')).createSync(outside.path);
      expect(
        () => resolve(
          'version: 1\ntasks:\n  a: {desc: x, in: out, run: [dart]}\n',
          'a',
        ),
        refused(ExitCode.invalidFile, contains('it is a link')),
      );
    }, testOn: '!windows');

    test('a program nothing on PATH answers to', () {
      expect(
        () => resolve(
          'version: 1\ntasks:\n  a: {desc: x, run: [missing-tool]}\n',
          'a',
        ),
        refused(
          ExitCode.missingTool,
          allOf(startsWith('task `a`: '), contains('missing-tool')),
        ),
      );
    });

    test('a verb this project did not register', () {
      expect(
        () => resolve('version: 1\ntasks:\n  a: {desc: x, do: ghost}\n', 'a'),
        refused(ExitCode.invalidFile, contains('ghost')),
      );
    });

    test('a set that does not exist', () {
      expect(
        () => resolve(
          'version: 1\ntasks:\n'
              r'  a: {desc: x, each: absent, in: $each, run: [dart]}'
              '\n',
          'a',
        ),
        refused(ExitCode.invalidFile, contains('absent')),
      );
    });

    test('a set that expands to nothing', () {
      expect(
        () => resolve(
          'version: 1\n'
              'sets:\n  pkgs:\n    include: [packages/*]\n'
              'tasks:\n  a: {desc: x, each: pkgs, in: \$each, run: [dart]}\n',
          'a',
        ),
        refused(ExitCode.invalidFile, contains('cannot run')),
      );
    });

    test('`in:` composed out of a value that leaves the repository', () {
      // The hole `values:` opened: those members are deliberately NOT asked
      // whether they stay inside, because they are not paths — and
      // `in: sub/$each` composes one out of them, after the only gate. A
      // flavour of `../../../etc` ran a body in `/etc` and answered 0,
      // through the shape doc/reference.md recommends.
      expect(
        () => resolve(
          'version: 1\n'
              "sets:\n  f:\n    values: ['../../../../etc']\n"
              'tasks:\n'
              r'  a: {desc: x, each: f, in: sub/$each, run: [pwd]}'
              '\n',
          'a',
        ),
        refused(ExitCode.invalidFile, contains('reaches outside')),
      );
    });

    test('`in:` that leaves the repository', () {
      // Nothing checked this until now: `in: ../..` started a body two levels
      // above the root and the run answered 0.
      for (final where in ['../..', '/etc']) {
        expect(
          () => resolve(
            'version: 1\ntasks:\n'
                '  a: {desc: x, in: "$where", run: [dart]}\n',
            'a',
          ),
          refused(ExitCode.invalidFile, contains('reaches outside')),
          reason: where,
        );
      }
    });

    test(r'`in: $each` with no `each:`, if the model is hand-built', () {
      // The parser refuses this shape now, one step earlier and with the line
      // — so the only way here is a model assembled in code. The check stays
      // because the resolver is a public seam and must not read a member that
      // is not there.
      expect(
        () =>
            BodyResolver(
              root: root.path,
              resolver: posix(),
            ).resolveTask(
              const Task(
                name: 'a',
                desc: 'x',
                body: RunBody(['dart']),
                workingDirectory: r'$each',
              ),
            ),
        refused(ExitCode.invalidFile, contains(r'$each')),
      );
    });
  });

  group('the batch-shim rule, without a run to reach it through', () {
    // Seven whole executions used to stand between this suite and a check on
    // a seven-element set.
    test('every character cmd.exe acts on is refused', () {
      for (final bad in [
        'a&b',
        'a|b',
        'a<b',
        'a>b',
        'a^b',
        'a(b',
        'a)b',
        '%PATH%',
      ]) {
        expect(
          () => resolve(
            'version: 1\ntasks:\n  a: {desc: x, run: [dart, "$bad"]}\n',
            'a',
            resolver: windowsShims(),
          ),
          throwsA(isA<RunFailure>()),
          reason: bad,
        );
      }
    });

    test('and an ordinary argument to a shim goes through the shell', () {
      final body =
          resolve(
                'version: 1\ntasks:\n  a: {desc: x, run: [dart, analyze]}\n',
                'a',
                resolver: windowsShims(),
              ).single
              as ResolvedProcess;
      expect(body.runInShell, isTrue);
      expect(body.executable, r'C:\bin\dart.BAT');
    });

    test('while the same task on POSIX starts no shell', () {
      final body =
          resolve(
                'version: 1\ntasks:\n  a: {desc: x, run: [dart, "a&b"]}\n',
                'a',
              ).single
              as ResolvedProcess;
      expect(body.runInShell, isFalse);
      expect(body.arguments, ['a&b']);
    });
  });

  group('what a command line adds', () {
    test('lands after `args:` and the expanded `all:`', () {
      File(p.join(root.path, 'a.dart')).writeAsStringSync('');
      final body =
          resolve(
                'version: 1\n'
                    'sets:\n  src:\n    include: ["*.dart"]\n'
                    'tasks:\n'
                    r'  a: {desc: x, run: [dart, format], args: [--fix, $all],'
                    ' all: src}\n',
                'a',
                passed: ['--line-length', '100'],
              ).single
              as ResolvedProcess;
      expect(body.arguments, [
        'format',
        '--fix',
        'a.dart',
        '--line-length',
        '100',
      ]);
    });

    test('and reaches only the task that was named', () {
      final file = parseXtaskFile(
        'version: 1\ntasks:\n'
        '  install: {desc: a, run: [dart, pub, get]}\n'
        '  test: {desc: b, needs: [install], run: [dart, test]}\n',
      );
      final bodies = BodyResolver(
        root: root.path,
        resolver: posix(),
        sets: file.sets,
        passedThrough: (task: 'test', arguments: ['-n', 'x']),
      );
      expect(
        (bodies.resolveTask(file.tasks['install']!).single as ResolvedProcess)
            .arguments,
        ['pub', 'get'],
      );
      expect(
        (bodies.resolveTask(file.tasks['test']!).single as ResolvedProcess)
            .arguments,
        ['test', '-n', 'x'],
      );
    });
  });

  group('`all:` puts its members where the marker stands', () {
    test('in the middle of argv, which `argv-from:` could not do', () {
      // The whole reason the key changed: a set could only ever be appended,
      // so `cp <files> dest/` was unwritable.
      for (final name in ['a.dart', 'b.dart']) {
        File(p.join(root.path, name)).writeAsStringSync('');
      }
      final body = resolve(
        'version: 1\n'
            'sets:\n  src:\n    include: ["*.dart"]\n'
            'tasks:\n'
            r'  a: {desc: x, all: src, run: [cp, $all, dest/]}'
            '\n',
        'a',
      ).single;
      expect(
        (body as ResolvedProcess).arguments,
        ['a.dart', 'b.dart', 'dest/'],
      );
    });

    test('and in `args:`, which is where a verb reads them', () {
      File(p.join(root.path, 'a.dart')).writeAsStringSync('');
      final body = resolve(
        'version: 1\n'
            'sets:\n  src:\n    include: ["*.dart"]\n'
            'tasks:\n'
            r'  a: {desc: x, do: v, all: src, args: [--in, $all]}'
            '\n',
        'a',
        verbs: {'v': (_) async => 0},
      ).single;
      expect(body.arguments, ['--in', 'a.dart']);
    });
  });

  group('a marker in `env:` is a value like any other', () {
    test(r'$each is substituted there too', () {
      // Left out, `env: {FLAVOR: $each}` reached the child as the literal
      // text `$each` — accepted by every check and wrong in the one place
      // nobody looks.
      final bodies = resolve(
        'version: 1\n'
            'sets:\n  f:\n    values: [dev, prod]\n'
            'tasks:\n'
            r'  a: {desc: x, each: f, env: {FLAVOR: $each}, run: [b, $each]}'
            '\n',
        'a',
      );
      expect(
        bodies.map((b) => b.environment['FLAVOR']),
        ['dev', 'prod'],
      );
    });

    test(r'and $all is refused, because one value is not a list', () {
      expect(
        () => parseXtaskFile(
          'version: 1\n'
          'sets:\n  s: [a]\n'
          'tasks:\n'
          r'  a: {desc: x, all: s, env: {LIST: $all}, run: [b, $all]}'
          '\n',
        ),
        throwsA(isA<XtaskFormatException>()),
      );
    });
  });

  group('a member the program would read as an option', () {
    Matcher refused(int code, Object message) => throwsA(
      isA<RunFailure>()
          .having((f) => f.code, 'code', code)
          .having((f) => f.message, 'message', message),
    );

    test('is refused, and told where the operands begin', () {
      // A repository may hold a file called `-n.dart` and a glob will find
      // it. Handed over bare it is not a path to the program, it is `-n`.
      for (final name in ['-n.dart', 'ok.dart']) {
        File(p.join(root.path, name)).writeAsStringSync('');
      }
      expect(
        () => resolve(
          'version: 1\n'
              'sets:\n  src:\n    include: ["*.dart"]\n'
              'tasks:\n'
              r'  a: {desc: x, all: src, run: [fmt, $all]}'
              '\n',
          'a',
        ),
        refused(ExitCode.invalidFile, contains('says its operands begin')),
      );
    });

    test('in `args:` as well, which is argv too', () {
      // Looking only at `run:` skipped the check for the very shape it was
      // written for: the schema says `all:` replaces the marker in `run:` OR
      // `args:`.
      for (final name in ['-n.dart', 'ok.dart']) {
        File(p.join(root.path, name)).writeAsStringSync('');
      }
      expect(
        () => resolve(
          'version: 1\n'
              'sets:\n  src:\n    include: ["*.dart"]\n'
              'tasks:\n'
              r'  a: {desc: x, all: src, run: [fmt], args: [$all]}'
              '\n',
          'a',
        ),
        refused(ExitCode.invalidFile, contains('-n.dart')),
      );
    });

    test('and the `--` may be in `args:` too', () {
      for (final name in ['-n.dart', 'ok.dart']) {
        File(p.join(root.path, name)).writeAsStringSync('');
      }
      expect(
        () => resolve(
          'version: 1\n'
              'sets:\n  src:\n    include: ["*.dart"]\n'
              'tasks:\n'
              r'  a: {desc: x, all: src, run: [fmt], args: [--, $all]}'
              '\n',
          'a',
        ),
        returnsNormally,
      );
    });

    test('and a literal `--` before the marker is the answer', () {
      for (final name in ['-n.dart', 'ok.dart']) {
        File(p.join(root.path, name)).writeAsStringSync('');
      }
      final body = resolve(
        'version: 1\n'
            'sets:\n  src:\n    include: ["*.dart"]\n'
            'tasks:\n'
            r'  a: {desc: x, all: src, run: [fmt, --, $all]}'
            '\n',
        'a',
      ).single;
      expect(
        (body as ResolvedProcess).arguments,
        ['--', '-n.dart', 'ok.dart'],
      );
    });

    test('but not before the program is found, nor after the shell rule', () {
      // What a run says first: an absent tool is code 3 whatever its
      // arguments are, and a member that is an option is said to be one
      // before the batch rule reads it.
      File(p.join(root.path, '-a&b.dart')).writeAsStringSync('');
      String yaml(String program) =>
          'version: 1\n'
          'sets:\n  src:\n    include: ["*.dart"]\n'
          'tasks:\n'
          '  a: {desc: x, all: src, run: [$program, \$all]}\n';
      expect(
        () => resolve(yaml('missing-tool'), 'a'),
        refused(ExitCode.missingTool, contains('missing-tool')),
      );
      expect(
        () => resolve(yaml('fmt'), 'a', resolver: windowsShims()),
        refused(ExitCode.invalidFile, contains('says its operands begin')),
      );
    });

    test('a set the author WROTE is not second-guessed', () {
      // `--enable-asserts` in a `values:` set is there because somebody typed
      // it; refusing that refuses the use the key exists for.
      expect(
        () => resolve(
          'version: 1\n'
              "sets:\n  flags:\n    values: ['--enable-asserts']\n"
              'tasks:\n'
              r'  a: {desc: x, all: flags, run: [fmt, $all]}'
              '\n',
          'a',
        ),
        returnsNormally,
      );
    });

    test('nor is a member composed into a word the author wrote', () {
      // `--flavor=-dev` is one token and safe; the advised `--` would break
      // it.
      expect(
        () => resolve(
          'version: 1\n'
              "sets:\n  f:\n    values: ['-dev']\n"
              'tasks:\n'
              r'  a: {desc: x, each: f, run: [b, --flavor=$each]}'
              '\n',
          'a',
        ),
        returnsNormally,
      );
    });

    test('nor a member that only ever reaches `in:`', () {
      // It is the working directory, never an argument — so the message would
      // be false and the advice impossible to follow.
      Directory(p.join(root.path, '-foo')).createSync();
      expect(
        () => resolve(
          'version: 1\n'
              'sets:\n  dirs:\n    include: ["*"]\n'
              'tasks:\n'
              r'  a: {desc: x, each: dirs, in: $each, run: [pwd]}'
              '\n',
          'a',
        ),
        returnsNormally,
      );
    });

    test('and an ordinary member says nothing', () {
      File(p.join(root.path, 'ok.dart')).writeAsStringSync('');
      expect(
        () => resolve(
          'version: 1\n'
              'sets:\n  src:\n    include: ["*.dart"]\n'
              'tasks:\n'
              r'  a: {desc: x, all: src, run: [fmt, $all]}'
              '\n',
          'a',
        ),
        returnsNormally,
      );
    });

    test('the same for `each:`, one member at a time', () {
      File(p.join(root.path, '-n.dart')).writeAsStringSync('');
      expect(
        () => resolve(
          'version: 1\n'
              'sets:\n  src:\n    include: ["*.dart"]\n'
              'tasks:\n'
              r'  a: {desc: x, each: src, run: [fmt, $each]}'
              '\n',
          'a',
        ),
        refused(ExitCode.invalidFile, contains('`-n.dart`')),
      );
    });
  });

  group('`each:` puts its member where the marker stands', () {
    test('as a whole argument — the case that did not exist before', () {
      // Until now a member could be a working directory and nothing else, so
      // "run this over every file" was unwritable.
      for (final name in ['a.dart', 'b.dart']) {
        File(p.join(root.path, name)).writeAsStringSync('');
      }
      final bodies = resolve(
        'version: 1\n'
            'sets:\n  src:\n    include: ["*.dart"]\n'
            'tasks:\n'
            r'  a: {desc: x, each: src, run: [fmt, $each]}'
            '\n',
        'a',
      );
      expect(
        bodies.map((b) => (b as ResolvedProcess).arguments),
        [
          ['a.dart'],
          ['b.dart'],
        ],
      );
    });

    test('and at the end of one, which composes a path around a name', () {
      Directory(p.join(root.path, 'packages', 'lake')).createSync(
        recursive: true,
      );
      final body = resolve(
        'version: 1\n'
            'sets:\n  pkgs: [lake]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: packages/$each,'
            r' run: [dart, test, --name, $each]}'
            '\n',
        'a',
      ).single;
      // Both halves at once: the directory is the composed path, and the
      // argument is the bare name it was composed from.
      expect(body.workingDirectory, p.join(root.path, 'packages', 'lake'));
      expect((body as ResolvedProcess).arguments, ['test', '--name', 'lake']);
    });
  });

  group('the environment a body sees', () {
    test("is the ambient one with the task's `env:` on top", () {
      final body = resolve(
        'version: 1\ntasks:\n'
            '  a: {desc: x, run: [dart], env: {COVERAGE: "1", HOME: "/tmp"}}\n',
        'a',
        environment: const {'HOME': '/Users/somebody', 'PATH': '/bin'},
      ).single;
      expect(body.environment['COVERAGE'], '1');
      expect(body.environment['HOME'], '/tmp', reason: 'the task wins');
      expect(body.environment['PATH'], '/bin');
    });

    test('is without what `env-unset:` names', () {
      final body = resolve(
        'version: 1\ntasks:\n'
            '  a: {desc: x, run: [dart], env-unset: [CI, NOT_SET]}\n',
        'a',
        environment: const {'CI': 'true', 'PATH': '/bin'},
      ).single;
      expect(body.environment, {'PATH': '/bin'});
      expect(body.unsetEnvironment, ['CI', 'NOT_SET']);
    });

    test('a `do:` body is handed the same environment', () {
      final body = resolve(
        'version: 1\ntasks:\n  a: {desc: x, do: v, env-unset: [CI]}\n',
        'a',
        verbs: {'v': (_) async => 0},
        environment: const {'CI': 'true', 'PATH': '/bin'},
      ).single;
      expect(body, isA<ResolvedVerb>());
      expect(body.environment, {'PATH': '/bin'});
    });

    test('a name is matched as written off Windows', () {
      final body = resolve(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart], env-unset: [Ci]}\n',
        'a',
        environment: const {'CI': 'true', 'PATH': '/bin'},
      ).single;
      expect(body.environment, {'CI': 'true', 'PATH': '/bin'});
    });

    test('and whatever its case on Windows', () {
      // The variable is spelled `Path` there, and `env-unset: [PATH]` is what
      // anybody writes.
      final body = resolve(
        'version: 1\ntasks:\n'
            '  a: {desc: x, run: [dart], env-unset: [PATH, ci]}\n',
        'a',
        resolver: windowsShims(),
        environment: const {'Path': r'C:\bin', 'CI': 'true', 'TEMP': 'C:/t'},
      ).single;
      expect(body.environment, {'TEMP': 'C:/t'});
    });

    test('has what `env-paths:` names as an absolute path under the root', () {
      // From the root whatever `in:` says: the path is the file's, written
      // from where the file is, and a body in `packages/a` reading
      // `.cache/pub` would otherwise look for it in `packages/a/.cache/pub`.
      Directory(p.join(root.path, 'packages', 'a')).createSync(recursive: true);
      final body = resolve(
        'version: 1\ntasks:\n'
            '  a: {desc: x, in: packages/a, run: [dart], '
            'env-paths: {PUB_CACHE: ./.cache//pub/}}\n',
        'a',
        environment: const {'PATH': '/bin'},
      ).single;
      // `p.posix`, not the host's `p`: the resolver here is the POSIX one,
      // and the separators are the resolver's to choose — on a Windows
      // runner the host's join would expect the other machine's path.
      final expected = p.posix.join(root.path, '.cache', 'pub');
      expect(body.environment['PUB_CACHE'], expected);
      expect(body.declaredEnvironment, {'PUB_CACHE': expected});
    });

    test(r'with `$each` at its end standing for the member', () {
      final body = resolve(
        'version: 1\n'
            'sets:\n  f:\n    values: [dev]\n'
            'tasks:\n'
            r'  a: {desc: x, each: f, run: [d, $each],'
            r' env-paths: {OUT: build/$each}}'
            '\n',
        'a',
      ).single;
      expect(body.environment['OUT'], p.posix.join(root.path, 'build', 'dev'));
    });

    test('a member that takes the path out of the root is refused', () {
      // The written path passed when the file was read; a `values:` member is
      // not a path and is not asked the boundary anywhere else.
      expect(
        () => resolve(
          'version: 1\n'
              "sets:\n  f:\n    values: ['../..']\n"
              'tasks:\n'
              r'  a: {desc: x, each: f, run: [d, $each],'
              r' env-paths: {OUT: build/$each}}'
              '\n',
          'a',
        ),
        throwsA(
          isA<RunFailure>()
              .having((f) => f.code, 'code', ExitCode.invalidFile)
              .having(
                (f) => f.message,
                'message',
                contains('reaches outside the repository'),
              ),
        ),
      );
    });

    test("on Windows the path is written with Windows' separators", () {
      // The value reaches a program as text, and a Windows program handed
      // `C:\repo/.cache/pub` is one that may or may not read it.
      // A verb body and no `in:`, so nothing here asks this machine about a
      // root it does not have.
      final body =
          BodyResolver(
                root: r'C:\repo',
                resolver: windowsShims(),
                verbs: {'v': (_) async => 0},
              )
              .resolveTask(
                parseXtaskFile(
                  'version: 1\ntasks:\n'
                  '  a: {desc: x, do: v, env-paths: {PUB_CACHE: .cache/pub}}\n',
                ).tasks['a']!,
              )
              .single;
      expect(body.environment['PUB_CACHE'], r'C:\repo\.cache\pub');
    });

    test('on Windows `env:` replaces a variable spelled in another case', () {
      // The child is handed this map and nothing else, so two spellings of one
      // variable would reach it as two, and which one it reads is the
      // platform's guess.
      final body = resolve(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart], env: {PATH: D}}\n',
        'a',
        resolver: windowsShims(),
        environment: const {'Path': r'C:\bin'},
      ).single;
      expect(body.environment, {'PATH': 'D'});
    });

    test('on Windows `env-required:` matches case-insensitively', () {
      final resolved = resolve(
        'version: 1\ntasks:\n'
            '  web: {desc: x, env-required: [CHROMEDRIVER], run: [dart]}\n',
        'web',
        resolver: windowsShims(),
        environment: const {'ChromeDriver': r'C:\tools\chromedriver.exe'},
      );
      expect(resolved, hasLength(1));

      expect(
        () => resolve(
          'version: 1\ntasks:\n'
              '  web: {desc: x, env-required: [CHROMEDRIVER], run: [dart]}\n',
          'web',
          resolver: windowsShims(),
          environment: const {'ChromeDriver': ''},
        ),
        throwsA(isA<RunFailure>()),
      );

      expect(
        () => resolve(
          'version: 1\ntasks:\n'
              '  web: {desc: x, env-required: [CHROMEDRIVER], run: [dart]}\n',
          'web',
          resolver: ExecutableResolver(
            environment: const {'PATH': '/bin'},
            windows: false,
            isRunnable: (_) => true,
          ),
          environment: const {'ChromeDriver': '/usr/bin/chromedriver'},
        ),
        throwsA(isA<RunFailure>()),
      );
    });

    test('mergeEnvironment folds case on Windows for set and unset', () {
      final merged = mergeEnvironment(
        const {'Path': r'C:\bin', 'Token': 'abc', 'Keep': '1'},
        windows: true,
        unset: const ['TOKEN', 'missing'],
        set: const {'PATH': r'D:\bin', 'newVar': '2'},
      );
      expect(merged, {
        'Keep': '1',
        'PATH': r'D:\bin',
        'newVar': '2',
      });
    });

    test('top-level env: inherits, yields to task overrides/unset, and '
        'satisfies env-required:', () {
      final resolver = BodyResolver(
        root: tempRepo('top_env').path,
        resolver: ExecutableResolver(
          environment: const {'PATH': '/bin'},
          windows: false,
          isRunnable: (_) => true,
        ),
        environment: const {'ambient': '1', 'TOP_AND_AMB': 'from_ambient'},
        fileEnvironment: const {
          'TOP_ONLY': 'top',
          'TOP_AND_AMB': 'from_top',
          'OVERRIDDEN': 'from_top',
          'REMOVED': 'from_top',
          'EMPTY_TOP': '',
        },
      );
      final file = parseXtaskFile('''
version: 1
tasks:
  ok:
    desc: x
    env-required: [TOP_ONLY]
    env-unset: [REMOVED]
    env: {OVERRIDDEN: from_task}
    run: [dart]
  needs_nonempty:
    desc: y
    env-required: [EMPTY_TOP]
    run: [dart]
''');
      final resolved = resolver.resolveTask(file.tasks['ok']!).single;
      expect(resolved.environment, {
        'ambient': '1',
        'TOP_ONLY': 'top',
        'TOP_AND_AMB': 'from_top',
        'OVERRIDDEN': 'from_task',
        'EMPTY_TOP': '',
      });
      expect(resolved.declaredEnvironment, {
        'TOP_ONLY': 'top',
        'TOP_AND_AMB': 'from_top',
        'OVERRIDDEN': 'from_task',
        'EMPTY_TOP': '',
      });
      expect(
        () => resolver.resolveTask(file.tasks['needs_nonempty']!),
        throwsA(isA<RunFailure>()),
      );
    });

    test('top-level env: folds case on Windows against host and task keys', () {
      final resolver = BodyResolver(
        root: r'C:\repo',
        resolver: windowsShims(),
        environment: const {'Path': r'C:\bin', 'DropMe': 'host'},
        fileEnvironment: const {'PATH': r'D:\top', 'DROPME': 'top'},
      );
      final file = parseXtaskFile(r'''
version: 1
tasks:
  a:
    desc: x
    env-unset: [dropme]
    env: {path: 'E:\task'}
    run: [dart]
''');
      final resolved = resolver.resolveTask(file.tasks['a']!).single;
      expect(resolved.environment, {'path': r'E:\task'});
      expect(resolved.declaredEnvironment, {'path': r'E:\task'});
    });
  });
}
