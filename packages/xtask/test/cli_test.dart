import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/src/cli.dart';
import 'package:xtask/src/completion.dart';
import 'package:xtask/src/context.dart';
import 'package:xtask/src/executables.dart';
import 'package:xtask/src/exit_codes.dart';
import 'package:xtask/src/model.dart';
import 'package:xtask/src/request.dart';
import 'package:xtask/src/schema.dart';
import 'package:xtask/src/version.dart';

import 'helpers.dart';

/// One process the CLI asked for.
final class Started {
  Started(this.executable, this.arguments, this.workingDirectory);

  final String executable;
  final List<String> arguments;
  final String workingDirectory;
}

final class FakeStarter implements ProcessStarter {
  FakeStarter([this.codes = const {}]);

  final Map<String, int> codes;
  final started = <Started>[];

  @override
  Future<int> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
    required Map<String, String> environment,
    required bool runInShell,
    Duration? timeout,
    Future<void>? until,
    void Function(String line)? output,
    String? stdin,
    bool interactive = false,
  }) async {
    started.add(Started(executable, arguments, workingDirectory));
    return codes[p.basename(executable)] ?? ExitCode.success;
  }

  @override
  Future<Captured> capture(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
    required Map<String, String> environment,
    required bool runInShell,
    Duration? timeout,
    Future<void>? until,
    void Function(String line)? echo,
    String? stdin,
  }) async {
    started.add(Started(executable, arguments, workingDirectory));
    return (
      exitCode: codes[p.basename(executable)] ?? ExitCode.success,
      stdout: '',
      stderr: '',
    );
  }
}

void main() {
  group('the invocation is a value before anything is touched', () {
    // Every refusal the command line implies, asserted without a filesystem, a
    // plan or a process anywhere near it.
    test('nothing at all is not a request', () {
      expect(parseArguments([]), isA<ShowUsage>());
      expect((parseArguments([]) as ShowUsage).problem, isNotNull);
    });

    test('the usage can be asked for, which is not an error', () {
      for (final flag in ['--help', '-h']) {
        expect((parseArguments([flag]) as ShowUsage).problem, isNull);
      }
    });

    test('a bare name is a task to run', () {
      expect((parseArguments(['ci-analyze']) as RunTask).task, 'ci-analyze');
    });

    test('each mode of the command line is its own request', () {
      expect(parseArguments(['--list']), isA<ListTasks>());
      expect(parseArguments(['--validate']), isA<Validate>());
      expect(
        (parseArguments(['--gate-members', 'ci-web']) as GateMembers).gate,
        'ci-web',
      );
      expect((parseArguments(['--dry-run', 'a']) as DryRunTask).task, 'a');
    });

    test('`--gate` narrows `--list`, spelled either way', () {
      expect(
        (parseArguments(['--list', '--gate', 'ci-web']) as ListTasks).gate,
        'ci-web',
      );
      expect(
        (parseArguments(['--list', '--gate=ci-web']) as ListTasks).gate,
        'ci-web',
      );
      expect((parseArguments(['--list']) as ListTasks).gate, isNull);
    });

    test('every mode that takes a name takes it joined by `=` too', () {
      // `--gate=check` worked and `--why=test` did not, which a person finds
      // out by being told "`--why=test` is not an option xtask has" — a
      // refusal that denies the flag exists rather than naming the form it
      // wanted. Three flags, one spelling rule.
      expect((parseArguments(['--why=build']) as WhyTask).task, 'build');
      expect(
        (parseArguments(['--gate-members=ci']) as GateMembers).gate,
        'ci',
      );
      expect(
        (parseArguments(['--dry-run=build']) as DryRunTask).task,
        'build',
      );
      expect(
        (parseArguments(['--list', '--gate=ci']) as ListTasks).gate,
        'ci',
        reason: 'the one that already took both spellings still does',
      );
    });

    test("and an empty value is refused in the mode's own terms", () {
      // `--why=` used to become a request naming the empty string, and the
      // reader was told there is no task called ``. Narrowed to the modes that
      // take a name, the rest reached the arm below it and were told they had
      // been given `` — the same empty interpolation, one sentence along.
      expect(
        (parseArguments(['--why=']) as ShowUsage).problem,
        contains('nothing after'),
      );
      final usage = parseArguments(['--validate=']) as ShowUsage;
      expect(usage.problem, contains('takes no name'));
      expect(usage.problem, isNot(contains('given ``')));
    });

    test('and on its own it is refused, pointing at the other name', () {
      // `--gate` narrows `--list`; it is not a mode of its own. They used to
      // be `--gate` and `--gates`, one letter apart and meaning opposite
      // kinds of thing, and this refusal is what stood between them. The
      // names no longer collide and the refusal stays, because ignoring a
      // flag — or listing everything as though it had not been written — is
      // still the answer that costs somebody an afternoon.
      final usage = parseArguments(['--gate', 'ci-web']) as ShowUsage;
      expect(usage.problem, contains('--gate-members'));
    });

    test('a run modifier with no task names what is missing', () {
      // Zero operands fell into the "it was given" branch and interpolated an
      // empty list, so the sentence stopped mid-way and told the reader
      // nothing at all about what was wrong.
      for (final written in [
        ['--keep-going'],
        ['-j', '2'],
        ['--keep-going', '-j', '4'],
      ]) {
        final usage = parseArguments(written) as ShowUsage;
        expect(
          usage.problem,
          contains('needs the name of one task'),
          reason: '$written',
        );
        expect(usage.problem, isNot(endsWith('given ')), reason: '$written');
      }
    });

    test('two modes ask for different things', () {
      final usage = parseArguments(['--list', '--validate']) as ShowUsage;
      expect(usage.problem, contains('--list'));
      expect(usage.problem, contains('--validate'));
    });

    test('an option xtask has not got is named, not ignored', () {
      final usage = parseArguments(['--emit-ci']) as ShowUsage;
      expect(usage.problem, contains('--emit-ci'));
    });

    test('a mode that needs a name and is given none', () {
      expect(
        (parseArguments(['--gate-members']) as ShowUsage).problem,
        isNotNull,
      );
      expect((parseArguments(['--dry-run']) as ShowUsage).problem, isNotNull);
      expect((parseArguments(['--gate']) as ShowUsage).problem, isNotNull);
    });

    group('`--` hands the rest to one task', () {
      test('a task and its arguments', () {
        final request =
            parseArguments(['test', '--', '-n', 'a name']) as RunTask;
        expect(request.task, 'test');
        expect(request.arguments, ['-n', 'a name']);
      });

      test('and --dry-run takes them too, or it would print a lie', () {
        final request =
            parseArguments(['--dry-run', 'test', '--', '-n', 'x'])
                as DryRunTask;
        expect(request.task, 'test');
        expect(request.arguments, ['-n', 'x']);
      });

      test('everything after it is taken as written, options included', () {
        // The whole point of the separator: a parser still looking at these
        // would refuse `--list` as a second mode and `-n` as an unknown flag.
        final request =
            parseArguments(['test', '--', '--list', '-n', '--']) as RunTask;
        expect(request.arguments, ['--list', '-n', '--']);
      });

      test('a mode that runs nothing has nowhere to put them', () {
        for (final mode in ['--list', '--validate', '--gate-members']) {
          expect(
            parseArguments([mode, 'x', '--', '-n']),
            isA<ShowUsage>(),
            reason: '$mode took arguments for a body it never reaches',
          );
        }
      });

      test('and neither does an invocation that named no task', () {
        // The message is the whole point here, not the refusal: without the
        // guard this still refuses, with the message "xtask runs one task at
        // a time, and it was given" and nothing after it.
        final usage = parseArguments(['--', '-n']) as ShowUsage;
        expect(usage.problem, contains('--'));
        expect(usage.problem, contains('no task was named'));
      });

      test('a bare `--` is simply no arguments', () {
        expect((parseArguments(['test', '--']) as RunTask).arguments, isEmpty);
      });
    });

    test('--why is a mode, and needs exactly one task', () {
      expect((parseArguments(['--why', 'install']) as WhyTask).task, 'install');
      expect(parseArguments(['--why']), isA<ShowUsage>());
      expect(parseArguments(['--why', 'a', 'b']), isA<ShowUsage>());
    });

    test('--graph draws one name, or every gate set with none', () {
      expect((parseArguments(['--graph']) as ShowGraph).name, isNull);
      expect((parseArguments(['--graph', 'check']) as ShowGraph).name, 'check');
      expect((parseArguments(['--graph=check']) as ShowGraph).name, 'check');
      // The `=` says a name was meant, so an empty one is refused as one,
      // not read as the bare mode.
      expect(
        (parseArguments(['--graph=']) as ShowUsage).problem,
        contains('nothing after'),
      );
      expect(parseArguments(['--graph', 'a', 'b']), isA<ShowUsage>());
    });

    group('--keep-going', () {
      test('it is a modifier on a run, not a mode of its own', () {
        final request = parseArguments(['check', '--keep-going']) as RunTask;
        expect(request.task, 'check');
        expect(request.keepGoing, isTrue);
        expect((parseArguments(['check']) as RunTask).keepGoing, isFalse);
      });

      test('and either side of the task name', () {
        expect(
          (parseArguments(['--keep-going', 'check']) as RunTask).keepGoing,
          isTrue,
        );
      });

      test('a mode that runs nothing has no failure to keep going past', () {
        for (final mode in ['--list', '--validate', '--dry-run']) {
          final usage = parseArguments([mode, 'x', '--keep-going']);
          expect(usage, isA<ShowUsage>(), reason: '$mode accepted it');
        }
      });
    });

    group('--report', () {
      test('a file for a run, in either spelling', () {
        for (final written in [
          ['check', '--report', 'out/run.json'],
          ['--report=out/run.json', 'check'],
        ]) {
          final request = parseArguments(written) as RunTask;
          expect(request.task, 'check', reason: '$written');
          expect(request.report, 'out/run.json', reason: '$written');
        }
        expect((parseArguments(['check']) as RunTask).report, isNull);
      });

      test('it needs the file', () {
        for (final written in [
          ['check', '--report'],
          ['check', '--report='],
          ['check', '--report', '--keep-going'],
        ]) {
          final usage = parseArguments(written) as ShowUsage;
          expect(usage.problem, contains('--report'), reason: '$written');
        }
      });

      test('a mode that runs nothing has no run to report', () {
        for (final mode in [
          ['--list'],
          ['--validate'],
          ['--dry-run', 'x'],
        ]) {
          final usage = parseArguments([...mode, '--report', 'r.json']);
          expect(usage, isA<ShowUsage>(), reason: '$mode accepted it');
          expect(
            (usage as ShowUsage).problem,
            contains('--report'),
            reason: '$mode',
          );
        }
      });
    });

    group('--only', () {
      test('a set and its patterns, in either spelling, adding up', () {
        final request =
            parseArguments([
                  'pkg-test',
                  '--only',
                  'packages=packages/twk,packages/twk_rich',
                  '--only=flavours=dev',
                  '--only',
                  'packages=tools/*',
                ])
                as RunTask;
        expect(request.only, {
          'packages': ['packages/twk', 'packages/twk_rich', 'tools/*'],
          'flavours': ['dev'],
        });
        expect((parseArguments(['check']) as RunTask).only, isEmpty);
        expect(
          (parseArguments(['a', '--only', 'p=packages/{core,cli},tools/*'])
                  as RunTask)
              .only,
          {
            'p': ['packages/{core,cli}', 'tools/*'],
          },
          reason: 'a comma inside braces belongs to the glob',
        );
      });

      test('a comma a glob reads as part of the pattern does not split it', () {
        for (final pattern in [
          'packages/[,a]*',
          r'packages/a\,b',
          'packages/[{]x',
          r'packages/\{x',
        ]) {
          final request =
              parseArguments(['a', '--only', 'p=$pattern,tools/*']) as RunTask;
          expect(request.only, {
            'p': [pattern, 'tools/*'],
          }, reason: pattern);
        }
      });

      test('and a dry run is narrowed as the run would be', () {
        final request =
            parseArguments(['--dry-run', 'a', '--only', 's=x']) as DryRunTask;
        expect(request.only, {
          's': ['x'],
        });
      });

      test('what is not a set and its members is refused', () {
        for (final written in [
          ['--only'],
          ['--only', 'packages'],
          ['--only', '=x'],
          ['--only', 'packages='],
          ['--only', 'packages=a,,b'],
          ['--only='],
        ]) {
          expect(
            parseArguments(['a', ...written]),
            isA<ShowUsage>(),
            reason: written.join(' '),
          );
        }
      });

      test('a mode that expands no set has nothing for it to narrow', () {
        for (final mode in ['--why', '--list', '--validate']) {
          final usage = parseArguments([
            mode,
            if (mode == '--why') 'a',
            '--only',
            's=x',
          ]);
          expect(usage, isA<ShowUsage>(), reason: '$mode accepted it');
          expect((usage as ShowUsage).problem, contains('expands none'));
        }
      });
    });

    group('--names and --completion', () {
      test('the one lists, the other is for one shell', () {
        expect(parseArguments(['--names']), isA<ListNames>());
        expect(parseArguments(['--names', 'x']), isA<ShowUsage>());
        expect(
          (parseArguments(['--completion', 'zsh']) as ShowCompletion).shell,
          'zsh',
        );
        expect(
          (parseArguments(['--completion=fish']) as ShowCompletion).shell,
          'fish',
        );
        for (final written in [
          ['--completion'],
          ['--completion', 'tcsh'],
          ['--completion', 'bash', 'zsh'],
        ]) {
          expect(
            parseArguments(written),
            isA<ShowUsage>(),
            reason: written.join(' '),
          );
        }
      });

      test('a script offers every option the usage names', () {
        // The scripts carry the flags, so a flag added to the grammar and
        // not to them is one TAB never offers.
        final named = {
          for (final line in usage)
            ...RegExp(r'(?<![\w-])--[a-z][a-z-]*')
                .allMatches(line)
                .map(
                  (m) => m[0]!,
                ),
        };
        expect(named.difference(completedOptions.toSet()), isEmpty);
        for (final shell in completionShells) {
          for (final option in completedOptions) {
            expect(
              completionScript(shell),
              contains(shell == 'fish' ? '-l ${option.substring(2)}' : option),
              reason: '$shell does not offer $option',
            );
          }
        }
      });
    });

    group('-j', () {
      test('every spelling make and cargo already taught', () {
        expect((parseArguments(['check']) as RunTask).concurrency, 1);
        for (final written in [
          ['-j', '3'],
          ['-j3'],
          ['--jobs', '3'],
          ['--jobs=3'],
        ]) {
          expect(
            (parseArguments(['check', ...written]) as RunTask).concurrency,
            3,
            reason: written.join(' '),
          );
        }
      });

      test('`auto` is capped, because a job here is a whole toolchain', () {
        // The width is a parameter, so the cap can be PROVED rather than
        // asserted to be somewhere below itself: on a machine narrower than
        // the cap the old form of this test passed whether the cap fired or
        // not, and the machines this is written on are narrower than 32.
        int asked(int processors) =>
            (parseArguments([
                      'check',
                      '-j',
                      'auto',
                    ], processors: () => processors)
                    as RunTask)
                .concurrency;
        expect(asked(32), autoJobsCap);
        expect(asked(2), 2);
        expect(asked(autoJobsCap), autoJobsCap);
        expect(asked(0), 1);
        expect(asked(-1), 1);
      });

      test('and reading the host is the default, not the mechanism', () {
        final asked =
            (parseArguments(['check', '-j', 'auto']) as RunTask).concurrency;
        expect(asked, greaterThan(0));
        expect(asked, lessThanOrEqualTo(autoJobsCap));
      });

      test('bare, it is refused rather than given a number of its own', () {
        // `--parallel` read as a boolean and behaved as a number, which is
        // why it needed a refusal explaining its own syntax.
        expect(parseArguments(['check', '-j']), isA<ShowUsage>());
      });

      test('a number that is not one is refused', () {
        for (final written in ['0', '-2', 'many']) {
          expect(
            parseArguments(['check', '-j', written]),
            isA<ShowUsage>(),
            reason: '`-j $written` was accepted',
          );
        }
      });

      test(
        'and a mode is refused for the flag being written, not its value',
        () {
          // Testing the resulting number let `--list -j 1` through in silence,
          // and made `--list -j auto` a refusal on an eight-core machine and an
          // acceptance on a one-core runner.
          for (final written in ['1', '2', 'auto']) {
            expect(
              parseArguments(['--list', '-j', written]),
              isA<ShowUsage>(),
              reason: '-j $written',
            );
          }
        },
      );

      test('and a mode that runs nothing has nothing to parallelise', () {
        expect(
          parseArguments(['--dry-run', 'x', '-j', '2']),
          isA<ShowUsage>(),
        );
      });
    });

    test('--check-ci is a mode, and takes nothing else', () {
      expect(parseArguments(['--check-ci']), isA<CheckCi>());
      expect(parseArguments(['--check-ci', 'a']), isA<ShowUsage>());
    });

    test('--version is a mode, and takes nothing else', () {
      expect(parseArguments(['--version']), isA<ShowVersion>());
      expect(parseArguments(['--version', 'a']), isA<ShowUsage>());
    });

    test('--check-schema is a mode, and takes one path', () {
      expect(
        parseArguments(['--check-schema', 'xtask.schema.json']),
        isA<CheckSchema>().having((r) => r.path, 'path', 'xtask.schema.json'),
      );
      expect(parseArguments(['--check-schema']), isA<ShowUsage>());
      expect(
        parseArguments(['--check-schema=s.json']),
        isA<CheckSchema>().having((r) => r.path, 'path', 's.json'),
      );
      expect(
        (parseArguments(['--check-schema=']) as ShowUsage).problem,
        contains('needs a name'),
      );
      expect(parseArguments(['--check-schema', 'a', 'b']), isA<ShowUsage>());
    });

    test('--emit-schema is a mode, and takes nothing else', () {
      expect(parseArguments(['--emit-schema']), isA<EmitSchema>());
      expect(parseArguments(['--emit-schema', 'a']), isA<ShowUsage>());
    });

    test('a mode that takes no name and is given one', () {
      expect(parseArguments(['--list', 'a']), isA<ShowUsage>());
      expect(parseArguments(['--validate', 'a']), isA<ShowUsage>());
    });

    test('and one task at a time, because run-once is per invocation', () {
      final usage = parseArguments(['a', 'b']) as ShowUsage;
      expect(usage.problem, contains('`a`'));
      expect(usage.problem, contains('`b`'));
    });
  });

  group('with a file', () {
    late Directory root;
    late List<String> out;
    late List<String> err;
    late FakeStarter starter;

    setUp(() {
      root = tempRepo('cli');
      out = [];
      err = [];
      starter = FakeStarter();
    });

    void writeFile(String yaml) =>
        File(p.join(root.path, xtaskFileName)).writeAsStringSync(yaml);

    Future<int> run(
      List<String> args, {
      String? from,
      Map<String, String> environment = const {},
      Map<String, Verb> verbs = const {},
    }) => runCli(
      args,
      workingDirectory: from ?? root.path,
      environment: environment,
      out: out.add,
      err: err.add,
      resolver: ExecutableResolver(
        environment: const {'PATH': '/bin'},
        windows: false,
        isRunnable: (path) => !p.basename(path).startsWith('missing'),
      ),
      starter: starter,
      verbs: verbs,
    );

    String printed() => out.join('\n');
    String complained() => err.join('\n');

    const lake = '''
version: 1
gates: [check, ci-analyze, ci-web]
tasks:
  analyze:
    desc: analyze every package
    gate: [check, ci-analyze]
    run: [dart, analyze]
  lake-format:
    desc: fail if a .lake file is unformatted
    gate: [check, ci-analyze]
    run: [dart, run, format.dart]
  web-e2e:
    desc: browser e2e for the web binding
    gate: [ci-web]
    run: [dart, test]
''';

    group('found from wherever the command was run', () {
      test('the directory holding it is the root', () async {
        writeFile(
          'version: 1\ntasks:\n  a: {desc: x, in: sub, run: [dart]}\n',
        );
        expect(await run(['a']), ExitCode.success);
        expect(
          starter.started.single.workingDirectory,
          p.join(root.path, 'sub'),
        );
      });

      test('including from several directories down inside it', () async {
        // Not a convenience. Every path in the file is relative to the root,
        // so taking the current directory as the root would resolve `in:`,
        // a set's globs and what `remove` may touch against the wrong place
        // — without saying so.
        writeFile(
          'version: 1\ntasks:\n  a: {desc: x, in: sub, run: [dart]}\n',
        );
        final deep = Directory(p.join(root.path, 'packages', 'lake'))
          ..createSync(recursive: true);
        expect(await run(['a'], from: deep.path), ExitCode.success);
        expect(
          starter.started.single.workingDirectory,
          p.join(root.path, 'sub'),
          reason: 'the root is the repository, not the terminal',
        );
      });

      test('and its absence names where it looked', () async {
        final empty = Directory(p.join(root.path, 'nothing-here'))
          ..createSync();
        expect(await run(['a'], from: empty.path), ExitCode.invalidFile);
        expect(complained(), contains(empty.path));
        expect(complained(), contains(xtaskFileName));
      });
    });

    group('--list', () {
      test('every task, with what it is for', () async {
        writeFile(lake);
        expect(await run(['--list']), ExitCode.success);
        expect(printed(), contains('analyze every package'));
        expect(printed(), contains('browser e2e for the web binding'));
      });

      test(
        'grouped by the declared gate sets, in the declared order',
        () async {
          writeFile(lake);
          await run(['--list']);
          expect(out.first, 'gate check');
          expect(
            out.where((l) => l.startsWith('gate ')),
            ['gate check', 'gate ci-analyze', 'gate ci-web'],
          );
          // Which is not the order the tasks are written in: `web-e2e` comes
          // third in the file and its gate set comes last here.
          // Every task in this file is in a gate set, so there is no such
          // heading — which is the point of the heading being complete.
          expect(out, isNot(contains('ungated')));
        },
      );

      test("in the file's order, with the names in a column", () async {
        writeFile(lake);
        await run(['--list']);
        final rows = out.where((l) => l.startsWith('  ')).toList();
        expect(rows.first.trim(), startsWith('analyze  '));
        // Where each description starts: past the indent, the name and its
        // padding.
        final column = RegExp(r'^\s+\S+\s+');
        expect(
          rows.map((l) => column.firstMatch(l)!.end).toSet(),
          hasLength(1),
          reason: 'one column, so the descriptions line up',
        );
      });

      test('and `--gate` narrows it to one gate set', () async {
        writeFile(lake);
        await run(['--list', '--gate', 'ci-web']);
        expect(printed(), contains('web-e2e'));
        expect(printed(), isNot(contains('analyze')));
      });
    });

    group('--gate-members', () {
      test('the members, one per line and nothing else', () async {
        writeFile(lake);
        expect(await run(['--gate-members', 'check']), ExitCode.success);
        expect(out, ['analyze', 'lake-format']);
      });

      test(
        "in the file's order, which is the run order (a task's keys)",
        () async {
          writeFile('''
version: 1
gates: [check]
tasks:
  zebra: {desc: cheap, gate: [check], run: [dart]}
  alpha: {desc: slow, gate: [check], run: [dart]}
''');
          await run(['--gate-members', 'check']);
          expect(out, ['zebra', 'alpha']);
        },
      );
    });

    group('a gate set nobody has heard of is a typo, not an empty set', () {
      // The answer to a misspelt gate must not be an empty list:
      // `--gate-members ci-analize` printing nothing reads as "that job
      // checks nothing", which is the failure this tool is about.
      test('--gate-members says so, and names the ones there are', () async {
        writeFile(lake);
        expect(
          await run(['--gate-members', 'ci-analize']),
          ExitCode.invalidFile,
        );
        expect(complained(), contains('ci-analize'));
        expect(complained(), contains('ci-analyze'));
        expect(out, isEmpty);
      });

      test('and so does `--list --gate`', () async {
        writeFile(lake);
        expect(
          await run(['--list', '--gate', 'ci-nothing']),
          ExitCode.invalidFile,
        );
        expect(out, isEmpty);
      });
    });

    group('--validate', () {
      test(
        'says what it read, because silence is what a dead gate prints',
        () async {
          writeFile(lake);
          expect(await run(['--validate']), ExitCode.success);
          expect(printed(), contains(p.join(root.path, xtaskFileName)));
          expect(printed(), contains('3 tasks'));
          expect(printed(), contains('3 gate sets'));
        },
      );

      test('and counts one thing as one, not as "1 sets"', () async {
        writeFile(
          'version: 1\nsets:\n  s: [a]\n'
          'tasks:\n  a: {desc: x, all: s, run: [dart, \$all]}\n',
        );
        await run(['--validate']);
        expect(printed(), contains('1 task,'));
        expect(printed(), contains('1 set,'));
      });

      test('reports every problem at once, not the first', () async {
        writeFile('''
version: 1
gates: [empty-one]
tasks:
  a: {desc: x, do: nobody-registered-this}
''');
        expect(await run(['--validate']), ExitCode.invalidFile);
        expect(complained(), contains('nobody-registered-this'));
        expect(complained(), contains('empty-one'));
      });

      test('a cycle is caught, with the ring spelled out', () async {
        writeFile('''
version: 1
gates: [check]
tasks:
  a: {desc: x, needs: [b], gate: [check], run: [dart]}
  b: {desc: y, needs: [a], run: [dart]}
''');
        expect(await run(['--validate']), ExitCode.invalidFile);
        expect(complained(), contains('need each other'));
      });

      test('a gate set named in `needs:` is refused', () async {
        // An edge runs between tasks. Before, `needs: [check]` reached a
        // composite that happened to share the gate's name; now it names a
        // list, and a list is not a step.
        writeFile('''
version: 1
gates: [check]
tasks:
  a: {desc: x, needs: [check], gate: [check], run: [dart]}
''');
        expect(await run(['--validate']), ExitCode.invalidFile);
        expect(complained(), contains('edges between tasks'));
      });

      test('a file that does not parse is refused with its span', () async {
        writeFile('version: 1\ntasks:\n  a: {desc: x, run: [dart], do: y}\n');
        expect(await run(['--validate']), ExitCode.invalidFile);
        expect(complained(), contains('line'));
        expect(out, isEmpty);
      });

      test('a project verb counts as known', () async {
        writeFile('version: 1\ntasks:\n  a: {desc: x, do: regen}\n');
        expect(
          await run(
            ['--validate'],
            verbs: {'regen': (context) async => ExitCode.success},
          ),
          ExitCode.success,
        );
      });
    });

    group('running a task', () {
      test('runs it and everything it needs', () async {
        writeFile('''
version: 1
tasks:
  install: {desc: x, run: [dart, pub, get]}
  build: {desc: x, needs: [install], run: [dart, compile]}
''');
        expect(await run(['build']), ExitCode.success);
        expect(starter.started.map((s) => s.arguments.first), [
          'pub',
          'compile',
        ]);
        expect(
          starter.started.first.executable,
          '/bin/dart',
          reason:
              'the resolved path the resolver found, not the word in the file',
        );
      });

      test('a composite gathers its gate set', () async {
        writeFile(lake);
        expect(await run(['ci-analyze']), ExitCode.success);
        expect(starter.started, hasLength(2));
      });

      test('a failing task answers 1 and names itself', () async {
        starter = FakeStarter({'dart': 1});
        writeFile('version: 1\ntasks:\n  a: {desc: x, run: [dart, test]}\n');
        expect(await run(['a']), ExitCode.taskFailed);
        expect(printed(), contains('`a`'));
      });

      test('a name no task answers to is 2, not 1', () async {
        writeFile(lake);
        expect(await run(['analize']), ExitCode.invalidFile);
        expect(complained(), contains('analize'));
      });

      test('a project verb is reachable through `do:`', () async {
        var ran = false;
        writeFile('version: 1\ntasks:\n  a: {desc: x, do: regen}\n');
        final code = await run(
          ['a'],
          verbs: {
            'regen': (context) async {
              ran = true;
              return ExitCode.success;
            },
          },
        );
        expect(code, ExitCode.success);
        expect(ran, isTrue);
      });

      test('and one shadowing a primitive is refused, not preferred', () async {
        // `remove` is a closed list so that "what does this verb do" has one
        // answer. A silent shadow of `remove` costs somebody a directory.
        writeFile('version: 1\ntasks:\n  a: {desc: x, do: remove}\n');
        final code = await run(
          ['a'],
          verbs: {'remove': (context) async => ExitCode.success},
        );
        expect(code, ExitCode.invalidFile);
        expect(complained(), contains('remove'));
        // The message used to be pinned by its `` citation, which was a
        // pointer into a document nobody outside this clone has. What it has
        // to say is what it is for: rename yours.
        expect(complained(), contains('built-in verb'));
        expect(complained(), contains('Rename'));
      });
    });

    group(
      'a task is a section on a host that folds one (one invocation per job)',
      () {
        test('GitHub gets its markers, around each task', () async {
          writeFile('''
version: 1
tasks:
  install: {desc: x, run: [dart, pub, get]}
  build: {desc: x, needs: [install], run: [dart, compile]}
''');
          await run(['build'], environment: {'GITHUB_ACTIONS': 'true'});
          expect(out.where((l) => l.startsWith('::group::')), [
            '::group::install',
            '::group::build',
          ]);
          expect(out.where((l) => l == '::endgroup::'), hasLength(2));
        });

        test('and a failure closes the section BEFORE annotating', () async {
          // An `::error::` inside a group is folded away with it, so the one
          // line somebody needs would be the one they have to expand to reach.
          starter = FakeStarter({'dart': 1});
          writeFile('version: 1\ntasks:\n  a: {desc: x, run: [dart, test]}\n');
          await run(['a'], environment: {'GITHUB_ACTIONS': 'true'});
          final error = out.indexWhere((l) => l.startsWith('::error::'));
          expect(error, greaterThan(0));
          expect(out[error - 1], '::endgroup::');
        });

        test(
          'a section is closed even when the file is what stopped it',
          () async {
            // A set expanding to nothing is an error `--validate` catches
            // without running anything — but reached here it must still close
            // the group it opened, or everything after it folds into a task
            // that has stopped.
            writeFile(r'''
version: 1
sets:
  pkgs:
    include: [packages/*]
tasks:
  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}
''');
            final code = await run(
              ['a'],
              environment: {'GITHUB_ACTIONS': 'true'},
            );
            expect(code, ExitCode.invalidFile);
            expect(printed(), contains('::group::a'));
            expect(printed(), contains('::endgroup::'));
            expect(printed(), contains('::error::'));
            expect(
              printed(),
              isNot(contains('::error::task `a` cannot run:\n')),
              reason: 'a newline would truncate the annotation',
            );
          },
        );

        test(
          'anywhere else the task is still named, without markers',
          () async {
            writeFile(
              'version: 1\ntasks:\n  a: {desc: x, run: [dart, test]}\n',
            );
            await run(['a']);
            expect(printed(), contains('a'));
            expect(printed(), isNot(contains('::group::')));
          },
        );
      },
    );

    group('arguments after `--`', () {
      test('reach the named task, and the plan shows them', () async {
        writeFile('''
version: 1
tasks:
  install: {desc: x, run: [dart, pub, get]}
  test: {desc: x, needs: [install], run: [dart, test]}
''');
        expect(
          await run(['test', '--', '-n', 'one test']),
          ExitCode.success,
        );
        expect(starter.started.last.arguments, ['test', '-n', 'one test']);
      });

      test('and only it — a dependency gets what the file says', () async {
        writeFile('''
version: 1
tasks:
  install: {desc: x, run: [dart, pub, get]}
  test: {desc: x, needs: [install], run: [dart, test]}
''');
        await run(['test', '--', '-n', 'x']);
        expect(starter.started.first.arguments, ['pub', 'get']);
      });

      test('a task with nothing of its own to run is refused', () async {
        // A gate set gathers tasks. Handing it arguments that reach nothing
        // is a command that looks as though it did what was asked.
        writeFile(lake);
        expect(await run(['check', '--', '-n', 'x']), ExitCode.invalidFile);
        expect(complained(), contains('`-n`'));
        expect(starter.started, isEmpty);
      });

      test('but the same gate set runs fine without them', () async {
        writeFile(lake);
        expect(await run(['check']), ExitCode.success);
      });

      test('and --dry-run prints what will actually be run', () async {
        writeFile('version: 1\ntasks:\n  a: {desc: x, run: [dart, test]}\n');
        await run(['--dry-run', 'a', '--', '-n', 'two words']);
        expect(printed(), contains("run  /bin/dart test -n 'two words'"));
      });
    });

    group('--report', () {
      Map<String, Object?> reportAt(String path) =>
          jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;

      test('is written where the person stands, not at the root', () async {
        // Relative to the working directory, as `--check-schema` reads its
        // path: the person typed it from there, and a report that landed at
        // the root would be one nobody finds.
        starter = FakeStarter({'pytest': 1});
        writeFile('''
version: 1
gates: [check]
tasks:
  lint: {desc: a, gate: [check], run: [ruff]}
  unit: {desc: b, gate: [check], run: [pytest]}
''');
        final deep = Directory(p.join(root.path, 'packages', 'lake'))
          ..createSync(recursive: true);
        expect(
          await run(['check', '--report', 'out/run.json'], from: deep.path),
          ExitCode.taskFailed,
        );
        final report = reportAt(p.join(deep.path, 'out', 'run.json'));
        expect(report['version'], 1);
        expect(report['task'], 'check');
        expect(report['complete'], isTrue);
        expect(report['code'], ExitCode.taskFailed);
        expect(
          [
            for (final t in report['tasks']! as List<Object?>)
              if (t case {'task': final name, 'result': final result})
                [name, result],
          ],
          [
            ['lint', 'passed'],
            ['unit', 'failed'],
          ],
        );
      });

      test('a run refused before anything began says why', () async {
        writeFile('version: 1\ntasks:\n  lint: {desc: a, run: [ruff]}\n');
        final at = p.join(root.path, 'run.json');
        expect(await run(['lnit', '--report', at]), ExitCode.invalidFile);
        final report = reportAt(at);
        expect(report['code'], ExitCode.invalidFile);
        expect(report['complete'], isTrue);
        expect(report['tasks'], isEmpty);
        expect(report['why'], contains('lnit'));
      });

      test('a command line refused leaves a report saying so, in place of '
          'the last run’s', () async {
        // A report left from the run before reads, to whatever waits on it,
        // as this run's answer: green, for a run that never happened.
        writeFile('version: 1\ntasks:\n  lint: {desc: a, run: [ruff]}\n');
        final at = p.join(root.path, 'run.json');
        for (final (args, says, task) in [
          (['-j', '0', '--report', at, 'lint'], '`-j 0`', 'lint'),
          (['lint', '--bogus', '--report=$at'], '`--bogus`', 'lint'),
          (['--list', '--report', at], '`--list`', null),
        ]) {
          expect(await run(['lint', '--report', at]), ExitCode.success);
          expect(await run(args), ExitCode.invalidFile, reason: '$args');
          final report = reportAt(at);
          expect(report['complete'], isTrue, reason: '$args');
          expect(report['code'], ExitCode.invalidFile, reason: '$args');
          expect(report['why'], contains(says), reason: '$args');
          expect(report['why'], isNot(contains('usage:')), reason: '$args');
          expect(report['task'], task, reason: '$args');
          expect(report['tasks'], isEmpty, reason: '$args');
        }
      });

      test('but not for a `--report` after `--`, which is a task’s', () async {
        writeFile('version: 1\ntasks:\n  lint: {desc: a, run: [ruff]}\n');
        final at = p.join(root.path, 'run.json');
        expect(
          await run(['-j', '0', 'lint', '--', '--report', at]),
          ExitCode.invalidFile,
        );
        expect(File(at).existsSync(), isFalse);
      });

      test('and so does a file the engine cannot read', () async {
        writeFile('version: 1\ntasks: [\n');
        final at = p.join(root.path, 'run.json');
        expect(await run(['lint', '--report', at]), ExitCode.invalidFile);
        expect(reportAt(at)['why'], isNotEmpty);
      });

      test('one that cannot be written is said before anything runs', () async {
        // A report asked for and not written reads, to whatever reads it, as
        // a run that left none — so the run that would not leave one does
        // not begin.
        writeFile('version: 1\ntasks:\n  lint: {desc: a, run: [ruff]}\n');
        File(p.join(root.path, 'taken')).writeAsStringSync('');
        expect(
          await run(['lint', '--report', 'taken/run.json']),
          ExitCode.invalidFile,
        );
        expect(starter.started, isEmpty);
        expect(complained(), contains('taken/run.json'));
      });
    });

    group('running with --keep-going', () {
      test(
        'the whole gate is attempted and the summary says what broke',
        () async {
          starter = FakeStarter({'ruff': 1, 'pytest': 1});
          writeFile('''
version: 1
gates: [check]
tasks:
  lint: {desc: a, gate: [check], run: [ruff]}
  unit: {desc: b, gate: [check], run: [pytest]}
''');
          expect(await run(['check', '--keep-going']), ExitCode.taskFailed);
          expect(starter.started, hasLength(2));
          expect(printed(), summaryRow('✗', 'lint', 'exit 1'));
          expect(printed(), summaryRow('✗', 'unit', 'exit 1'));
          // Nothing is skipped: a gate set has no composite standing after
          // its members, so both failures are reported and neither blocks a
          // third thing that does not exist.
          expect(printed(), isNot(contains('⊘')));
        },
      );

      test('and without it the same gate stops at the first', () async {
        starter = FakeStarter({'ruff': 1, 'pytest': 1});
        writeFile('''
version: 1
gates: [check]
tasks:
  lint: {desc: a, gate: [check], run: [ruff]}
  unit: {desc: b, gate: [check], run: [pytest]}
''');
        expect(await run(['check']), ExitCode.taskFailed);
        expect(starter.started, hasLength(1));
      });

      test(
        'every failure is its own annotation on a host that has them',
        () async {
          starter = FakeStarter({'ruff': 1, 'pytest': 1});
          writeFile('''
version: 1
gates: [check]
tasks:
  lint: {desc: a, gate: [check], run: [ruff]}
  unit: {desc: b, gate: [check], run: [pytest]}
''');
          await run(
            ['check', '--keep-going'],
            environment: {'GITHUB_ACTIONS': 'true'},
          );
          expect(out.where((l) => l.startsWith('::error::')), hasLength(2));
        },
      );
    });

    group('a gate set is run by being named', () {
      test('and runs its tasks in the order the file writes them', () async {
        writeFile('''
version: 1
gates: [check]
tasks:
  zebra: {desc: cheap, gate: [check], run: [ruff]}
  alpha: {desc: slow, gate: [check], run: [pytest]}
''');
        expect(await run(['check']), ExitCode.success);
        expect(
          starter.started.map((s) => p.basename(s.executable)),
          ['ruff', 'pytest'],
        );
      });

      test(
        'a task nothing gathers is still runnable by its own name',
        () async {
          writeFile('''
version: 1
gates: [check]
tasks:
  a: {desc: x, gate: [check], run: [ruff]}
  aot: {desc: y, run: [pytest]}
''');
          expect(await run(['aot']), ExitCode.success);
          expect(starter.started, hasLength(1));
        },
      );

      test('an empty gate set is refused rather than run in silence', () async {
        // It printed nothing and answered 0, so a CI job whose only step is
        // `xtask check` passed in silence when every member's `gate:` was
        // misspelled.
        writeFile('''
version: 1
gates: [check]
tasks:
  a: {desc: x, gate: [chekc], run: [ruff]}
''');
        expect(await run(['check']), ExitCode.invalidFile);
        expect(complained(), contains('has no tasks in it'));
        expect(starter.started, isEmpty);
      });

      test('a name that is both a gate set and a task is refused', () async {
        // Silently preferring the gate set would run a plan the reader did
        // not ask for, and the composite this replaced could not be
        // ambiguous.
        writeFile('''
version: 1
gates: [check]
tasks:
  a: {desc: x, gate: [check], run: [ruff]}
  check: {desc: y, run: [pytest]}
''');
        expect(await run(['check']), ExitCode.invalidFile);
        expect(complained(), contains('both a gate set and a task'));
        expect(starter.started, isEmpty);
      });

      test('a name that is neither is refused as a task', () async {
        writeFile('''
version: 1
gates: [check]
tasks:
  a: {desc: x, gate: [check], run: [ruff]}
''');
        expect(await run(['chekc']), ExitCode.invalidFile);
        expect(complained(), contains('there is no task called `chekc`'));
        expect(complained(), contains('did you mean `check`?'));
      });

      test('and so is a gate set, near or not', () async {
        writeFile('''
version: 1
gates: [check, release]
tasks:
  a: {desc: x, gate: [check, release], run: [ruff]}
''');
        expect(await run(['--gate-members', 'chek']), ExitCode.invalidFile);
        expect(complained(), contains('did you mean `check`?'));
        expect(await run(['--gate-members', 'deploy']), ExitCode.invalidFile);
        expect(complained(), contains('this file has `check`, `release`'));
      });
    });

    group('--only', () {
      const packages = r'''
version: 1
sets:
  pkgs: [packages/twk, packages/twk_rich, packages/lake]
  flavours: {values: [dev, prod]}
tasks:
  pkg-test: {desc: x, each: pkgs, in: $each, run: [dart, test]}
  docs: {desc: y, all: pkgs, run: [dart, doc, $all]}
  other: {desc: z, run: [dart, format]}
  check: {desc: w, needs: [pkg-test, docs]}
''';

      setUp(() {
        writeFile(packages);
        for (final member in ['twk', 'twk_rich', 'lake']) {
          Directory(
            p.join(root.path, 'packages', member),
          ).createSync(recursive: true);
        }
      });

      test('narrows every `each:` and `all:` over the set', () async {
        final code = await run([
          'check',
          '--only',
          'pkgs=packages/twk,packages/twk_rich',
        ]);
        expect(code, ExitCode.success, reason: complained());
        expect(
          starter.started.map((s) => p.basename(s.workingDirectory)),
          // `docs` is one invocation, at the root.
          ['twk', 'twk_rich', p.basename(root.path)],
        );
        expect(starter.started.last.arguments, [
          'doc',
          'packages/twk',
          'packages/twk_rich',
        ]);
        expect(
          out.where((line) => line.endsWith('of 3 members')),
          [
            // One after another: how much of the set, and not the work,
            // which the member rows under it already add up to.
            matches(RegExp(r'^✓ pkg-test .*s  2 of 3 members$')),
            matches(RegExp(r'^✓ docs .*s  2 of 3 members$')),
          ],
          reason: printed(),
        );
      });

      test('a pattern is a glob, read against the member', () async {
        expect(
          await run(['pkg-test', '--only', 'pkgs=packages/twk*']),
          ExitCode.success,
        );
        expect(starter.started, hasLength(2));
      });

      test('and one that matches nothing is a 2, naming it', () async {
        final code = await run([
          'pkg-test',
          '--only',
          'pkgs=packages/twk,packages/twq',
        ]);
        expect(code, ExitCode.invalidFile);
        expect(starter.started, isEmpty);
        expect(printed(), contains('`packages/twq`, which no member'));
      });

      test('a set the file has not got is a 2 before anything runs', () async {
        expect(
          await run(['check', '--only', 'pkg=packages/twk']),
          ExitCode.invalidFile,
        );
        expect(complained(), contains('no set called `pkg`'));
        expect(starter.started, isEmpty);
      });

      test('and so is a set nothing in the plan expands', () async {
        expect(
          await run(['other', '--only', 'flavours=dev']),
          ExitCode.invalidFile,
        );
        expect(complained(), contains('nothing `other` runs has it'));
        expect(starter.started, isEmpty);
      });

      test('and a pattern that is not one', () async {
        expect(
          await run(['check', '--only', 'pkgs=[']),
          ExitCode.invalidFile,
        );
        expect(complained(), contains('is not a valid pattern'));
      });

      test('and a class holding a comma is one pattern', () async {
        expect(
          await run(['pkg-test', '--only', 'pkgs=packages/twk[,_]rich']),
          ExitCode.success,
          reason: complained(),
        );
        expect(starter.started.map((s) => p.basename(s.workingDirectory)), [
          'twk_rich',
        ]);
      });

      test('`--report` says the run was narrowed, and of how many', () async {
        // Without it, a run of one package reads to a program as the run of
        // all of them.
        Future<Map<String, Object?>> taskRow(List<String> args) async {
          expect(
            await run([...args, '--report', 'r.json']),
            ExitCode.success,
            reason: complained(),
          );
          final report = jsonDecode(
            File(p.join(root.path, 'r.json')).readAsStringSync(),
          );
          return ((report as Map)['tasks'] as List).single
              as Map<String, Object?>;
        }

        final full = await taskRow(['pkg-test']);
        final part = await taskRow([
          'pkg-test',
          '--only',
          'pkgs=packages/lake',
        ]);
        expect(full, isNot(contains('narrowed')));
        expect(part['narrowed'], {
          'kept': 1,
          'of': (full['members']! as List).length,
        });
      });

      test('`--dry-run` prints the narrowed plan', () async {
        expect(
          await run(['--dry-run', 'pkg-test', '--only', 'pkgs=packages/lake']),
          ExitCode.success,
        );
        expect(printed(), contains(p.join(root.path, 'packages', 'lake')));
        expect(printed(), isNot(contains('twk')));
      });
    });

    group('--names', () {
      test('every gate set, task and set, by kind', () async {
        writeFile(r'''
version: 1
gates: [check]
sets:
  flavours: {values: [dev]}
  pkgs: [packages/a]
tasks:
  format: {desc: fail if unformatted, gate: [check], run: [dart, format]}
  test: {desc: run the suite, gate: [check], run: [dart, test]}
  pub: {desc: get packages, each: pkgs, in: $each, run: [dart, pub, get]}
''');
        expect(await run(['--names']), ExitCode.success);
        expect(out, [
          'gate\tcheck\tformat, test',
          'task\tformat\tfail if unformatted',
          'task\ttest\trun the suite',
          'task\tpub\tget packages',
          'set\tflavours\tset of values',
          'set\tpkgs\tset of paths',
        ]);
      });

      test('--completion needs no file', () async {
        expect(await run(['--completion', 'bash']), ExitCode.success);
        expect(printed(), contains('complete -F _xtask xtask'));
      });

      test('the bash script completes from what --names says', () async {
        // The script itself, run by bash, with `xtask` standing for the
        // engine: what reaches COMPREPLY is what a person sees.
        final script = File(p.join(root.path, 'completion.bash'))
          ..writeAsStringSync(completionScript('bash'));
        Future<List<String>> complete(
          String line, {
          // Bash's own default.
          String breaks = ' \t\n"\'@><=;|&(:',
        }) async {
          final result = await Process.run(
            'bash',
            [
              '-c',
              '''
xtask() { printf 'gate\\tcheck\\tformat\\ntask\\tformat\\tf\\ntask\\tfix\\tx\\ntask\\tweb:build\\tw\\nset\\tpkgs\\tp\\n'; }
compopt() { :; }
source ${script.path}
COMP_WORDBREAKS=\$BREAKS
COMP_LINE=\$LINE
COMP_POINT=\${#LINE}
_xtask
printf '%s\\n' "\${COMPREPLY[@]}"
''',
            ],
            environment: {'LINE': line, 'BREAKS': breaks},
          );
          expect(result.exitCode, 0, reason: '${result.stderr}');
          final trimmed = '${result.stdout}'.trim();
          return trimmed.isEmpty ? const [] : trimmed.split('\n');
        }

        expect(await complete('xtask f'), ['format', 'fix']);
        expect(await complete('xtask '), [
          'check',
          'format',
          'fix',
          'web:build',
        ]);
        expect(await complete('xtask --gate '), ['check']);
        expect(await complete('xtask --why f'), ['format', 'fix']);
        expect(await complete('xtask check --only '), ['pkgs=']);
        expect(await complete('xtask -j '), ['auto']);
        expect(await complete('xtask --keep'), ['--keep-going']);
        // Bash replaces only what follows the `:`, so that is the answer.
        expect(await complete('xtask web:bu'), ['build']);
        expect(await complete('xtask --dry-run web:'), ['build']);
        // The option and its value in one word.
        expect(await complete('xtask --gate=ch'), ['check']);
        expect(await complete('xtask --dry-run=web:b'), ['build']);
        expect(await complete('xtask check --only=p'), ['pkgs=']);
        // Where `:` and `=` do not break words, bash replaces all of it.
        expect(await complete('xtask web:bu', breaks: ' '), ['web:build']);
        expect(
          await complete('xtask --gate=ch', breaks: ' '),
          ['--gate=check'],
        );
        // After `--`, the task's own arguments: files, including spaces and
        // clean empty answers on zero matches.
        File(p.join(root.path, 'fixture.txt')).writeAsStringSync('');
        File(p.join(root.path, 'fixture with space.txt')).writeAsStringSync('');
        expect(
          await complete('xtask format -- ${p.join(root.path, 'fixt')}'),
          unorderedEquals([
            p.join(root.path, 'fixture.txt'),
            p.join(root.path, 'fixture with space.txt'),
          ]),
        );
        expect(
          await complete('xtask format -- ${p.join(root.path, 'no_such_')}'),
          isEmpty,
        );
      }, testOn: '!windows');

      test('fish gates option completion behind not after `--`', () {
        final fish = completionScript('fish');
        final optionLines = fish
            .split('\n')
            .where(
              (l) => l.startsWith('complete -c xtask') && l.contains('-l '),
            );
        expect(optionLines, isNotEmpty);
        for (final line in optionLines) {
          expect(line, contains('not __xtask_after_separator'), reason: line);
        }
      });

      test('the zsh and fish scripts are scripts their shells read', () async {
        for (final (shell, check) in [
          ('zsh', ['-n']),
          ('fish', ['--no-execute']),
        ]) {
          final found = await Process.run('which', [shell]);
          if (found.exitCode != 0) {
            continue;
          }
          final script = File(p.join(root.path, 'completion.$shell'))
            ..writeAsStringSync(completionScript(shell));
          final result = await Process.run(shell, [...check, script.path]);
          expect(result.exitCode, 0, reason: '$shell: ${result.stderr}');
        }
      }, testOn: '!windows');
    });

    group('--why', () {
      const chain = '''
version: 1
gates: [check]
tasks:
  install: {desc: a, run: [dart]}
  lint: {desc: b, gate: [check], needs: [install], run: [dart]}
  publish: {desc: d, then: [announce], run: [dart]}
  announce: {desc: e, run: [dart]}
''';

      test('names each entry point and the edges that reach it', () async {
        writeFile(chain);
        expect(await run(['--why', 'install']), ExitCode.success);
        expect(printed(), contains('gate check'));
        expect(printed(), contains('gate check runs lint'));
        expect(printed(), contains('lint needs install'));
      });

      test('a gate set is an entry point of its own', () async {
        // The half that used to be free: a composite was a task, so
        // `entryPoints` found it. A declared gate set has no such edge, and
        // without it `--why` would answer "nothing reaches it" about a task
        // every `check` runs.
        writeFile(chain);
        await run(['--why', 'lint']);
        expect(out.where((l) => !l.startsWith(' ')), contains('gate check'));
      });

      test('a `then:` is reported as one, not as a requirement', () async {
        writeFile(chain);
        await run(['--why', 'announce']);
        expect(printed(), contains('publish then announce'));
      });

      test('an entry point is told it is one', () async {
        writeFile(chain);
        await run(['--why', 'publish']);
        expect(printed(), contains('where a run starts'));
      });

      test('and a gate set is told it is not a task', () async {
        writeFile(chain);
        expect(await run(['--why', 'check']), ExitCode.invalidFile);
        expect(complained(), contains('is a gate set, not a task'));
      });

      test('a task in no plan at all gets the answer, not an error', () async {
        // The only way to be in the file and in no plan: named by something,
        // and everything that names it is in a ring with it. `--validate`
        // reports the ring; the answer here is that no run includes it, which
        // looks from the outside exactly like a task that is checked.
        writeFile('''
version: 1
tasks:
  a: {desc: x, needs: [b], run: [dart]}
  b: {desc: y, needs: [a], run: [dart]}
  c: {desc: z, run: [dart]}
''');
        expect(await run(['--why', 'a']), ExitCode.success);
        expect(printed(), contains('nothing reaches `a`'));
      });

      test('while a lone task IS an entry point, not an orphan', () async {
        writeFile('''
version: 1
tasks:
  a: {desc: x, run: [dart]}
  lonely: {desc: y, run: [dart]}
''');
        await run(['--why', 'lonely']);
        expect(printed(), contains('where a run starts'));
      });

      test('and a name no task answers to is refused', () async {
        writeFile(chain);
        expect(await run(['--why', 'instal']), ExitCode.invalidFile);
        expect(complained(), contains('instal'));
      });
    });

    test('--graph reads the sets and the host, and refuses what a run '
        'would', () async {
      writeFile(r'''
version: 1
gates: [check]
sets:
  packages: {include: [packages/*]}
tasks:
  build: {desc: b, each: packages, in: $each, run: [dart]}
  test: {desc: t, gate: [check], needs: [build], run: [dart]}
  installer: {desc: i, gate: [check], platforms: [windows], run: [dart]}
''');
      for (final package in ['a', 'b']) {
        Directory(p.join(root.path, 'packages', package)).createSync(
          recursive: true,
        );
      }
      expect(await run(['--graph', 'check']), ExitCode.success);
      expect(out, [
        'gate check',
        '├─ test',
        '│  └─ needs build ×2  packages/a, packages/b',
        '└─ installer          ⊘ windows only',
      ]);
      expect(await run(['--graph', 'chek']), ExitCode.invalidFile);
      expect(complained(), contains('did you mean `check`?'));
    });

    test('a bare --graph draws an empty set on its own row, rather than '
        'refusing the whole file for it', () async {
      // The set is only `e2e`'s, and `e2e` is in no gate set: the picture of
      // `check` has nothing to do with it. Named, the task is refused as a
      // run of it would be.
      writeFile(r'''
version: 1
gates: [check]
sets:
  art: {include: ['artifacts/*.js']}
tasks:
  test: {desc: t, gate: [check], run: [dart]}
  e2e: {desc: e, each: art, run: [cat, $each]}
''');
      expect(await run(['--graph']), ExitCode.success, reason: complained());
      expect(printed(), contains('gate check'));
      expect(
        out.singleWhere((line) => line.contains('e2e')),
        matches(RegExp(r'e2e +set `art` is empty$')),
      );
      expect(await run(['--graph', 'e2e']), ExitCode.invalidFile);
      expect(complained(), contains('set `art` is empty'));
    });

    group('running with `-j`', () {
      test('the whole gate still runs, and still passes', () async {
        writeFile('''
version: 1
gates: [check]
tasks:
  lint: {desc: a, gate: [check], run: [ruff]}
  unit: {desc: b, gate: [check], run: [pytest]}
''');
        expect(await run(['check', '-j', '2']), ExitCode.success);
        expect(starter.started, hasLength(2));
      });

      test('and a dry run is never parallel, having nothing to run', () async {
        writeFile('version: 1\ntasks:\n  a: {desc: x, run: [dart]}\n');
        expect(
          await run(['--dry-run', 'a', '--parallel=4']),
          ExitCode.invalidFile,
        );
      });
    });

    group('--check-ci', () {
      void workflow(String yaml) {
        File(p.join(root.path, '.github', 'workflows', 'ci.yml'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(yaml);
      }

      test('a workflow that runs gates passes and says which', () async {
        writeFile(lake);
        workflow('''
jobs:
  analyze:
    steps:
      - uses: actions/checkout@v4
      - run: dart run :xtask ci-analyze
  web:
    steps:
      - run: dart run :xtask ci-web
''');
        expect(await run(['--check-ci']), ExitCode.success);
        expect(
          printed(),
          contains(
            'job `analyze` runs the gate set '
            '`ci-analyze`',
          ),
        );
      });

      test('a step naming a command is refused, and named', () async {
        writeFile(lake);
        workflow('''
jobs:
  analyze:
    steps:
      - run: dart analyze --fatal-infos
''');
        expect(await run(['--check-ci']), ExitCode.invalidFile);
        expect(complained(), contains('dart analyze --fatal-infos'));
      });

      test('a gate no job runs is said out loud and still passes', () async {
        writeFile(lake);
        workflow('''
jobs:
  analyze:
    steps:
      - run: dart run :xtask ci-analyze
''');
        expect(await run(['--check-ci']), ExitCode.success);
        expect(printed(), contains('no job runs'));
        expect(printed(), contains('`ci-web`'));
      });

      test('and no workflow at all is refused, not passed', () async {
        // Otherwise a gate asking this question goes green the day somebody
        // deletes the CI file.
        writeFile(lake);
        expect(await run(['--check-ci']), ExitCode.invalidFile);
      });
    });

    group('--version', () {
      // No `writeFile`: the first thing a bug report needs is no use if it
      // only works in a directory that already works.
      test('answers with no file at all', () async {
        expect(await run(['--version']), ExitCode.success);
        expect(out, ['xtask $packageVersion']);
        expect(err, isEmpty);
      });

      test('and names the tool, not just a number', () async {
        // `0.1.0` on its own says nothing in a bug report pasted out of a
        // terminal that also ran three other commands.
        await run(['--version']);
        expect(out.single, startsWith('xtask '));
      });
    });

    group('--emit-schema', () {
      // No `writeFile` in either of these, deliberately.
      test(
        'answers with no file at all, which is how a repository gets one',
        () async {
          expect(await run(['--emit-schema']), ExitCode.success);
          expect(err, isEmpty);
          expect(printed(), startsWith('{'));
        },
      );

      test('and what it prints is the schema, whole and once', () async {
        // Including the trailing newline the redirect writes: a file that
        // ends without one, or with two, is a diff every editor argues with.
        await run(['--emit-schema']);
        expect('${printed()}\n', xtaskJsonSchema());
      });
    });

    group('--check-schema', () {
      // The comparison this repository makes in a test, for a project that
      // can only run a command.
      File committed(String text) =>
          File(p.join(root.path, 'xtask.schema.json'))..writeAsStringSync(text);

      test('the schema this engine emits is answered 0', () async {
        committed(xtaskJsonSchema());
        expect(
          await run(['--check-schema', 'xtask.schema.json']),
          ExitCode.success,
        );
      });

      test('and so is it with CRLF, or without the last newline', () async {
        committed(xtaskJsonSchema().replaceAll('\n', '\r\n').trimRight());
        expect(
          await run(['--check-schema', 'xtask.schema.json']),
          ExitCode.success,
        );
      });

      test(
        'one that has fallen behind is a 2 that says how to fix it',
        () async {
          committed('{}\n');
          expect(
            await run(['--check-schema', 'xtask.schema.json']),
            ExitCode.invalidFile,
          );
          expect(
            err.join('\n'),
            contains('xtask --emit-schema > xtask.schema.json'),
          );
        },
      );

      test(
        'one that is not UTF-8 is a 2 with a sentence, not a trace',
        () async {
          // What PowerShell 5.1's `>` writes: UTF-16LE with a byte-order mark.
          File(p.join(root.path, 'xtask.schema.json')).writeAsBytesSync([
            0xFF,
            0xFE,
            for (final unit in xtaskJsonSchema().codeUnits) ...[unit, 0],
          ]);
          expect(
            await run(['--check-schema', 'xtask.schema.json']),
            ExitCode.invalidFile,
          );
          expect(err.join('\n'), contains('cannot be read as UTF-8'));
        },
      );

      test(
        'one that cannot be opened says why, not what an encoding would',
        () async {
          final file = File(p.join(root.path, 'xtask.schema.json'))
            ..writeAsStringSync(xtaskJsonSchema());
          Process.runSync('chmod', ['000', file.path]);
          addTearDown(() => Process.runSync('chmod', ['644', file.path]));
          expect(
            await run(['--check-schema', 'xtask.schema.json']),
            ExitCode.invalidFile,
          );
          expect(err.join('\n'), contains('cannot be read ('));
          expect(err.join('\n'), isNot(contains('UTF')));
        },
        testOn: '!windows',
      );

      test('and none at all is a 2 too, not a pass', () async {
        expect(
          await run(['--check-schema', 'xtask.schema.json']),
          ExitCode.invalidFile,
        );
        expect(err.join('\n'), contains('there is no `xtask.schema.json`'));
      });

      test('a path is read from where the command runs', () async {
        Directory(p.join(root.path, 'sub')).createSync();
        File(
          p.join(root.path, 'sub', 'schema.json'),
        ).writeAsStringSync(xtaskJsonSchema());
        expect(
          await run([
            '--check-schema',
            'schema.json',
          ], from: p.join(root.path, 'sub')),
          ExitCode.success,
        );
      });
    });

    group('--dry-run', () {
      test('prints the plan and starts nothing', () async {
        writeFile('''
version: 1
tasks:
  install: {desc: x, run: [dart, pub, get]}
  build: {desc: x, needs: [install], in: sub, run: [dart, compile]}
''');
        expect(await run(['--dry-run', 'build']), ExitCode.success);
        expect(out.first, 'plan: install, build');
        expect(printed(), contains('run  /bin/dart compile'));
        expect(printed(), contains(p.join(root.path, 'sub')));
        expect(starter.started, isEmpty);
      });

      test('and no sections, because it folds nothing', () async {
        writeFile('version: 1\ntasks:\n  a: {desc: x, run: [dart, test]}\n');
        await run(['--dry-run', 'a'], environment: {'GITHUB_ACTIONS': 'true'});
        expect(printed(), isNot(contains('::group::')));
        expect(
          printed(),
          isNot(contains('──')),
          reason: 'nor the plain section header, which is what it would use',
        );
      });
    });

    group('the usage', () {
      test('is the error message a refused invocation gets', () async {
        expect(await run(['--emit-ci']), ExitCode.invalidFile);
        expect(complained(), contains('usage:'));
        expect(complained(), contains('--emit-ci'));
      });

      test('and asking for it is not an error', () async {
        expect(await run(['--help']), ExitCode.success);
        expect(printed(), contains('xtask --validate'));
        expect(err, isEmpty);
      });

      test('it names every mode the usage lists, and no other', () async {
        // Two lists of the flags — the parser's and this text — is exactly
        // the drift The duplicate list is about, and they sit ten lines apart.
        await run(['--help']);
        for (final mode in {...modes, '--gate'}) {
          expect(printed(), contains(mode), reason: '$mode is missing');
        }
      });
    });

    group('completion script', () {
      test(
        'bash completion does not evaluate command substitution in names',
        testOn: '!windows',
        () async {
          final whichBash = await Process.run('which', ['bash']);
          if (whichBash.exitCode != 0) {
            markTestSkipped('bash not available');
            return;
          }
          final binDir = Directory(p.join(root.path, 'bin'))..createSync();
          final pwned = File(p.join(root.path, 'pwned'));
          final fakeXtask = File(p.join(binDir.path, 'xtask'))
            ..writeAsStringSync('''
#!/bin/sh
if [ "\$1" = "--names" ]; then
  printf 'task\\t\$(touch %s)\\n' '${pwned.path}'
  printf 'task\\tsafe\\n'
fi
''');
          await Process.run('chmod', ['+x', fakeXtask.path]);
          final script = completionScript('bash');
          final bashCmd =
              '$script\n'
              'COMP_LINE="xtask s"\n'
              'COMP_POINT=\${#COMP_LINE}\n'
              '_xtask\n'
              'printf "%s\\n" "\${COMPREPLY[@]}"\n';
          final result = await Process.run(
            'bash',
            ['-c', bashCmd],
            environment: {'PATH': '${binDir.path}:/usr/bin:/bin'},
          );
          expect(result.exitCode, 0, reason: '${result.stderr}');
          expect(pwned.existsSync(), isFalse);
          expect((result.stdout as String).trim(), 'safe');
        },
      );
    });
  });
}
