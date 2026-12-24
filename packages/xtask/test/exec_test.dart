import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/src/admission.dart';
import 'package:xtask/src/bodies.dart';
import 'package:xtask/src/budget.dart';
import 'package:xtask/src/context.dart';
import 'package:xtask/src/errors.dart';
import 'package:xtask/src/exec.dart';
import 'package:xtask/src/executables.dart';
import 'package:xtask/src/exit_codes.dart';
import 'package:xtask/src/graph.dart';
import 'package:xtask/src/markers.dart';
import 'package:xtask/src/model.dart';
import 'package:xtask/src/parse.dart';
import 'package:xtask/src/primitives.dart';
import 'package:xtask/src/process.dart';
import 'package:xtask/src/report.dart';
import 'package:xtask/src/style.dart';
import 'package:xtask/testing.dart';

import 'helpers.dart';

/// A clock that advances by [step] every time it is read.
///
/// Every task reads it twice — once before and once after — so each takes
/// exactly [step], and a summary a test can assert to the tenth of a second.
DateTime Function() ticking(Duration step) {
  var at = DateTime.utc(2026);
  return () {
    final was = at;
    at = at.add(step);
    return was;
  };
}

/// One process the executor asked for.
final class Started {
  Started(
    this.executable,
    this.arguments,
    this.workingDirectory,
    this.environment,
    this.runInShell,
    this.timeout, [
    this.stdin,
    this.interactive = false,
  ]);

  final String executable;
  final List<String> arguments;
  final String workingDirectory;
  final Map<String, String> environment;
  final bool runInShell;
  final Duration? timeout;
  final String? stdin;
  final bool interactive;
}

/// A starter that records instead of spawning.
///
/// Everything worth asserting here is WHICH processes would start and with
/// what — the order, the directory, the environment, what happens after a
/// failure, which member of an `each:` was reached. None of that needs a real
/// process, and a suite that started one would depend on a toolchain to say
/// anything at all.
final class FakeStarter implements ProcessStarter {
  FakeStarter([this.codes = const {}]);

  /// Exit code per executable name; anything unlisted succeeds.
  final Map<String, int> codes;
  final started = <Started>[];

  /// Executables to hold part-way through, by name.
  ///
  /// A held process has started and not finished, which is the only state in
  /// which "are these two running at once" is a question with an answer.
  final holds = <String, Completer<void>>{};

  /// Executables started with no output sink — the streaming path, where the
  /// child writes straight through and nothing is collected.
  final streamed = <String>[];

  /// Which executables were given a reason to stop early, by name.
  final stoppable = <String, Future<void>>{};

  /// Executables that, once asked to stop, take until this completes to
  /// end — a body that traps the `SIGTERM` and is given its grace.
  final lingers = <String, Completer<void>>{};

  /// Executables that cannot be started at all, by name.
  ///
  /// `Process.start` throws rather than answering when the working directory
  /// is not there, so a fake that can only return an exit code cannot reach
  /// the case at all — which is why nothing here caught it for so long.
  final refuses = <String>{};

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
    final name = p.basename(executable);
    if (output == null) {
      streamed.add(name);
    }
    if (until != null) {
      // The real starter kills the process; here it is enough to answer the
      // way a stopped one does.
      stoppable[name] = until;
    }
    if (refuses.contains(name)) {
      throw ProcessException(
        executable,
        arguments,
        'No such file or directory',
        2,
      );
    }
    started.add(
      Started(
        executable,
        arguments,
        workingDirectory,
        environment,
        runInShell,
        timeout,
        stdin,
        interactive,
      ),
    );
    // Two lines with a pause between them: enough to tell output that was
    // collected and printed whole from output that arrived interleaved.
    (output ?? (_) {})('$name speaking');
    if (until != null) {
      final stopped = await Future.any([
        holds[name]?.future.then((_) => false) ?? Future.value(false),
        until.then((_) => true),
      ]);
      if (stopped) {
        await lingers[name]?.future;
        return ProcessStarter.interrupted;
      }
    } else {
      await holds[name]?.future;
    }
    (output ?? (_) {})('$name again');
    return codes[name] ?? ExitCode.success;
  }

  /// What a captured executable prints, by name: its stdout and its stderr.
  final prints = <String, (String, String)>{};

  /// Executables run through `capture`, in order.
  final captured = <Started>[];

  /// Executables whose capture was given a reason to stop early, by name.
  final stoppableCaptures = <String>[];

  /// Executables whose capture was shown as well as kept, by name.
  final echoed = <String>[];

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
    final name = p.basename(executable);
    if (until != null) {
      stoppableCaptures.add(name);
    }
    if (refuses.contains(name)) {
      throw ProcessException(
        executable,
        arguments,
        'No such file or directory',
        2,
      );
    }
    if (echo != null) {
      echoed.add(name);
    }
    captured.add(
      Started(
        executable,
        arguments,
        workingDirectory,
        environment,
        runInShell,
        timeout,
        stdin,
      ),
    );
    final (out, err) = prints[name] ?? ('', '');
    if (echo != null) {
      for (final text in [out, err]) {
        const LineSplitter().convert(text).forEach(echo);
      }
    }
    return (
      exitCode: codes[name] ?? ExitCode.success,
      stdout: out,
      stderr: err,
    );
  }
}

void main() {
  _admissionTable();
  _howAWaitEnds();
  late Directory root;
  late FakeStarter starter;
  late List<String> logged;

  setUp(() {
    root = tempRepo('exec');
    starter = FakeStarter();
    logged = [];
  });

  void given(List<String> paths) {
    for (final path in paths) {
      File(p.join(root.path, p.joinAll(p.posix.split(path))))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
    }
  }

  /// A resolver that finds every bare name at `/bin/<name>`, so the cases
  /// below are about execution rather than about the resolver.
  ExecutableResolver resolverFor({
    Set<String> shims = const {},
    OperatingSystem? os,
  }) => ExecutableResolver(
    environment: const {'PATH': '/bin'},
    windows: shims.isNotEmpty || os == OperatingSystem.windows,
    os: os,
    isRunnable: (path) => !p.basename(path).startsWith('missing'),
  );

  Future<int> runFile(
    String yaml,
    String task, {
    bool keepGoing = false,
    int concurrency = 1,
    List<String> passed = const [],
    Map<String, Verb> verbs = const {},
    Map<String, String> environment = const {},
    ExecutableResolver? resolver,
    LogMarkers markers = const PlainMarkers(),
    Duration step = const Duration(milliseconds: 100),
    void Function(RunSoFar run)? reportTo,
    Interruption? interruption,
    Style style = Style.plain,
  }) {
    final file = parseXtaskFile(yaml);
    return Executor(
      bodies: BodyResolver(
        root: root.path,
        resolver: resolver ?? resolverFor(),
        sets: file.sets,
        verbs: verbs,
        environment: environment,
        fileEnvironment: file.env,
        passedThrough: (task: task, arguments: passed),
      ),
      starter: starter,
      log: logged.add,
      markers: markers,
      now: ticking(step),
      keepGoing: keepGoing,
      concurrency: concurrency,
      reportTo: reportTo,
      interruption: interruption,
      style: style,
    ).run(planRun(file, task));
  }

  test('the heading and the summary are drawn in the one style', () async {
    // One style, given to the executor: the markers it was handed draw in
    // it, so a heading and the summary under it cannot disagree.
    await runFile(
      'version: 1\n'
          'tasks:\n'
          '  a: {desc: x, run: [dart]}\n'
          '  b: {desc: x, needs: [a], run: [dart]}\n',
      'b',
      style: Style.ansi,
    );
    expect(logged, contains('\x1B[1m── a ──\x1B[0m'));
    expect(logged, contains(startsWith('\x1B[32m✓\x1B[0m a')));
  });

  group('an empty set that feeds `remove` says what shape it wants', () {
    test(
      'because a glob set for a clean task is green once and red after',
      () async {
        // The one shape that passes on the first run and refuses on the second:
        // a glob matches the build output, then matches nothing once the task
        // has done its job. The general refusal is about sets and says nothing
        // about the one thing that would fix it.
        final code = await runFile(
          'version: 1\n'
              "sets:\n  outs:\n    include: ['build/**']\n"
              'tasks:\n'
              r'  clean: {desc: x, do: remove, all: outs, args: [$all]}'
              '\n',
          'clean',
          verbs: builtInVerbs,
        );
        expect(code, ExitCode.invalidFile);
        expect(logged.join('\n'), contains('list of literal patterns'));
      },
    );

    test('and an ordinary empty set is not given that advice', () async {
      final code = await runFile(
        'version: 1\n'
            "sets:\n  srcs:\n    include: ['lib/**.dart']\n"
            'tasks:\n'
            r'  fmt: {desc: x, run: [dart, format, $all], all: srcs}'
            '\n',
        'fmt',
      );
      expect(code, ExitCode.invalidFile);
      expect(logged.join('\n'), isNot(contains('list of literal patterns')));
    });
  });

  group('a `run:` body becomes one process, as argv', () {
    test('and the echo renders it the way a failure will', () async {
      // One run said `ls no such dir` while the failure two lines under it
      // said `ls 'no such dir' ''` — the same three arguments, rendered as
      // four and as three. `--dry-run` agrees with the second, so the plan and
      // the transcript of one task contradicted each other.
      await runFile(
        'version: 1\ntasks:\n'
            "  a: {desc: x, run: [dart, test, 'a b', '']}\n",
        'a',
      );
      expect(logged.join('\n'), contains("test 'a b' ''"));
    });

    test('argv is not a string anybody splits', () async {
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, run: [dart, analyze, --fatal-infos]}\n',
        'a',
      );
      expect(code, ExitCode.success);
      expect(starter.started.single.arguments, ['analyze', '--fatal-infos']);
    });

    test('`args:` are appended to the body', () async {
      await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, run: [dart, format],'
            ' args: [--set-exit-if-changed]}\n',
        'a',
      );
      expect(starter.started.single.arguments, [
        'format',
        '--set-exit-if-changed',
      ]);
    });

    test('`all` puts the resolved members where the marker is', () async {
      given(['a.lake', 'b.lake']);
      await runFile(
        'version: 1\n'
            "sets:\n  srcs: {include: ['**/*.lake']}\n"
            'tasks:\n'
            '  a: {desc: x, run: [fmt, \$all], all: srcs}\n',
        'a',
      );
      expect(starter.started.single.arguments, ['a.lake', 'b.lake']);
    });

    test(
      'an unresolvable executable is a MISSING TOOL, not a failure',
      () async {
        // the exit code table gives it its own code because "Dart is not
        // installed" and "the code is broken" are repaired by different people.
        final code = await runFile(
          'version: 1\ntasks:\n  a: {desc: x, run: [missing-tool]}\n',
          'a',
        );
        expect(code, ExitCode.missingTool);
        expect(starter.started, isEmpty, reason: 'asked before it is started');
        expect(logged.join('\n'), contains('not installed'));
      },
    );
  });

  group('a task outside its `platforms:` is skipped, and says so', () {
    // Run on Linux, about all three: the machine is injected, as `windows`
    // always was, or the rule for the other two ships untested.
    Future<(int, List<Ended>)> on(
      OperatingSystem os,
      String yaml,
      String task, {
      bool keepGoing = false,
    }) async {
      final reports = <RunSoFar>[];
      final code = await runFile(
        yaml,
        task,
        keepGoing: keepGoing,
        resolver: resolverFor(os: os),
        reportTo: reports.add,
      );
      return (code, reports.last.tasks);
    }

    const linuxOnly =
        'version: 1\ntasks:\n'
        '  install: {desc: x, platforms: [linux], run: [install]}\n';

    test('on the platform it names, it runs', () async {
      final (code, tasks) = await on(
        OperatingSystem.linux,
        linuxOnly,
        'install',
      );
      expect(code, ExitCode.success);
      expect(starter.started.map((s) => s.executable), ['/bin/install']);
      expect(tasks.single.result, Result.passed);
    });

    test(
      'elsewhere it does not, the run passes, and the summary names it',
      () async {
        final (code, tasks) = await on(
          OperatingSystem.macos,
          linuxOnly,
          'install',
        );
        expect(code, ExitCode.success);
        expect(starter.started, isEmpty);
        expect(logged, contains('⊘ install  linux only'));
        // `skipped`, not `passed`: nothing ran, and a report that said it
        // passed would say something about this machine that is not true.
        expect(tasks.single.result, Result.skipped);
        expect(tasks.single.why, 'linux only');
        expect(tasks.single.took, isNull);
      },
    );

    test('on Windows too, naming every platform it is for', () async {
      final (code, tasks) = await on(
        OperatingSystem.windows,
        'version: 1\ntasks:\n'
            '  a: {desc: x, platforms: [linux, macos], run: [a]}\n',
        'a',
      );
      expect(code, ExitCode.success);
      expect(starter.started, isEmpty);
      expect(tasks.single.why, 'linux and macos only');
    });

    test('what needs it runs, as though it had passed', () async {
      final (code, tasks) = await on(
        OperatingSystem.macos,
        'version: 1\ntasks:\n'
            '  install: {desc: x, platforms: [linux], run: [install]}\n'
            '  smoke: {desc: y, needs: [install], run: [smoke]}\n',
        'smoke',
      );
      expect(code, ExitCode.success);
      expect(starter.started.map((s) => s.executable), ['/bin/smoke']);
      expect(
        [for (final t in tasks) (t.name, t.result)],
        [
          ('install', Result.skipped),
          ('smoke', Result.passed),
        ],
      );
    });

    test('and so does what follows it by `then:`', () async {
      final (code, _) = await on(
        OperatingSystem.macos,
        'version: 1\ntasks:\n'
            '  install: {desc: x, platforms: [linux], run: [install], '
            'then: [announce]}\n'
            '  announce: {desc: y, run: [announce]}\n',
        'install',
      );
      expect(code, ExitCode.success);
      expect(starter.started.map((s) => s.executable), ['/bin/announce']);
    });

    test(
      'what it needs still runs, and a failure there still counts',
      () async {
        // The skip is decided where the task would have begun: what it needs
        // is in the plan like any requirement, and a dependent of it does not
        // pass over a failure two steps back.
        starter = FakeStarter({'build': 1});
        final (code, tasks) = await on(
          OperatingSystem.macos,
          'version: 1\ntasks:\n'
              '  build: {desc: b, run: [build]}\n'
              '  install: {desc: x, platforms: [linux], needs: [build], '
              'run: [install]}\n'
              '  smoke: {desc: y, needs: [install], run: [smoke]}\n',
          'smoke',
          keepGoing: true,
        );
        expect(code, ExitCode.taskFailed);
        expect(starter.started.map((s) => s.executable), ['/bin/build']);
        expect(tasks[1].why, const NeedsStopped('build').sentence);
        expect(tasks[2].why, const NeedsStopped('install').sentence);
      },
    );
  });

  group('the run stops at the first failure', () {
    test('and the tasks after it do not run', () async {
      starter = FakeStarter({'boom': 1});
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, needs: [b], run: [after]}\n'
            '  b: {desc: y, run: [boom]}\n',
        'a',
      );
      expect(code, ExitCode.taskFailed);
      expect(starter.started.map((s) => s.executable), ['/bin/boom']);
    });

    test('the report names the task and the code', () async {
      starter = FakeStarter({'boom': 7});
      await runFile('version: 1\ntasks:\n  a: {desc: x, run: [boom]}\n', 'a');
      expect(logged.join('\n'), contains('task `a` failed with exit code 7'));
    });
  });

  group('`each:` runs the body once per member, sequentially', () {
    test('in the order the set gives', () async {
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs: [one, two, three]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}'
            '\n',
        'a',
      );
      expect(
        starter.started.map((s) => p.basename(s.workingDirectory)),
        ['one', 'two', 'three'],
      );
    });

    test(
      'and the member is named as it goes, not only when it fails',
      () async {
        // Six identical lines from one `each:` over six packages is a log that
        // makes somebody run all six again to find out which one is which.
        await runFile(
          'version: 1\n'
              'sets:\n  pkgs: [one, two]\n'
              'tasks:\n'
              r'  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}'
              '\n',
          'a',
        );
        expect(logged.join('\n'), contains('a [one]: '));
        expect(logged.join('\n'), contains('a [two]: '));
      },
    );

    test('a failure stops at that member, and the member is NAMED', () async {
      // the run asks for the member by name. "The tests failed" over six
      // packages is a report that makes somebody run all six again by hand.
      starter = FakeStarter({'dart': 1});
      final code = await runFile(
        'version: 1\n'
            'sets:\n  pkgs: [one, two, three]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}'
            '\n',
        'a',
      );
      expect(code, ExitCode.taskFailed);
      expect(starter.started, hasLength(1), reason: 'stopped at the first');
      expect(logged.join('\n'), contains('at `one`'));
    });
  });

  group('a set that expands to nothing stops the task, not the process', () {
    // sets makes it an error and `--validate` catches it without running
    // anything — but somebody who did not validate first reaches it here, and
    // it used to escape `run` altogether: past the exit code and past the
    // section markers, leaving a group open around a task that had already
    // stopped.
    test('and answers 2, because the file is what is wrong', () async {
      final code = await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [packages/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}'
            '\n',
        'a',
      );
      expect(code, ExitCode.invalidFile);
      expect(logged.join('\n'), contains('task `a` cannot run'));
      expect(starter.started, isEmpty);
    });

    test('the same for `all:`, which fails one step later', () async {
      final code = await runFile(
        'version: 1\n'
            'sets:\n  src:\n    include: [lib/*.dart]\n'
            'tasks:\n  a: {desc: x, all: src, run: [dart, format, \$all]}\n',
        'a',
      );
      expect(code, ExitCode.invalidFile);
      expect(logged.join('\n'), contains('task `a` cannot run'));
    });
  });

  group('what each task took, after everything, outside every section', () {
    // a CI job runs one invocation, so the job's own duration is the
    // duration of the whole gate and "which task took four minutes" has no
    // answer anywhere else.
    test('one line per task that ran, in the order it ran', () async {
      await runFile(
        'version: 1\ntasks:\n'
            '  install: {desc: x, run: [dart, pub, get]}\n'
            '  build: {desc: x, needs: [install], run: [dart, compile]}\n',
        'build',
      );
      expect(
        logged,
        containsAllInOrder(['✓ install  0.1s', '✓ build    0.1s']),
      );
    });

    test('and a total, once there is more than one of them', () async {
      await runFile(
        'version: 1\ntasks:\n'
            '  install: {desc: x, run: [dart, pub, get]}\n'
            '  build: {desc: x, needs: [install], run: [dart, compile]}\n',
        'build',
      );
      expect(logged.last, '  total    0.2s');
    });

    test(
      'but no total for a single task, which would just repeat it',
      () async {
        await runFile('version: 1\ntasks:\n  a: {desc: x, run: [dart]}\n', 'a');
        expect(logged.last, '✓ a  0.1s');
        expect(logged.join('\n'), isNot(contains('total')));
      },
    );

    test('the task that FAILED is timed too', () async {
      // Where a run spent itself before it broke is most of what somebody
      // wants from a red job, and it is the one the naive version drops.
      starter = FakeStarter({'dart': 1});
      await runFile(
        'version: 1\ntasks:\n  boom: {desc: x, run: [dart, test]}\n',
        'boom',
      );
      expect(logged.last, '✗ boom  0.1s  exit 1');
    });

    test('a long one is minutes and seconds, not 154.0s', () async {
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart]}\n',
        'a',
        step: const Duration(seconds: 94),
      );
      expect(logged.last, '✓ a  1m 34s');
    });

    test('and it lands AFTER the last section closes', () async {
      // A line inside a `::group::` is folded away with it, and the moment
      // somebody wants a duration is exactly the moment they have expanded
      // nothing.
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart]}\n',
        'a',
        markers: const GitHubMarkers(),
      );
      expect(
        logged.lastIndexOf('::endgroup::'),
        lessThan(logged.indexWhere((l) => l.startsWith('✓ a  '))),
      );
    });
  });

  group('the line that says it broke is the line that reproduces it', () {
    test('the command and the directory, not just the exit code', () async {
      starter = FakeStarter({'dart': 1});
      await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, in: sub, run: [dart, test],'
            ' args: ["--name", "two words"]}\n',
        'a',
      );
      final failure = logged.firstWhere((l) => l.contains('failed'));
      expect(failure, contains("run  /bin/dart test --name 'two words'"));
      expect(failure, contains('in   ${p.join(root.path, 'sub')}'));
    });

    test("and under `each:` it is that member's directory", () async {
      starter = FakeStarter({'dart': 1});
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs: [one, two]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}'
            '\n',
        'a',
      );
      final failure = logged.firstWhere((l) => l.contains('failed'));
      expect(failure, contains('at `one`'));
      expect(failure, contains('in   ${p.join(root.path, 'one')}'));
    });

    test('a verb reports the name written in the file', () async {
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: regen, args: [--all]}\n',
        'a',
        verbs: {'regen': (context) async => 3},
      );
      final failure = logged.firstWhere((l) => l.contains('failed'));
      expect(failure, contains('do   regen --all'));
    });

    test('and it is rendered by the same code `--dry-run` prints', () async {
      // Two renderings of one value would drift, and the drift shows up as a
      // dry run promising a command a failure then reports differently.
      starter = FakeStarter({'dart': 1});
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart, test]}\n',
        'a',
      );
      final failure = logged.firstWhere((l) => l.contains('failed'));
      expect(failure, endsWith('  in   ${root.path}'));
      // And the task's name is not repeated under itself: `describe`'s first
      // line is a header for a plan listing, and the failure already said
      // which task this is.
      expect(failure.split('\n')[1], startsWith('  run  '));
    });
  });

  group('arguments from the command line land last', () {
    test('after `args:` and after the expanded `all:`', () async {
      // Where a command line belongs: able to add to what the file already
      // said, rather than buried in front of it.
      given(['lib/a.dart']);
      await runFile(
        'version: 1\n'
            'sets:\n  src:\n    include: [lib/*.dart]\n'
            'tasks:\n'
            r'  a: {desc: x, run: [dart, format], args: [--fix, $all],'
            ' all: src}\n',
        'a',
        passed: ['--line-length', '100'],
      );
      expect(starter.started.single.arguments, [
        'format',
        '--fix',
        'lib/a.dart',
        '--line-length',
        '100',
      ]);
    });

    test('every member of an `each:` gets them', () async {
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs: [one, two]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}'
            '\n',
        'a',
        passed: ['-n', 'x'],
      );
      expect(starter.started.map((s) => s.arguments), [
        ['test', '-n', 'x'],
        ['test', '-n', 'x'],
      ]);
    });

    test('and a verb is handed them like any other argument', () async {
      late List<String> seen;
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: regen, args: [--all]}\n',
        'a',
        passed: ['--only', 'x'],
        verbs: {
          'regen': (context) async {
            seen = context.args;
            return ExitCode.success;
          },
        },
      );
      expect(seen, ['--all', '--only', 'x']);
    });
  });

  group('--keep-going reports every failure, not the first', () {
    // `--validate`'s own argument, applied where it also holds: "a gate that
    // reports one problem per run makes somebody fix, rerun, fix, rerun" is
    // word for word `xtask check` — formatting red, fix, analyser red, fix,
    // tests red.
    const three =
        'version: 1\ntasks:\n'
        '  fmt: {desc: a, run: [dart, format]}\n'
        '  lint: {desc: b, needs: [fmt], run: [ruff]}\n'
        '  unit: {desc: c, needs: [fmt], run: [pytest]}\n'
        '  all: {desc: d, needs: [lint, unit]}\n';

    test(
      'without it, the run stops at the first — still the default',
      () async {
        starter = FakeStarter({'ruff': 1, 'pytest': 1});
        expect(await runFile(three, 'all'), ExitCode.taskFailed);
        expect(
          starter.started.map((s) => p.basename(s.executable)),
          ['dart', 'ruff'],
          reason: 'pytest must not have been reached',
        );
      },
    );

    test('with it, the independent ones still run', () async {
      starter = FakeStarter({'ruff': 1, 'pytest': 1});
      expect(
        await runFile(three, 'all', keepGoing: true),
        ExitCode.taskFailed,
      );
      expect(
        starter.started.map((s) => p.basename(s.executable)),
        ['dart', 'ruff', 'pytest'],
      );
    });

    test('and every one of them is reported where it happened', () async {
      starter = FakeStarter({'ruff': 1, 'pytest': 1});
      await runFile(three, 'all', keepGoing: true);
      expect(logged.join('\n'), contains('task `lint` failed'));
      expect(logged.join('\n'), contains('task `unit` failed'));
    });

    test('a task whose requirement failed does NOT run', () async {
      // Its own failure would be a consequence of the first one, and a mode
      // that reported both would bury the cause in its own noise.
      starter = FakeStarter({'dart': 1});
      await runFile(three, 'all', keepGoing: true);
      expect(starter.started, hasLength(1), reason: 'only `fmt` was reached');
    });

    test('and it is NAMED, because a task that silently did not happen '
        'reads exactly like one that passed', () async {
      starter = FakeStarter({'dart': 1});
      await runFile(three, 'all', keepGoing: true);
      expect(
        logged.join('\n'),
        summaryRow('⊘', 'lint', 'needs `fmt`, which did not pass'),
      );
      expect(
        logged.join('\n'),
        summaryRow('⊘', 'unit', 'needs `fmt`, which did not pass'),
      );
    });

    test('skipping carries through a task that was itself skipped', () async {
      starter = FakeStarter({'dart': 1});
      await runFile(three, 'all', keepGoing: true);
      expect(
        logged.join('\n'),
        summaryRow('⊘', 'all', 'needs `lint`, which did not pass'),
      );
    });

    test('a plain failure answers for the run, not a continuation', () async {
      // Keyed by plan position alone, the earliest failure won — and a
      // continuation always sits before the unrelated tasks that come after
      // its origin, so a run where an ordinary task ALSO failed answered 4:
      // "the body succeeded and only a `then:` after it did not". That is the
      // one code that must not be claimed loosely; the registry has already
      // taken the upload it describes.
      const both =
          'version: 1\ntasks:\n'
          '  a: {desc: a, run: [dart], then: [a_check]}\n'
          '  a_check: {desc: b, run: [ruff]}\n'
          '  b: {desc: c, run: [pytest]}\n'
          '  all: {desc: d, needs: [a, b]}\n';
      starter = FakeStarter({'ruff': 1, 'pytest': 1});
      expect(
        await runFile(both, 'all', keepGoing: true),
        ExitCode.taskFailed,
      );
    });

    test('and a continuation alone still answers 4', () async {
      const both =
          'version: 1\ntasks:\n'
          '  a: {desc: a, run: [dart], then: [a_check]}\n'
          '  a_check: {desc: b, run: [ruff]}\n'
          '  b: {desc: c, run: [pytest]}\n'
          '  all: {desc: d, needs: [a, b]}\n';
      starter = FakeStarter({'ruff': 1});
      expect(
        await runFile(both, 'all', keepGoing: true),
        ExitCode.continuationFailed,
      );
    });

    test('the summary lists what failed and what did not run', () async {
      starter = FakeStarter({'ruff': 1, 'pytest': 1});
      await runFile(three, 'all', keepGoing: true);
      final summary = logged.join('\n');
      expect(summary, summaryRow('✗', 'lint', 'exit 1'));
      expect(summary, summaryRow('✗', 'unit', 'exit 1'));
      expect(
        summary,
        summaryRow('⊘', 'all', 'needs `lint`, which did not pass'),
      );
    });

    test('and it is the last thing printed, one row per task', () async {
      // It was two blocks, the timing and then what failed and was skipped;
      // a task's time and its fate now share its row, in plan order.
      starter = FakeStarter({'ruff': 1, 'pytest': 1});
      await runFile(three, 'all', keepGoing: true);
      final tree = logged.sublist(logged.lastIndexOf('') + 1);
      // Each row up to its first column gap: the mark and the name.
      expect(tree.map((l) => l.trimLeft().split(RegExp(' {2,}')).first), [
        '✓ fmt',
        '✗ lint',
        '✗ unit',
        '⊘ all',
        'total',
      ]);
    });

    test(
      'a lone skip IS reported — nothing else ever mentions it',
      () async {
        // A failure prints itself where it happens; a skip does not. Counting
        // the two together suppressed the only line that would have said a
        // task did not run, in a run that then answered 0.
        starter = FakeStarter({'dart': 1});
        await runFile(
          'version: 1\ntasks:\n'
              '  fmt: {desc: a, run: [dart]}\n'
              '  lint: {desc: b, needs: [fmt], run: [ruff]}\n',
          'lint',
          keepGoing: true,
        );
        expect(
          logged.join('\n'),
          summaryRow('⊘', 'lint', 'needs `fmt`, which did not pass'),
        );
      },
    );

    test(
      'a single failure has its row, as every task does',
      () async {
        // It used to get no summary: it had printed itself already. The row
        // is also its time, which was printed for it anyway, and a tree with
        // every task but the red one reads as a run with nothing red.
        starter = FakeStarter({'dart': 1});
        await runFile(
          'version: 1\ntasks:\n  a: {desc: x, run: [dart]}\n',
          'a',
          keepGoing: true,
        );
        expect(logged.last, '✗ a  0.1s  exit 1');
      },
    );

    test('the exit code is the FIRST failure, however many follow', () async {
      // A code is the shortest possible bug report about one failure, and a
      // run with two cannot honestly claim to be about both. Here the first is
      // a missing tool (3) and the second a task that ran and failed (1).
      starter = FakeStarter({'pytest': 1});
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  lint: {desc: a, run: [missing-linter]}\n'
            '  unit: {desc: b, run: [pytest]}\n'
            '  all: {desc: c, needs: [lint, unit]}\n',
        'all',
        keepGoing: true,
      );
      expect(code, ExitCode.missingTool);
      expect(logged.join('\n'), summaryRow('✗', 'unit', 'exit 1'));
    });

    test('a failed publish is not announced anyway', () async {
      // The `then:` rule does not change: a continuation runs after a body
      // that SUCCEEDED, and --keep-going does not turn it into "run it either
      // way".
      starter = FakeStarter({'publish': 1});
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  publish: {desc: a, then: [announce], run: [publish]}\n'
            '  announce: {desc: b, run: [announce]}\n',
        'publish',
        keepGoing: true,
      );
      expect(code, ExitCode.taskFailed);
      expect(starter.started.map((s) => p.basename(s.executable)), ['publish']);
      expect(
        logged.join('\n'),
        summaryRow('⊘', 'announce', 'follows `publish`, which did not pass'),
      );
    });

    test('and a continuation that fails on its own is still 4', () async {
      starter = FakeStarter({'announce': 1});
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  publish: {desc: a, then: [announce], run: [publish]}\n'
            '  announce: {desc: b, run: [announce]}\n',
        'publish',
        keepGoing: true,
      );
      expect(code, ExitCode.continuationFailed);
      expect(
        logged.join('\n'),
        contains(
          continuationNotice(
            body: 'publish',
            continuation: 'announce',
          ),
        ),
      );
    });
  });

  group('`timeout:` reaches the starter, which is the only thing that can '
      'enforce it', () {
    test('as a duration on the process it limits', () async {
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, timeout: 300, run: [dart]}\n',
        'a',
      );
      expect(starter.started.single.timeout, const Duration(seconds: 300));
    });

    test('and nothing at all when the task set none', () async {
      await runFile('version: 1\ntasks:\n  a: {desc: x, run: [dart]}\n', 'a');
      expect(starter.started.single.timeout, isNull);
    });

    test(
      'under `each:` it is a limit per member, not for all of them',
      () async {
        // Six packages with a limit of five minutes is thirty minutes of
        // patience, not five: the question the key answers is whether one of
        // them has hung.
        await runFile(
          'version: 1\n'
              'sets:\n  pkgs: [one, two]\n'
              'tasks:\n'
              r'  a: {desc: x, each: pkgs, in: $each, timeout: 60,'
              ' run: [dart, test]}'
              '\n',
          'a',
        );
        expect(
          starter.started.map((s) => s.timeout),
          [const Duration(seconds: 60), const Duration(seconds: 60)],
        );
      },
    );
  });

  group('a killed task is reported as killed, not as a number', () {
    test('the message names the limit it overran', () async {
      // 124 is what a killed process answers with and what a shell wrapping
      // this already checks for — and it is a number nobody reads as "it
      // hung".
      starter = FakeStarter({'dart': ProcessStarter.timedOut});
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, timeout: 30, run: [dart]}\n',
        'a',
      );
      final failure = logged.firstWhere((l) => l.contains('task `a`'));
      expect(failure, contains('timeout: 30'));
      expect(failure, contains('killed'));
    });

    test('and the same code without a limit is just a failure', () async {
      // Not a claim the engine cannot support: without a `timeout:` there is
      // no reason to read 124 as anything but what the program returned.
      starter = FakeStarter({'dart': ProcessStarter.timedOut});
      await runFile('version: 1\ntasks:\n  a: {desc: x, run: [dart]}\n', 'a');
      final failure = logged.firstWhere((l) => l.contains('task `a`'));
      expect(failure, contains('exit code 124'));
      expect(failure, isNot(contains('killed')));
    });
  });

  group('one walk, whether or not it runs things at once', () {
    const three =
        'version: 1\ntasks:\n'
        '  boom: {desc: a, run: [ruff]}\n'
        '  other: {desc: b, run: [pytest]}\n'
        '  all: {desc: c, needs: [boom, other]}\n';

    test('at one task in flight, nothing is held back', () async {
      // the promise of live output, and the only way this merge could have done
      // harm: the parallel walk collects a task's lines and prints them when it
      // ends, and doing that at one task a time would have silently stopped a
      // long run being watchable.
      //
      // What is watched is the ENGINE's own lines — the section header and the
      // command. A body's own output never passes through here unbuffered:
      // the run gets that by inheriting the terminal, which is why the fake
      // starter writes to the `output` sink only when it is given one.
      starter = FakeStarter()..holds['ruff'] = Completer<void>();
      final running = runFile(three, 'all');
      await pumpEventQueue();
      expect(
        logged,
        containsAllInOrder(['── boom ──', 'boom: /bin/ruff']),
        reason: 'they arrived while the task was still running',
      );
      starter.holds['ruff']!.complete();
      await running;
    });

    test('but a plan of one task is not made to wait for itself', () async {
      // Buffering exists because two tasks writing to one terminal produce a
      // transcript belonging to neither. One task cannot do that, so asking
      // for `-j` above 1 on a single task used to cost live output and
      // buy nothing — and announce a width it had no use for.
      starter = FakeStarter()..holds['ruff'] = Completer<void>();
      final running = runFile(three, 'boom', concurrency: 2);
      await pumpEventQueue();
      expect(
        logged,
        containsAllInOrder(['── boom ──', 'boom: /bin/ruff']),
        reason: 'it arrived while the only task was still running',
      );
      expect(
        logged.where((line) => line.contains('up to')),
        isEmpty,
        reason: 'nothing is running beside it to explain',
      );
      starter.holds['ruff']!.complete();
      await running;
    });

    test('and at two, everything waits for the task to end', () async {
      starter = FakeStarter()
        ..holds['ruff'] = Completer<void>()
        ..holds['pytest'] = Completer<void>();
      final running = runFile(three, 'all', concurrency: 2);
      await pumpEventQueue();
      expect(
        // The announcement and its blank line are what a parallel run says
        // BEFORE it goes quiet, and dropping them here is the point: what is
        // asserted is that no TASK has said anything, and a header written
        // before the first one started is not a task saying anything.
        logged.skip(2),
        isEmpty,
        reason: 'two tasks are in flight and neither has finished',
      );
      expect(
        logged.first,
        contains('up to 2 at once'),
        reason: 'and the silence it is about was announced first',
      );
      starter.holds['ruff']!.complete();
      starter.holds['pytest']!.complete();
      await running;
      expect(logged, contains('── boom ──'));
    });

    test('a sequential run says what it did not get to', () async {
      // **A behaviour change, and the one this merge makes.** The sequential
      // walk used to return the moment something failed, saying nothing about
      // the tasks it never reached; the parallel one named them. Which report
      // you got depended on a flag that is about speed. Now it does not — and
      // a task that did not run is worth a line either way.
      starter = FakeStarter({'ruff': 1});
      final code = await runFile(three, 'all');
      expect(code, ExitCode.taskFailed);
      expect(starter.started, hasLength(1), reason: 'it still stops');
      expect(
        logged.join('\n'),
        summaryRow('·', 'other', 'the run stopped at an earlier failure'),
      );
    });
  });

  group('`-j` runs what does not depend on anything else', () {
    // The one place a documented promise is deliberately broken, and only when
    // asked: the run wants a task's output as it arrives, and two tasks
    // arriving at once make a transcript belonging to neither.
    const three =
        'version: 1\ntasks:\n'
        '  fmt: {desc: a, run: [dart]}\n'
        '  lint: {desc: b, needs: [fmt], run: [ruff]}\n'
        '  unit: {desc: c, needs: [fmt], run: [pytest]}\n'
        '  all: {desc: d, needs: [lint, unit]}\n';

    test('two independent tasks are in flight together', () async {
      starter = FakeStarter()
        ..holds['ruff'] = Completer<void>()
        ..holds['pytest'] = Completer<void>();
      final running = runFile(three, 'all', concurrency: 2);
      await pumpEventQueue();
      expect(
        starter.started.map((s) => p.basename(s.executable)),
        ['dart', 'ruff', 'pytest'],
        reason: 'both started while neither had finished',
      );
      starter.holds['ruff']!.complete();
      starter.holds['pytest']!.complete();
      expect(await running, ExitCode.success);
    });

    test('and a task that needs one still waits for it', () async {
      starter = FakeStarter()..holds['dart'] = Completer<void>();
      final running = runFile(three, 'all', concurrency: 4);
      await pumpEventQueue();
      expect(
        starter.started.map((s) => p.basename(s.executable)),
        ['dart'],
        reason: 'nothing may start before what it needs has finished',
      );
      starter.holds['dart']!.complete();
      expect(await running, ExitCode.success);
    });

    test('the limit is a limit', () async {
      // Three tasks could run at once here; two are allowed to.
      starter = FakeStarter()
        ..holds['ruff'] = Completer<void>()
        ..holds['pytest'] = Completer<void>()
        ..holds['mypy'] = Completer<void>();
      final running = runFile(
        'version: 1\ntasks:\n'
            '  lint: {desc: a, run: [ruff]}\n'
            '  unit: {desc: b, run: [pytest]}\n'
            '  types: {desc: c, run: [mypy]}\n'
            '  all: {desc: d, needs: [lint, unit, types]}\n',
        'all',
        concurrency: 2,
      );
      await pumpEventQueue();
      expect(starter.started, hasLength(2), reason: 'the third is waiting');
      for (final hold in starter.holds.values) {
        hold.complete();
      }
      await running;
      expect(starter.started, hasLength(3));
    });

    test("each task's output is printed whole, not interleaved", () async {
      // The price live output is charged. Both bodies speak, pause, and speak
      // again with the other in between — and each still reads as one block.
      starter = FakeStarter()
        ..holds['ruff'] = Completer<void>()
        ..holds['pytest'] = Completer<void>();
      final running = runFile(three, 'all', concurrency: 2);
      await pumpEventQueue();
      starter.holds['pytest']!.complete();
      await pumpEventQueue();
      starter.holds['ruff']!.complete();
      await running;

      final first = logged.indexOf('ruff speaking');
      expect(first, isNot(-1));
      expect(logged[first + 1], 'ruff again');
    });

    test('a failure stops what has not started, and says so', () async {
      // Three tasks that need NOTHING, so being blocked is not what stops the
      // third: two run, one of them fails, and the third must not begin. The
      // first form of this test used dependents of the failing task, which
      // `_blockedBy` would have stopped anyway — it passed with the rule
      // removed, and a mutation said so.
      //
      // What is already running is left alone: killing it would leave whatever
      // it was half-way through in whatever state that half is.
      starter = FakeStarter({'ruff': 1})..holds['pytest'] = Completer<void>();
      final running = runFile(
        'version: 1\ntasks:\n'
            '  lint: {desc: a, run: [ruff]}\n'
            '  unit: {desc: b, run: [pytest]}\n'
            '  types: {desc: c, run: [mypy]}\n'
            '  all: {desc: d, needs: [lint, unit, types]}\n',
        'all',
        concurrency: 2,
      );
      await pumpEventQueue();
      expect(
        starter.started.map((s) => p.basename(s.executable)),
        ['ruff', 'pytest'],
        reason: '`mypy` must not have begun after `ruff` failed',
      );
      starter.holds['pytest']!.complete();
      expect(await running, ExitCode.taskFailed);
      expect(starter.started, hasLength(2));
      expect(
        logged.join('\n'),
        summaryRow('·', 'types', 'the run stopped at an earlier failure'),
      );
    });

    test('a plan that is not in order is named, not spun on', () async {
      // Unreachable through `planRun`, which emits every requirement before
      // the task that needs it — so the plan is built by hand. The guard is
      // against a hang, and a hang is the one failure with nothing to read
      // afterwards.
      final file = parseXtaskFile(
        'version: 1\ntasks:\n'
        '  early: {desc: a, needs: [late], run: [dart]}\n'
        '  late: {desc: b, run: [dart]}\n',
      );
      final code = await Executor(
        bodies: BodyResolver(root: root.path, resolver: resolverFor()),
        starter: starter,
        log: logged.add,
        now: ticking(const Duration(milliseconds: 100)),
        concurrency: 2,
      ).run(Plan([PlanStep(file.tasks['early']!)]));

      expect(code, ExitCode.success, reason: 'nothing failed; nothing ran');
      expect(starter.started, isEmpty);
      expect(
        logged.join('\n'),
        summaryRow(
          '·',
          'early',
          'nothing that would let it start ever finished',
        ),
      );
    });

    test('a failure stops what has not started, and says so', () async {
      // Three tasks that need NOTHING, so being blocked is not what stops the
      // third: two run, one of them fails, and the third must not begin. The
      // first form of this test used dependents of the failing task, which
      // `_blockedBy` would have stopped anyway — it passed with the rule
      // removed, and a mutation said so.
      //
      // What is already running is left alone: killing it would leave whatever
      // it was half-way through in whatever state that half is.
      starter = FakeStarter({'ruff': 1})..holds['pytest'] = Completer<void>();
      final running = runFile(
        'version: 1\ntasks:\n'
            '  lint: {desc: a, run: [ruff]}\n'
            '  unit: {desc: b, run: [pytest]}\n'
            '  types: {desc: c, run: [mypy]}\n'
            '  all: {desc: d, needs: [lint, unit, types]}\n',
        'all',
        concurrency: 2,
      );
      await pumpEventQueue();
      expect(
        starter.started.map((s) => p.basename(s.executable)),
        ['ruff', 'pytest'],
        reason: '`mypy` must not have begun after `ruff` failed',
      );
      starter.holds['pytest']!.complete();
      expect(await running, ExitCode.taskFailed);
      expect(starter.started, hasLength(2));
      expect(
        logged.join('\n'),
        summaryRow('·', 'types', 'the run stopped at an earlier failure'),
      );
    });

    test('a plan that is not in order is named, not spun on', () async {
      // Unreachable through `planRun`, which emits every requirement before
      // the task that needs it — so the plan is built by hand. The guard is
      // against a hang, and a hang is the one failure with nothing to read
      // afterwards.
      final file = parseXtaskFile(
        'version: 1\ntasks:\n'
        '  early: {desc: a, needs: [late], run: [dart]}\n'
        '  late: {desc: b, run: [dart]}\n',
      );
      final code = await Executor(
        bodies: BodyResolver(root: root.path, resolver: resolverFor()),
        starter: starter,
        log: logged.add,
        now: ticking(const Duration(milliseconds: 100)),
        concurrency: 2,
      ).run(Plan([PlanStep(file.tasks['early']!)]));

      expect(code, ExitCode.success, reason: 'nothing failed; nothing ran');
      expect(starter.started, isEmpty);
      expect(
        logged.join('\n'),
        summaryRow(
          '·',
          'early',
          'nothing that would let it start ever finished',
        ),
      );
    });

    test('and --keep-going still runs everything independent', () async {
      starter = FakeStarter({'ruff': 1, 'pytest': 1});
      final code = await runFile(
        three,
        'all',
        concurrency: 4,
        keepGoing: true,
      );
      expect(code, ExitCode.taskFailed);
      expect(starter.started, hasLength(3));
    });

    test('a failure stops the unstarted members of every task', () async {
      // Two members of `suite` are in flight when `fmt` fails, and the six
      // behind them must not begin, whether or not `suite` may be stopped: a
      // member that has not started is what has not started. What is in
      // flight is left alone, and the task says what it did not get to.
      given([for (final n in 'abcdefgh'.split('')) 'pkg/$n/x']);
      starter = FakeStarter({'ruff': 1})
        ..holds['ruff'] = Completer<void>()
        ..holds['pytest'] = Completer<void>();
      final running = runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            '  fmt: {desc: a, run: [ruff]}\n'
            r'  suite: {desc: b, each: pkgs, in: $each, run: [pytest]}'
            '\n'
            '  all: {desc: c, needs: [fmt, suite]}\n',
        'all',
        concurrency: 3,
      );
      await pumpEventQueue();
      Iterable<Started> members() =>
          starter.started.where((s) => p.basename(s.executable) == 'pytest');
      expect(members(), hasLength(2), reason: 'two places beside `fmt`');
      starter.holds['ruff']!.complete();
      await pumpEventQueue();
      expect(members(), hasLength(2), reason: 'the third place is not used');
      starter.holds['pytest']!.complete();
      expect(await running, ExitCode.taskFailed);
      expect(members(), hasLength(2), reason: 'the other six never began');
      expect(
        logged.join('\n'),
        summaryRow('⏹', 'suite', 'stopped after 2 of 8 members'),
      );
    });

    test('the summary says both what was spent and what was taken', () async {
      // Sequentially they are the same number. Run together they answer
      // different questions, and printing only the sum would report three
      // minutes for a run that took one.
      await runFile(three, 'all', concurrency: 2);
      expect(logged.last, contains('spent'));
      expect(logged.last, contains('taken'));
    });

    test(
      'and says neither of those things when it ran one at a time',
      () async {
        await runFile(three, 'all');
        expect(logged.last, isNot(contains('spent')));
      },
    );
  });

  group('where a body runs', () {
    test('the repository root, when `in:` is not written', () async {
      await runFile('version: 1\ntasks:\n  a: {desc: x, run: [dart]}\n', 'a');
      expect(starter.started.single.workingDirectory, root.path);
    });

    test('`in:` is taken relative to the root, never to the shell', () async {
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, in: packages/lake, run: [dart]}\n',
        'a',
      );
      expect(
        starter.started.single.workingDirectory,
        // Segment by segment: a path written `packages/lake` in the file
        // becomes this machine's spelling of it, which on Windows is not the
        // one `p.join` leaves when handed the whole string.
        p.join(root.path, 'packages', 'lake'),
      );
    });

    test(r'`in: $each` without an `each:` set is refused when read', () {
      // Refused by the parser now, before a plan exists — earlier than this
      // used to be caught, and with the line it was written on.
      expect(
        () => runFile(
          'version: 1\ntasks:\n'
              r'  a: {desc: x, in: $each, run: [dart]}'
              '\n',
          'a',
        ),
        throwsA(isA<XtaskFormatException>()),
      );
    });
  });

  group('`env:` is a key, not shell syntax', () {
    test(
      'it is added to the ambient environment, not swapped for it',
      () async {
        await runFile(
          'version: 1\ntasks:\n'
              "  a: {desc: x, run: [dart], env: {UPDATE_GOLDENS: '1'}}\n",
          'a',
          environment: {'PATH': '/bin', 'HOME': '/home'},
        );
        final env = starter.started.single.environment;
        expect(env['UPDATE_GOLDENS'], '1');
        expect(env['HOME'], '/home', reason: 'the ambient one survives');
      },
    );

    test('a task value wins over the ambient one', () async {
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart], env: {K: task}}\n',
        'a',
        environment: {'K': 'ambient'},
      );
      expect(starter.started.single.environment['K'], 'task');
    });
  });

  group('`env-required` is checked before the body, and installs nothing', () {
    test('a missing variable stops the task before it starts', () async {
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, env-required: [CHROMEDRIVER], run: [dart]}\n',
        'a',
      );
      expect(code, ExitCode.taskFailed);
      expect(starter.started, isEmpty);
      // The whole value of the key: not "a browser test failed somewhere
      // inside" but the name of the thing that is missing.
      expect(logged.join('\n'), contains('requires the environment variable'));
      expect(logged.join('\n'), contains('CHROMEDRIVER'));
    });

    test('a variable that is set lets the body run', () async {
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, env-required: [CHROMEDRIVER], run: [dart]}\n',
        'a',
        environment: {'CHROMEDRIVER': '/usr/bin/chromedriver'},
      );
      expect(code, ExitCode.success);
      expect(starter.started, hasLength(1));
    });

    test('a variable set to nothing counts as missing', () async {
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, env-required: [CHROMEDRIVER], run: [dart]}\n',
        'a',
        environment: {'CHROMEDRIVER': ''},
      );
      expect(code, ExitCode.taskFailed);
    });
  });

  group("a `do:` body is the project's own Dart", () {
    test('the verb is called, with args and `all:` resolved', () async {
      given(['x.lake']);
      late VerbContext seen;
      final code = await runFile(
        'version: 1\n'
            "sets:\n  srcs: {include: ['**/*.lake']}\n"
            'tasks:\n'
            '  a: {desc: x, do: fmt, args: [--write, \$all], all: srcs}\n',
        'a',
        verbs: {
          'fmt': (context) async {
            seen = context;
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.success);
      expect(seen.args, ['--write', 'x.lake']);
      expect(seen.workingDirectory, root.path);
    });

    test('what the verb answers is what the task answers', () async {
      // The title always said this; the assertion used to say the opposite, and
      // the opposite is what shipped. A verb is the project's own Dart written
      // against the exit code table — the file already trusts it with the
      // logic, and trusting the number it returns is the same trust. Flattening
      // it threw away what the built-in `remove` deliberately says:
      // `invalidFile` for a path outside the repository is "the FILE is wrong",
      // and arrives as "a task ran and failed" only if somebody discards it.
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: nope}\n',
        'a',
        verbs: {'nope': (_) async => ExitCode.missingTool},
      );
      expect(code, ExitCode.missingTool);
    });

    test('and a built-in primitive is a verb like any other', () async {
      // `remove` answers `invalidFile` for a path outside the repository ,
      // and that answer used to reach the process as 1 while the message on
      // the same run said 2.
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: nope}\n',
        'a',
        verbs: {'nope': (_) async => ExitCode.invalidFile},
      );
      expect(code, ExitCode.invalidFile);
      expect(logged.join('\n'), contains('failed with exit code 2'));
    });

    test(
      'while an external program answers with data, not a verdict',
      () async {
        // A program has never heard of the exit code table: its 2 means
        // whatever its author meant. The number goes in the message and the run
        // answers 1.
        starter = FakeStarter({'flake8': ExitCode.invalidFile});
        final code = await runFile(
          'version: 1\ntasks:\n  a: {desc: x, run: [flake8]}\n',
          'a',
        );
        expect(code, ExitCode.taskFailed);
        expect(logged.join('\n'), contains('failed with exit code 2'));
      },
    );

    test('an unregistered verb is a file defect, not a task failure', () async {
      // The engine ships no project verbs , so naming one it does not have
      // is the file being wrong — code 2, not 1.
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: ghost}\n',
        'a',
      );
      expect(code, ExitCode.invalidFile);
      expect(logged.join('\n'), contains('has not registered'));
    });
  });

  group('a continuation that fails is the third outcome, not a failure', () {
    test(
      'exit 4, and a notice naming what finished and what did not',
      () async {
        starter = FakeStarter({'verify': 1});
        final code = await runFile(
          'version: 1\ntasks:\n'
              '  publish: {desc: x, run: [upload], then: [verify]}\n'
              '  verify: {desc: y, run: [verify]}\n',
          'publish',
        );
        expect(code, ExitCode.continuationFailed);
        expect(
          logged.join('\n'),
          contains('`publish` finished, and `verify` failing after it'),
        );
        expect(
          starter.started.map((s) => p.basename(s.executable)),
          ['upload', 'verify'],
          reason: 'the upload happened first, and that is the point',
        );
      },
    );

    test('a body that fails is still exit 1, continuation or not', () async {
      starter = FakeStarter({'upload': 1});
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  publish: {desc: x, run: [upload], then: [verify]}\n'
            '  verify: {desc: y, run: [verify]}\n',
        'publish',
      );
      expect(code, ExitCode.taskFailed);
      expect(logged.join('\n'), isNot(contains('does not undo')));
    });

    test('a missing tool INSIDE a continuation still answers 4', () async {
      // The code carries where, not what. The publish happened either way, and
      // that is the fact a pipeline must not lose.
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  publish: {desc: x, run: [upload], then: [verify]}\n'
            '  verify: {desc: y, run: [missing-tool]}\n',
        'publish',
      );
      expect(code, ExitCode.continuationFailed);
    });

    test('the notice says nothing the engine does not know', () async {
      // `then:` used for a build followed by an install was told "the upload
      // took place" — the sentence of the one project that asked for `then:`.
      starter = FakeStarter({'install': 1});
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  build: {desc: x, run: [compile], then: [install]}\n'
            '  install: {desc: y, run: [install]}\n',
        'build',
      );
      expect(code, ExitCode.continuationFailed);
      expect(logged.join('\n'), isNot(contains('upload')));
      expect(
        logged.join('\n'),
        contains('`build` finished, and `install` failing after it'),
      );
    });

    test(
      'a verb may answer 4 itself, and a plain failure still wins',
      () async {
        // A verb whose body has an irreversible half — upload, then wait for
        // the registry — has the same third ending inside one body. Its 4 is
        // reduced as a continuation's is: no run where an ordinary task also
        // failed may claim "only the part after the irreversible step broke".
        final alone = await runFile(
          'version: 1\ntasks:\n  publish: {desc: x, do: upload-then-wait}\n',
          'publish',
          verbs: {'upload-then-wait': (_) async => ExitCode.continuationFailed},
        );
        expect(alone, ExitCode.continuationFailed);

        starter = FakeStarter({'lint': 1});
        final mixed = await runFile(
          'version: 1\ntasks:\n'
              '  publish: {desc: x, do: upload-then-wait}\n'
              '  lint: {desc: y, run: [lint]}\n'
              '  all: {desc: z, needs: [publish, lint]}\n',
          'all',
          keepGoing: true,
          verbs: {'upload-then-wait': (_) async => ExitCode.continuationFailed},
        );
        expect(mixed, ExitCode.taskFailed);
      },
    );
  });

  group('the batch-shim rule: arguments to a batch shim', () {
    ExecutableResolver windowsShims() => ExecutableResolver(
      environment: const {'PATH': r'C:\bin', 'PATHEXT': '.BAT'},
      windows: true,
      isRunnable: (path) => path.toLowerCase().endsWith('.bat'),
    );

    test('a plain argument goes through the shell, because it must', () async {
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart, analyze]}\n',
        'a',
        resolver: windowsShims(),
      );
      expect(code, ExitCode.success);
      expect(starter.started.single.runInShell, isTrue);
      expect(starter.started.single.executable, r'C:\bin\dart.BAT');
    });

    test(
      'an argument the shell would reinterpret is REFUSED, not passed',
      () async {
        // The honest answer to an obligation that cannot be verified from a
        // machine that is not Windows. Passing `&` through means cmd.exe ends
        // the command and starts another one, silently — the worst outcome
        // available. Refusing names the character and says what it would do.
        final code = await runFile(
          'version: 1\ntasks:\n'
              '  a: {desc: x, run: [dart, "--name=a&b"]}\n',
          'a',
          resolver: windowsShims(),
        );
        expect(code, ExitCode.invalidFile);
        expect(starter.started, isEmpty);
        final message = logged.join('\n');
        expect(message, contains('batch file'));
        expect(message, contains('shell operator'));
      },
    );

    test('every character cmd acts on is covered', () async {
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
        starter = FakeStarter();
        logged = [];
        final code = await runFile(
          'version: 1\ntasks:\n  a: {desc: x, run: [dart, "$bad"]}\n',
          'a',
          resolver: windowsShims(),
        );
        expect(code, ExitCode.invalidFile, reason: bad);
        // `%` is not an operator, and the sentence says what it is.
        expect(
          logged.join('\n'),
          bad.contains('%')
              ? contains('replaces with a variable')
              : contains('shell operator'),
          reason: bad,
        );
      }
    });

    test('the same argument is fine when no shell is involved', () async {
      // On POSIX, and on Windows for a real executable, nothing reinterprets
      // it — so the limit applies exactly where the risk is and nowhere else.
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, run: [dart, "--name=a&b"]}\n',
        'a',
      );
      expect(code, ExitCode.success);
      expect(starter.started.single.arguments, ['--name=a&b']);
      expect(starter.started.single.runInShell, isFalse);
    });
  });

  group('a composite has nothing of its own to run', () {
    test('its needs run and it does not start a process', () async {
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  check: {desc: x, needs: [a]}\n'
            '  a: {desc: y, run: [dart]}\n',
        'check',
      );
      expect(code, ExitCode.success);
      expect(starter.started, hasLength(1));
      expect(logged.join('\n'), contains('nothing of its own to run'));
    });
  });

  group('a process that cannot be started at all', () {
    test('is a task failure, not an unhandled exception', () async {
      starter.refuses.add('dart');
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart, test]}\n',
        'a',
      );
      expect(code, ExitCode.taskFailed);
      expect(
        logged.join('\n'),
        contains('task `a` could not be started: No such file or directory'),
      );
    });

    test('names the member it was at', () async {
      given(['packages/one/x', 'packages/two/x']);
      starter.refuses.add('dart');
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [packages/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [dart, test]}'
            '\n',
        'a',
      );
      expect(logged.join('\n'), contains('at `packages/one`'));
    });

    test('leaves no section open on a host that folds', () async {
      // The half of this nobody could see from a terminal: only a
      // `RunFailure` reaches the annotation, and the annotation is what emits
      // `::endgroup::`. An escaping exception left the group open, so the rest
      // of the job folded into a task that had already died.
      starter.refuses.add('dart');
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart, test]}\n',
        'a',
        markers: const GitHubMarkers(),
      );
      final marks = logged.where((l) => l.startsWith('::')).toList();
      expect(marks.where((l) => l == '::group::a'), hasLength(1));
      expect(marks.where((l) => l == '::endgroup::'), hasLength(1));
      expect(marks.last, startsWith('::error::'));
    });
  });

  group('`-j` reaches the members of an `each:`', () {
    test('which is the shape the flag exists for', () async {
      // The budget used to gate which TASKS were admitted, so `-j 4` over one
      // fanned-out task admitted the task and ran its members in turn: the
      // flag did nothing at all on its commonest case.
      given(['pkg/a/x', 'pkg/b/x', 'pkg/c/x']);
      starter = FakeStarter()..holds['ruff'] = Completer<void>();
      final running = runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
        concurrency: 3,
      );
      await pumpEventQueue();
      expect(starter.started, hasLength(3), reason: 'all three at once');
      starter.holds['ruff']!.complete();
      await running;
    });

    test('and the budget is a budget, not a promise', () async {
      given(['pkg/a/x', 'pkg/b/x', 'pkg/c/x']);
      starter = FakeStarter()..holds['ruff'] = Completer<void>();
      final running = runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
        concurrency: 2,
      );
      await pumpEventQueue();
      expect(starter.started, hasLength(2), reason: 'the third is waiting');
      starter.holds['ruff']!.complete();
      await running;
      expect(starter.started, hasLength(3));
    });

    test('and one member at a time is still one member at a time', () async {
      // live output unchanged where it was never in question.
      given(['pkg/a/x', 'pkg/b/x']);
      starter = FakeStarter()..holds['ruff'] = Completer<void>();
      final running = runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
      );
      await pumpEventQueue();
      expect(starter.started, hasLength(1));
      starter.holds['ruff']!.complete();
      await running;
    });
  });

  group('a fanned-out task says how much work there was', () {
    test('beside how long it took, which is the number `-j` is for', () async {
      // One row said how long you waited; over forty packages at four at a
      // time, how much work there WAS is the other half, and without it a run
      // that halved its wall clock looked like one that had less to do.
      given(['pkg/a/x', 'pkg/b/x', 'pkg/c/x']);
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
        // Only where the members could run together: one after another,
        // their work is the row, and the rows under it say each part.
        concurrency: 3,
      );
      expect(logged.join('\n'), contains('over 3 members'));
    });

    test('and a task with one body says nothing of the kind', () async {
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [ruff]}\n',
        'a',
      );
      expect(logged.join('\n'), isNot(contains('members')));
    });
  });

  group('`--report` is told what each task came to', () {
    /// The rows of a report, as `(name, result, timed, code)`, with the
    /// reason left out: the sentences are the report module's, and what is
    /// asserted here is which one each task was given. Whether it was
    /// timed rather than for how long, because writing a report reads the
    /// clock this suite ticks.
    List<(String, Result, bool, int?)> rows(List<Ended> tasks) => [
      for (final t in tasks) (t.name, t.result, t.took != null, t.code),
    ];

    test('in plan order: passed, failed, skipped, and not reached', () async {
      final reports = <RunSoFar>[];
      starter = FakeStarter({'ruff': 1});
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  fmt: {desc: a, run: [dprint]}\n'
            '  lint: {desc: b, run: [ruff]}\n'
            '  types: {desc: c, run: [mypy]}\n'
            '  check: {desc: d, needs: [fmt, lint, types]}\n'
            '  ship: {desc: e, needs: [lint]}\n'
            '  all: {desc: f, needs: [check, ship]}\n',
        'all',
        reportTo: reports.add,
      );
      expect(code, ExitCode.taskFailed);
      final last = reports.last.tasks;
      expect(rows(last), [
        ('fmt', Result.passed, true, null),
        ('lint', Result.failed, true, ExitCode.taskFailed),
        ('types', Result.notRun, false, null),
        ('check', Result.skipped, false, null),
        ('ship', Result.skipped, false, null),
        ('all', Result.skipped, false, null),
      ]);
      expect(last[1].why, contains('task `lint` failed with exit code 1'));
      expect(last[2].why, const RunStopped().sentence);
      expect(last[3].why, const NeedsStopped('lint').sentence);
    });

    test("and an `each:` task's members, the unattempted named", () async {
      given(['pkg/a/x', 'pkg/b/x', 'pkg/c/x']);
      starter = FakeStarter({'ruff': 1});
      final reports = <RunSoFar>[];
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
        reportTo: reports.add,
      );
      final task = reports.last.tasks.single;
      expect(task.result, Result.failed);
      expect(rows(task.members), [
        ('pkg/a', Result.failed, true, 1),
        ('pkg/b', Result.notRun, false, null),
        ('pkg/c', Result.notRun, false, null),
      ]);
      expect(task.members.first.why, contains('at `pkg/a` failed'));
      expect(task.members.last.why, const RunStopped().sentence);
    });

    test('while it runs, so a run cut off leaves what it had', () async {
      // The engine does not outlive a Ctrl-C, so the last thing it wrote
      // is all a report can be. Written as each task ends, and once before
      // the first begins, it is never older than the task that was running.
      starter = FakeStarter()..holds['mypy'] = Completer<void>();
      final reports = <RunSoFar>[];
      final running = runFile(
        'version: 1\ntasks:\n'
            '  fmt: {desc: a, run: [dprint]}\n'
            '  types: {desc: c, run: [mypy]}\n'
            '  check: {desc: d, needs: [fmt, types]}\n',
        'check',
        reportTo: reports.add,
      );
      await pumpEventQueue();
      expect(rows(reports.first.tasks).map((r) => r.$2), [
        Result.notRun,
        Result.notRun,
        Result.notRun,
      ], reason: 'one before anything began');
      final cut = reports.last.tasks;
      expect(rows(cut).map((r) => r.$2), [
        Result.passed,
        Result.notRun,
        Result.notRun,
      ]);
      expect(cut[1].why, 'the run ended while it was running');
      expect(cut[2].why, 'the run ended before it began');
      starter.holds['mypy']!.complete();
      await running;
      expect(rows(reports.last.tasks).map((r) => r.$2), [
        Result.passed,
        Result.passed,
        Result.passed,
      ]);
    });

    test('a task whose `unchanged:` set changed failed, though its body '
        'passed', () async {
      given(['lib/a.g.dart']);
      final reports = <RunSoFar>[];
      final code = await runFile(
        'version: 1\n'
            'sets:\n  generated: {include: [lib/a.g.dart]}\n'
            'tasks:\n'
            '  codegen: {desc: x, do: gen, unchanged: generated}\n',
        'codegen',
        verbs: {
          'gen': (context) async {
            File(p.join(root.path, 'lib', 'a.g.dart')).writeAsStringSync('x');
            return ExitCode.success;
          },
        },
        reportTo: reports.add,
      );
      expect(code, ExitCode.taskFailed);
      final task = reports.last.tasks.single;
      expect(task.result, Result.failed);
      expect(task.code, ExitCode.taskFailed);
      expect(task.why, contains('changed what set `generated` holds'));
    });
  });

  group('a one-step plan keeps its live output', () {
    test('because there is no second task to interleave with', () async {
      // Buffering the task as well as its members took live output and
      // bought nothing: the announcement promised output as each member ends
      // while none of it arrived until the whole task did.
      given(['pkg/a/x']);
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
        concurrency: 4,
      );
      // Nothing collects the child's output: it writes straight through, as
      // the run promises when there is only one thing writing.
      expect(starter.streamed, ['ruff']);
    });
  });

  group('a run that is about to go quiet says so first', () {
    test('including when the two things at once are members', () async {
      // This asked only whether the PLAN had two steps, so `xtask fmt -j 4`
      // over one `each:` task buffered every member and printed nothing at
      // all until the first ended — with no announcement, because the
      // announcement asked the same question.
      given(['pkg/a/x', 'pkg/b/x']);
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
        concurrency: 2,
      );
      expect(logged.first, contains('up to 2 at once'));
    });

    test('and says nothing when there is nothing to wait through', () async {
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [ruff]}\n',
        'a',
        concurrency: 2,
      );
      expect(logged.first, isNot(contains('at once')));
    });
  });

  group('which member the run answers for does not depend on scheduling', () {
    test('it is the earliest in the set, not the first to finish', () async {
      // A `do:` verb's code is a deliberate decision, so two members
      // answering 2 and 1 made the same command line answer differently run
      // to run once members could overlap.
      given(['pkg/a/x', 'pkg/b/x']);
      final code = await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, do: pick}'
            '\n',
        'a',
        concurrency: 2,
        keepGoing: true,
        verbs: {
          'pick': (context) async =>
              context.workingDirectory.endsWith('a') ? 2 : 1,
        },
      );
      expect(code, 2, reason: '`pkg/a` is first in the set');
    });
  });

  group('`interruptible:` gives back what parallelism costs', () {
    test('a task that says so is stopped when the answer is known', () async {
      // Sequentially, a format failure at 0.4s means the rest never run. In
      // parallel they run to the end anyway and the machine spends the whole
      // budget to learn what it knew in a tenth of a second.
      starter = FakeStarter({'ruff': 1})..holds['pytest'] = Completer<void>();
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  fmt: {desc: a, run: [ruff]}\n'
            '  slow: {desc: b, interruptible: true, run: [pytest]}\n'
            '  all: {desc: c, needs: [fmt, slow]}\n',
        'all',
        concurrency: 2,
      );
      expect(code, ExitCode.taskFailed);
      expect(
        logged.join('\n'),
        contains('task `slow` was stopped'),
        reason: 'stopped, and not reported as a second failure',
      );
      expect(logged.join('\n'), isNot(summaryRow('✗', 'slow')));
    });

    test('one a failure stopped is said to have been, though a signal came '
        'while it was still ending', () async {
      // A body that traps the `SIGTERM` exits seconds after it was asked
      // to. Why it was stopped was read once it had exited, so a Ctrl-C in
      // those seconds was said to have stopped what the failure had.
      final interruption = Interruption();
      final ending = Completer<void>();
      starter = FakeStarter({'ruff': 1})
        ..holds['pytest'] = Completer<void>()
        ..lingers['pytest'] = ending;
      final runs = <RunSoFar>[];
      final running = runFile(
        'version: 1\ntasks:\n'
            '  fmt: {desc: a, run: [ruff]}\n'
            '  slow: {desc: b, interruptible: true, run: [pytest]}\n'
            '  all: {desc: c, needs: [fmt, slow]}\n',
        'all',
        concurrency: 2,
        interruption: interruption,
        reportTo: runs.add,
      );
      await pumpEventQueue();
      interruption.receive(2, 'SIGINT');
      ending.complete();

      expect(await running, 130, reason: 'the run still answers the signal');
      final said = logged.join('\n');
      expect(
        said,
        contains(
          'task `slow` was stopped: an earlier failure had already answered '
          'the run',
        ),
      );
      expect(said, isNot(contains('`slow` was stopped: the run received')));
      expect(
        runs.last.tasks.firstWhere((ended) => ended.name == 'slow').why,
        const Interrupted().sentence,
      );
    });

    test('a task exiting 130 on its own is a failure, not a stop', () async {
      // 130 is what a shell reports for SIGINT and what plenty of programs
      // exit with by themselves. Reading it as "stopped" wherever the key
      // appeared turned a real failure into a green result nobody checked.
      starter = FakeStarter({'ruff': ProcessStarter.interrupted});
      final code = await runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, interruptible: true, run: [ruff]}\n',
        'a',
      );
      expect(code, ExitCode.taskFailed);
      expect(logged.join('\n'), isNot(contains('was stopped')));
    });

    test('and stopping one member stops the ones behind it', () async {
      // Returning normally left the loop with no failure to act on, so every
      // remaining member was started and immediately killed — the opposite of
      // the first answer at the first answer's price.
      given(['pkg/a/x', 'pkg/b/x', 'pkg/c/x']);
      starter = FakeStarter({'ruff': 1})..holds['pytest'] = Completer<void>();
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            '  fmt: {desc: a, run: [ruff]}\n'
            r'  slow: {desc: b, each: pkgs, in: $each, interruptible: true,'
            ' run: [pytest]}'
            '\n'
            '  all: {desc: c, needs: [fmt, slow]}\n',
        'all',
        concurrency: 2,
      );
      expect(
        starter.started.where((s) => p.basename(s.executable) == 'pytest'),
        hasLength(lessThan(3)),
        reason:
            'the members behind the stopped one never started — what was '
            'already running is left alone, as it is for tasks',
      );
    });

    test('a task that does not say so is left alone', () async {
      starter = FakeStarter({'ruff': 1})..holds['pytest'] = Completer<void>();
      final running = runFile(
        'version: 1\ntasks:\n'
            '  fmt: {desc: a, run: [ruff]}\n'
            '  slow: {desc: b, run: [pytest]}\n'
            '  all: {desc: c, needs: [fmt, slow]}\n',
        'all',
        concurrency: 2,
      );
      await pumpEventQueue();
      expect(logged.join('\n'), isNot(contains('was stopped')));
      starter.holds['pytest']!.complete();
      await running;
    });

    test(
      'and `--keep-going` stops nothing at all, which is what it says',
      () async {
        starter = FakeStarter({'ruff': 1})..holds['pytest'] = Completer<void>();
        final running = runFile(
          'version: 1\ntasks:\n'
              '  fmt: {desc: a, run: [ruff]}\n'
              '  slow: {desc: b, interruptible: true, run: [pytest]}\n'
              '  all: {desc: c, needs: [fmt, slow]}\n',
          'all',
          concurrency: 2,
          keepGoing: true,
        );
        await pumpEventQueue();
        expect(logged.join('\n'), isNot(contains('was stopped')));
        starter.holds['pytest']!.complete();
        await running;
      },
    );
  });

  group('a signal stops everything, and the run answers 128 and it', () {
    test('what is running is stopped, interruptible or not, and nothing '
        'more starts', () async {
      // A failure stops only what said it may be stopped, because the rest
      // is still wanted. A signal is nothing being wanted any more.
      given(['pkg/a/x', 'pkg/b/x', 'pkg/c/x']);
      starter = FakeStarter()..holds['pytest'] = Completer<void>();
      final interruption = Interruption();
      final runs = <RunSoFar>[];
      final running = runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  slow: {desc: b, each: pkgs, in: $each, run: [pytest]}'
            '\n'
            '  after: {desc: c, needs: [slow], run: [ruff]}\n',
        'after',
        concurrency: 2,
        interruption: interruption,
        reportTo: runs.add,
      );
      await pumpEventQueue();
      expect(starter.stoppable.keys, contains('pytest'));
      interruption.receive(15, 'SIGTERM');
      final code = await running;

      expect(code, 143, reason: '128 and SIGTERM, as a shell says it');
      final names = [for (final s in starter.started) p.basename(s.executable)];
      expect(names, ['pytest', 'pytest'], reason: 'the third never started');
      final said = logged.join('\n');
      expect(said, contains('xtask: received SIGTERM — stopping'));
      expect(
        said,
        contains(
          'task `slow` at `pkg/a` was stopped: the run received '
          'SIGTERM',
        ),
      );
      expect(said, isNot(contains('failed')));
      final last = runs.last.tasks;
      expect(last.first.why, 'stopped part-way: the run received SIGTERM');
      expect(
        last.first.members.last.why,
        'the run received SIGTERM before it began',
      );
      expect(last.last.result, Result.notRun);
      expect(last.last.why, 'the run received SIGTERM before it began');
    });

    test(
      'a body ending on its own signal first is stopped, not failed',
      () async {
        // A Ctrl-C reaches the terminal's whole foreground group: the body can
        // end on it before the engine's SIGTERM is sent, at `-2` or whatever
        // its own handler answers.
        starter = FakeStarter({'pytest': -2})..holds['pytest'] = Completer();
        final interruption = Interruption();
        final running = runFile(
          'version: 1\ntasks:\n  slow: {desc: b, run: [pytest]}\n',
          'slow',
          interruption: interruption,
        );
        await pumpEventQueue();
        starter.holds['pytest']!.complete();
        interruption.receive(2, 'SIGINT');
        expect(await running, 130);
        expect(logged.join('\n'), isNot(contains('failed')));
      },
    );

    test('a verb is waited for, and what it would start is not', () async {
      // Nothing outside a verb can stop it, so it is let finish; a program
      // it asks for after the signal is answered as stopped without being
      // started at all.
      final interruption = Interruption();
      final gate = Completer<void>();
      final codes = <int>[];
      final running = runFile(
        'version: 1\ntasks:\n  v: {desc: b, do: walk}\n',
        'v',
        interruption: interruption,
        verbs: {
          'walk': (context) async {
            await gate.future;
            codes
              ..add(await context.run(['ruff']))
              ..add((await context.capture(['ruff'])).exitCode);
            return ExitCode.success;
          },
        },
      );
      await pumpEventQueue();
      interruption.receive(2, 'SIGINT');
      gate.complete();
      expect(await running, 130);
      expect(codes, [
        ProcessStarter.interrupted,
        ProcessStarter.interrupted,
      ]);
      expect(starter.started, isEmpty);
      expect(starter.captured, isEmpty);
    });

    test('a verb gives back what it took through `cleanup`, after the signal '
        'too, and a second signal stops nothing', () async {
      final interruption = Interruption();
      final gate = Completer<void>();
      final codes = <int>[];
      starter = FakeStarter()..prints['security'] = ('gone', '');
      final running = runFile(
        'version: 1\ntasks:\n  v: {desc: b, do: release}\n',
        'v',
        interruption: interruption,
        environment: const {'PATH': '/bin', 'KEPT': 'yes'},
        verbs: {
          'release': (context) async {
            await gate.future;
            final given = await context.cleanup(
              ['security', 'delete-keychain'],
              env: {'ADDED': 'also'},
            );
            expect(given.stdout, 'gone');
            codes
              ..add(given.exitCode)
              ..add(await context.run(['ruff']))
              ..add((await context.capture(['ruff'])).exitCode)
              ..add((await context.tee(['ruff'])).exitCode);
            return ExitCode.success;
          },
        },
      );
      await pumpEventQueue();
      interruption
        ..receive(2, 'SIGINT')
        ..receive(15, 'SIGTERM');
      gate.complete();

      expect(await running, 130);
      expect(codes, [
        ExitCode.success,
        ProcessStarter.interrupted,
        ProcessStarter.interrupted,
        ProcessStarter.interrupted,
      ]);
      expect(starter.started, isEmpty);
      final call = starter.captured.single;
      expect(call.executable, '/bin/security');
      expect(call.arguments, ['delete-keychain']);
      expect(call.timeout, VerbContext.defaultCleanupTimeout);
      expect(call.environment, containsPair('KEPT', 'yes'));
      expect(call.environment, containsPair('ADDED', 'also'));
      expect(starter.stoppableCaptures, isEmpty);
    });

    test('a `cleanup` that cannot be started is an answer, and the next one '
        'still runs', () async {
      final answers = <Captured>[];
      starter = FakeStarter()..refuses.add('gone-away');
      final code = await runFile(
        'version: 1\ntasks:\n  v: {desc: b, do: release}\n',
        'v',
        verbs: {
          'release': (context) async {
            for (final argv in [
              ['missing-tool'],
              ['gone-away', 'secret-password'],
              <String>[],
              ['security'],
            ]) {
              answers.add(await context.cleanup(argv));
            }
            answers.add(
              await context.cleanup(['security'], workingDirectory: '../..'),
            );
            return ExitCode.success;
          },
        },
      );

      expect(code, ExitCode.success);
      expect(
        [for (final answer in answers) answer.exitCode],
        [
          ExitCode.missingTool,
          ExitCode.taskFailed,
          ExitCode.invalidFile,
          ExitCode.success,
          ExitCode.invalidFile,
        ],
      );
      expect(answers[0].stderr, startsWith('task `v`: '));
      expect(answers[0].stderr, contains('missing-tool'));
      expect(answers[1].stderr, contains('could not be started'));
      expect(answers[1].stderr, isNot(contains('secret-password')));
      expect(starter.captured, hasLength(1));
    });

    test('`cleanup` keeps a batch file from reading an argument', () async {
      Captured? refused;
      await runFile(
        'version: 1\ntasks:\n  v: {desc: b, do: release}\n',
        'v',
        resolver: ExecutableResolver(
          environment: const {'PATH': r'C:\bin', 'PATHEXT': '.BAT'},
          windows: true,
          isRunnable: (path) => path.toLowerCase().endsWith('.bat'),
        ),
        verbs: {
          'release': (context) async {
            refused = await context.cleanup(['security', 'a&b']);
            return ExitCode.success;
          },
        },
      );
      expect(refused!.exitCode, ExitCode.invalidFile);
      expect(refused!.stderr, contains('batch file'));
      expect(starter.captured, isEmpty);
    });

    test('no signal, no difference', () async {
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, run: [ruff]}\n',
        'a',
        interruption: Interruption(),
      );
      expect(code, ExitCode.success);
    });
  });

  group('the file says whether, the flag says how many', () {
    test("`serial:` keeps a task's members from overlapping", () async {
      // One shared `pub` cache, one git index: getting this wrong makes a run
      // flaky rather than slow, and it is the same on every machine.
      given(['pkg/a/x', 'pkg/b/x', 'pkg/c/x']);
      starter = FakeStarter()..holds['ruff'] = Completer<void>();
      final running = runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, serial: true, run: [ruff]}'
            '\n',
        'a',
        concurrency: 3,
      );
      await pumpEventQueue();
      expect(starter.started, hasLength(1), reason: 'one at a time, at -j 3');
      starter.holds['ruff']!.complete();
      await running;
      expect(starter.started, hasLength(3));
    });

    test('`exclusive:` keeps apart two tasks the graph does not', () async {
      // Nothing in the plan says these two are related; the machine says so.
      starter = FakeStarter()
        ..holds['ruff'] = Completer<void>()
        ..holds['pytest'] = Completer<void>();
      final running = runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, exclusive: [port], run: [ruff]}\n'
            '  b: {desc: y, exclusive: [port], run: [pytest]}\n'
            '  all: {desc: z, needs: [a, b]}\n',
        'all',
      );
      await pumpEventQueue();
      expect(starter.started, hasLength(1), reason: 'the token is held');
      starter.holds['ruff']!.complete();
      await pumpEventQueue();
      expect(starter.started, hasLength(2));
      starter.holds['pytest']!.complete();
      await running;
    });

    test(
      "a token-blocked task does not occupy one of `-j`'s places",
      () async {
        // The check ran a microtask after admission, so the walk's synchronous
        // pass always saw an empty set: three tasks sharing a browser were all
        // admitted, two blocked, and every independent task stayed out behind
        // them.
        starter = FakeStarter()
          ..holds['ruff'] = Completer<void>()
          ..holds['mypy'] = Completer<void>();
        final running = runFile(
          'version: 1\ntasks:\n'
              '  a: {desc: x, exclusive: [browser], run: [ruff]}\n'
              '  b: {desc: y, exclusive: [browser], run: [pytest]}\n'
              '  quick: {desc: z, run: [mypy]}\n'
              '  all: {desc: w, needs: [a, b, quick]}\n',
          'all',
          concurrency: 2,
        );
        await pumpEventQueue();
        expect(
          starter.started.map((s) => p.basename(s.executable)),
          ['ruff', 'mypy'],
          reason: '`b` is blocked, so its place went to `quick`',
        );
        for (final hold in starter.holds.values) {
          hold.complete();
        }
        await running;
      },
    );

    test('and two tasks sharing no token still run together', () async {
      starter = FakeStarter()
        ..holds['ruff'] = Completer<void>()
        ..holds['pytest'] = Completer<void>();
      final running = runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, exclusive: [one, two], run: [ruff]}\n'
            '  b: {desc: y, exclusive: [two, one], run: [pytest]}\n'
            '  c: {desc: z, run: [mypy]}\n'
            '  all: {desc: w, needs: [a, b, c]}\n',
        'all',
        concurrency: 3,
      );
      await pumpEventQueue();
      // `c` holds nothing, and `a`/`b` name the same pair in opposite
      // orders — which is how two holders of one pair deadlock if the
      // order is the one they wrote.
      expect(starter.started.map((s) => p.basename(s.executable)), [
        'ruff',
        'mypy',
      ]);
      for (final hold in starter.holds.values) {
        hold.complete();
      }
      await running;
      expect(starter.started, hasLength(3));
    });
  });

  group('`alone:` runs with nothing beside it', () {
    List<String> names() =>
        starter.started.map((s) => p.basename(s.executable)).toList();

    test(
      'it waits for what is running, and nothing starts beside it',
      () async {
        // The shape a benchmark had to be written in before: `needs:` naming
        // every task of the gate, so that the next one added ran beside it.
        starter = FakeStarter()
          ..holds['ruff'] = Completer<void>()
          ..holds['bench'] = Completer<void>();
        final running = runFile(
          'version: 1\ntasks:\n'
              '  a: {desc: x, run: [ruff]}\n'
              '  b: {desc: y, alone: true, run: [bench]}\n'
              '  c: {desc: z, run: [mypy]}\n'
              '  all: {desc: w, needs: [a, b, c]}\n',
          'all',
          concurrency: 3,
        );
        await pumpEventQueue();
        expect(
          names(),
          ['ruff'],
          reason: '`b` waits for `a`, and `c` does not overtake it',
        );
        starter.holds['ruff']!.complete();
        await pumpEventQueue();
        expect(names(), ['ruff', 'bench'], reason: '`c` waits for `b` to end');
        starter.holds['bench']!.complete();
        expect(await running, ExitCode.success);
        expect(names(), ['ruff', 'bench', 'mypy']);
      },
    );

    test('and a task ahead of it that becomes ready waits too', () async {
      // `b` is ahead of `bench` in the plan and becomes ready only when `a`
      // ends — the moment `bench` was waiting for.
      starter = FakeStarter()
        ..holds['ruff'] = Completer<void>()
        ..holds['bench'] = Completer<void>();
      final running = runFile(
        'version: 1\ntasks:\n'
            '  a: {desc: x, run: [ruff]}\n'
            '  b: {desc: y, needs: [a], run: [mypy]}\n'
            '  bench: {desc: z, alone: true, run: [bench]}\n'
            '  all: {desc: w, needs: [a, b, bench]}\n',
        'all',
        concurrency: 3,
      );
      await pumpEventQueue();
      expect(names(), ['ruff']);
      starter.holds['ruff']!.complete();
      await pumpEventQueue();
      expect(names(), ['ruff', 'bench'], reason: '`b` did not overtake it');
      starter.holds['bench']!.complete();
      expect(await running, ExitCode.success);
      expect(names(), ['ruff', 'bench', 'mypy']);
    });

    test('its members run one at a time, and stream', () async {
      given(['pkg/a/x', 'pkg/b/x']);
      starter = FakeStarter()..holds['bench'] = Completer<void>();
      final running = runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  b: {desc: y, each: pkgs, in: $each, alone: true, run: [bench]}'
            '\n'
            '  c: {desc: z, run: [mypy]}\n'
            '  all: {desc: w, needs: [b, c]}\n',
        'all',
        concurrency: 4,
      );
      await pumpEventQueue();
      expect(names(), ['bench'], reason: 'one member, and nothing else');
      starter.holds['bench']!.complete();
      expect(await running, ExitCode.success);
      expect(names(), ['bench', 'bench', 'mypy']);
      // Nothing can write beside it, so nothing is collected.
      expect(starter.streamed, containsAllInOrder(['bench', 'bench']));
    });
  });

  group('`interactive:` runs alone, streams live, and leaves SIGINT alone', () {
    List<String> names() =>
        starter.started.map((s) => p.basename(s.executable)).toList();

    test(
      'waits for running tasks, runs uncollected with interactive: true, '
      'ignores SIGINT during execution, and resumes SIGINT afterwards',
      () async {
        final interruption = Interruption();
        starter = FakeStarter()
          ..holds['ruff'] = Completer<void>()
          ..holds['repl'] = Completer<void>()
          ..holds['mypy'] = Completer<void>();

        final running = runFile(
          'version: 1\ntasks:\n'
              '  a: {desc: x, run: [ruff]}\n'
              '  b: {desc: y, interactive: true, run: [repl]}\n'
              '  c: {desc: z, run: [mypy]}\n'
              '  all: {desc: w, needs: [a, b, c]}\n',
          'all',
          concurrency: 3,
          interruption: interruption,
        );
        await pumpEventQueue();
        expect(names(), ['ruff']);
        starter.holds['ruff']!.complete();
        await pumpEventQueue();
        expect(names(), ['ruff', 'repl']);
        expect(starter.started[1].interactive, isTrue);
        expect(starter.streamed, contains('repl'));

        // SIGINT while interactive child runs is ignored.
        interruption.receive(2, 'SIGINT');
        expect(interruption.signal, isNull);
        await pumpEventQueue();

        starter.holds['repl']!.complete();
        await pumpEventQueue();
        expect(names(), ['ruff', 'repl', 'mypy']);
        expect(starter.started[2].interactive, isFalse);

        // SIGINT after interactive task finishes stops the next task cleanly.
        interruption.receive(2, 'SIGINT');
        expect(interruption.signal?.name, 'SIGINT');
        expect(await running, 130);
      },
    );

    test('still stops on SIGTERM and does not fan out each:', () async {
      given(['pkg/a/x', 'pkg/b/x']);
      final interruption = Interruption();
      starter = FakeStarter()..holds['repl'] = Completer<void>();

      final running = runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  b: {desc: y, each: pkgs, in: $each, interactive: true, '
            'run: [repl]}\n',
        'b',
        concurrency: 4,
        interruption: interruption,
      );
      await pumpEventQueue();
      expect(names(), [
        'repl',
      ], reason: 'each: does not fan out when interactive');
      expect(starter.started.single.interactive, isTrue);
      expect(starter.streamed, ['repl']);

      interruption.receive(15, 'SIGTERM');
      expect(await running, 143);
    });
  });

  test('top-level env: reaches both VerbContext.env and external processes '
      'across task overrides and env-unset:', () async {
    late Map<String, String> seenByVerb;
    final code = await runFile(
      '''
version: 1
env:
  TOP: from_top
  OVERRIDE: from_top
  DROPPED: from_top
tasks:
  v:
    desc: verb task
    env-unset: [DROPPED]
    env: {OVERRIDE: from_task}
    do: inspect
  p:
    desc: process task
    needs: [v]
    env-unset: [DROPPED]
    run: [ruff]
''',
      'p',
      environment: const {'HOST': 'yes'},
      verbs: {
        'inspect': (context) async {
          seenByVerb = Map<String, String>.from(context.env);
          return ExitCode.success;
        },
      },
    );
    expect(code, ExitCode.success);
    expect(seenByVerb, {
      'HOST': 'yes',
      'TOP': 'from_top',
      'OVERRIDE': 'from_task',
    });
    expect(starter.started.single.environment, {
      'HOST': 'yes',
      'TOP': 'from_top',
      'OVERRIDE': 'from_top',
    });
  });

  group('a failing member does not silence the rest', () {
    Future<int> overThree({required bool keepGoing}) {
      given(['pkg/one/x', 'pkg/two/x', 'pkg/three/x']);
      starter = FakeStarter({'ruff': 1});
      return runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
        keepGoing: keepGoing,
      );
    }

    test('--keep-going runs every one and names them all', () async {
      // The loop this ends: the first bad file abandoned the rest, so a run
      // reported one problem and a person fixed, reran, fixed, reran.
      expect(await overThree(keepGoing: true), ExitCode.taskFailed);
      expect(starter.started, hasLength(3));
      final said = logged.join('\n');
      expect(said, contains('3 of 3 members failed'));
      expect(said, contains('`pkg/one`'));
      expect(said, contains('`pkg/three`'));
    });

    test('and without it, what did not run is said out loud', () async {
      // A member that never ran read exactly like one that passed.
      expect(await overThree(keepGoing: false), ExitCode.taskFailed);
      expect(starter.started, hasLength(1));
      expect(logged.join('\n'), contains('2 of 3 not attempted'));
    });

    test('one member says nothing about counts', () async {
      given(['pkg/one/x']);
      starter = FakeStarter({'ruff': 1});
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, run: [ruff]}'
            '\n',
        'a',
      );
      expect(logged.join('\n'), isNot(contains('of 1')));
    });
  });

  group('a verb that has to read what a program said', () {
    // Without these a verb that needed a program's output or its location
    // reached for `Process.run` and a PATH walk of its own, and lost the
    // resolver's answers: the `3` for a missing tool, `PATHEXT`, the refusal
    // to hand `cmd.exe` a metacharacter.
    test('`capture` answers with the code and each stream whole', () async {
      starter = FakeStarter({'git': 1})
        ..prints['git'] = (' M lib/a.dart\n', 'warning: x\n');
      Captured? seen;
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, in: sub, do: look}\n',
        'a',
        verbs: {
          'look': (context) async {
            seen = await context.capture(['git', 'status', '--porcelain']);
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.success);
      expect(seen, (
        exitCode: 1,
        stdout: ' M lib/a.dart\n',
        stderr: 'warning: x\n',
      ));
      expect(starter.captured.single.arguments, ['status', '--porcelain']);
      expect(
        starter.captured.single.workingDirectory,
        p.join(root.path, 'sub'),
        reason: "the task's own directory, as `run` would use",
      );
      expect(starter.started, isEmpty, reason: 'captured, not streamed');
    });

    test(
      '`capture` of a missing tool is a 3 in the words `run` uses',
      () async {
        final resolver = ExecutableResolver(
          environment: const {'PATH': '/nowhere'},
          windows: false,
          isRunnable: (_) => false,
        );
        final code = await runFile(
          'version: 1\ntasks:\n  a: {desc: x, do: look}\n',
          'a',
          resolver: resolver,
          verbs: {
            'look': (context) async {
              await context.capture(['h2spec']);
              return ExitCode.success;
            },
          },
        );
        expect(code, ExitCode.missingTool);
        expect(
          logged.join('\n'),
          contains(resolver.missingToolMessage('h2spec', from: root.path)),
        );
      },
    );

    test('`capture` refuses a metacharacter through a batch shim', () async {
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: look}\n',
        'a',
        resolver: ExecutableResolver(
          environment: const {'PATH': r'C:\bin', 'PATHEXT': '.BAT'},
          windows: true,
          isRunnable: (path) => path.toLowerCase().endsWith('.bat'),
        ),
        verbs: {
          'look': (context) async {
            await context.capture(['code', '--profile', 'a&b']);
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.invalidFile);
      expect(starter.captured, isEmpty);
    });

    test('`which` asks from the directory a start would use', () async {
      // `run`/`capture` read a relative program from the `workingDirectory:`
      // they are given; `which` read it from the task's own directory
      // whatever it was given, so the two could name different files.
      //
      // Compared as paths, not strings: this resolver is POSIX by
      // construction, so on a Windows host it joins the native root with `/`.
      final gen = p.join(root.path, 'pkg', 'tool', 'gen');
      final found = <String?>[];
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: look}\n',
        'a',
        resolver: ExecutableResolver(
          environment: const {'PATH': '/nowhere'},
          windows: false,
          isRunnable: (path) => p.equals(path, gen),
        ),
        verbs: {
          'look': (context) async {
            found
              ..add(context.which('./tool/gen'))
              ..add(context.which('./tool/gen', workingDirectory: 'pkg'));
            return ExitCode.success;
          },
        },
      );
      expect(found.first, isNull);
      expect(p.normalize(found.last!), gen);
    });

    test('`out` is flushed before the next log line or program', () async {
      // Flushed only when the verb returned, a partial line printed after
      // everything that followed it — the program's output included.
      var flushedBeforeTheProgram = false;
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: talk}\n',
        'a',
        verbs: {
          'talk': (context) async {
            context.out.write('building ');
            await context.run(['ruff']);
            flushedBeforeTheProgram = logged.contains('building ');
            context.out.write('checking ');
            context.log('done');
            return ExitCode.success;
          },
        },
      );
      expect(flushedBeforeTheProgram, isTrue);
      expect(
        logged.indexOf('checking '),
        lessThan(logged.indexOf('done')),
      );
    });

    test('and not before a capture, which shows nothing', () async {
      // Flushed there too, `git is: ` and the version written after it came
      // out as two lines.
      starter = FakeStarter({'git': 0})
        ..prints['git'] = ('git version 2\n', '');
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: talk}\n',
        'a',
        verbs: {
          'talk': (context) async {
            context.out.write('git is: ');
            final answered = await context.capture(['git', '--version']);
            context.out.writeln(answered.stdout.trim());
            return ExitCode.success;
          },
        },
      );
      expect(logged, contains('git is: git version 2'));
    });

    test('`tee` shows the output as `run` does, and keeps it', () async {
      // A benchmark that takes minutes and whose report the verb then reads:
      // `run` kept nothing and `capture` showed nothing until the end.
      starter = FakeStarter({'bench': 0})
        ..prints['bench'] = ('fib 1.2ms\nsort 3.4ms\n', 'warming up\n');
      Captured? seen;
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, in: sub, do: bench}\n',
        'a',
        verbs: {
          'bench': (context) async {
            context.out.write('measuring: ');
            seen = await context.tee(['bench', '--json']);
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.success);
      expect(seen, (
        exitCode: 0,
        stdout: 'fib 1.2ms\nsort 3.4ms\n',
        stderr: 'warming up\n',
      ));
      expect(starter.echoed, ['bench']);
      expect(
        logged,
        containsAllInOrder(['measuring: ', 'fib 1.2ms', 'sort 3.4ms']),
        reason: 'flushed before, as `run` is, and shown a line at a time',
      );
      expect(
        starter.captured.single.workingDirectory,
        p.join(root.path, 'sub'),
      );
    });

    test('`tee` of a missing tool is the 3 `capture` gives', () async {
      final resolver = ExecutableResolver(
        environment: const {'PATH': '/nowhere'},
        windows: false,
        isRunnable: (_) => false,
      );
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: bench}\n',
        'a',
        resolver: resolver,
        verbs: {
          'bench': (context) async {
            await context.tee(['bench']);
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.missingTool);
      expect(
        logged.join('\n'),
        contains(resolver.missingToolMessage('bench', from: root.path)),
      );
    });

    test('`tee` keeps to the repository, as `capture` does', () async {
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: bench}\n',
        'a',
        verbs: {
          'bench': (context) async {
            await context.tee(['bench'], workingDirectory: '../elsewhere');
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.invalidFile);
      expect(starter.captured, isEmpty);
    });

    test('`which` is the lookup a start would make', () async {
      final found = <String?>[];
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: look}\n',
        'a',
        resolver: ExecutableResolver(
          environment: const {'PATH': '/opt/bin'},
          windows: false,
          isRunnable: (path) => path == '/opt/bin/code',
        ),
        verbs: {
          'look': (context) async {
            found
              ..add(context.which('code'))
              ..add(context.which('h2spec'));
            return ExitCode.success;
          },
        },
      );
      expect(found, ['/opt/bin/code', null]);
    });

    test(
      '`out` is the log, and a last unterminated line is not lost',
      () async {
        await runFile(
          'version: 1\ntasks:\n  a: {desc: x, do: talk}\n',
          'a',
          verbs: {
            'talk': (context) async {
              context.out
                ..write('one ')
                ..writeln('line')
                ..write('and a tail');
              return ExitCode.success;
            },
          },
        );
        expect(logged, containsAllInOrder(['one line', 'and a tail']));
      },
    );

    test(
      r'a line ended with CRLF reaches the log without its `\r`',
      () async {
        await runFile(
          'version: 1\ntasks:\n  a: {desc: x, do: talk}\n',
          'a',
          verbs: {
            'talk': (context) async {
              context.out
                ..write('one\r\ntwo\r\n')
                ..write('tail\r');
              return ExitCode.success;
            },
          },
        );
        expect(logged, containsAllInOrder(['one', 'two', 'tail']));
        expect(logged.where((line) => line.contains('\r')), isEmpty);
      },
    );

    test("and the engine's own context has every one of them", () async {
      late VerbContext given;
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: v}\n',
        'a',
        verbs: {
          'v': (context) async {
            given = context;
            return ExitCode.success;
          },
        },
      );
      expect(
        [
          given.startWith,
          given.locate,
          given.locateWith,
          given.collect,
          given.collectWith,
          given.relay,
          given.relayWith,
        ],
        everyElement(isNotNull),
      );
    });

    test('a hand-built context says what it lacks rather than "absent"', () {
      final context = VerbContext(
        args: const [],
        env: const {},
        root: '/r',
        workingDirectory: '/r',
        log: (_) {},
        start: (_, {workingDirectory}) async => 0,
      );
      expect(() => context.which('x'), throwsStateError);
      expect(() => context.capture(['x']), throwsStateError);
      expect(() => context.tee(['x']), throwsStateError);
    });
  });

  group('a verb reads and writes inside the repository', () {
    VerbContext context() => RecordingVerbContext(
      root: root.path,
      workingDirectory: p.join(root.path, 'sub'),
    ).context;

    Matcher refusedWith2() => throwsA(
      isA<RunFailure>().having((f) => f.code, 'code', ExitCode.invalidFile),
    );

    test('a path is read from the root, written with `/`', () {
      expect(
        context().file('packages/a/x.dart').path,
        p.join(root.path, 'packages', 'a', 'x.dart'),
        reason: 'from the root, not the working directory, as a member is',
      );
      expect(
        context().directory('packages').path,
        p.join(root.path, 'packages'),
      );
      expect(
        context().file(p.join(root.path, 'a.txt')).path,
        p.join(root.path, 'a.txt'),
        reason: 'an absolute path inside the root is allowed',
      );
    });

    test('one that climbs or starts outside is a 2', () {
      expect(() => context().file('../x'), refusedWith2());
      expect(() => context().file('a/../../x'), refusedWith2());
      expect(() => context().directory(p.dirname(root.path)), refusedWith2());
    });

    test('and so is one that leads out through a link, there or not', () {
      final outside = Directory.systemTemp.createTempSync('xtask_out');
      addTearDown(() => outside.deleteSync(recursive: true));
      Link(p.join(root.path, 'out')).createSync(outside.path);
      Link(p.join(root.path, 'gone')).createSync(p.join(outside.path, 'nope'));
      expect(() => context().file('out/new.txt'), refusedWith2());
      expect(() => context().directory('out/a/b'), refusedWith2());
      expect(() => context().file('gone'), refusedWith2());
      expect(
        context().file('in/new.txt').path,
        p.join(root.path, 'in', 'new.txt'),
      );
    }, testOn: '!windows');

    test('a directory it cannot search is not called outside', () {
      final locked = Directory(p.join(root.path, 'locked'))..createSync();
      Directory(p.join(locked.path, 'in')).createSync();
      Process.runSync('chmod', ['000', locked.path]);
      addTearDown(() => Process.runSync('chmod', ['755', locked.path]));
      expect(
        context().file('locked/in/x.txt').path,
        p.join(root.path, 'locked', 'in', 'x.txt'),
        reason: 'the write will say it is denied; the boundary has no say',
      );
    }, testOn: '!windows');

    test('and the run answers 2 for it', () async {
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: write}\n',
        'a',
        verbs: {
          'write': (context) async {
            context.file('../elsewhere.txt').writeAsStringSync('x');
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.invalidFile);
      expect(logged.join('\n'), contains('reaches outside the repository'));
    });
  });

  group('a verb is given what it needs to be the escape hatch it is', () {
    test('it knows which member it is', () async {
      // It ran once per member with the same arguments and a different
      // working directory, and that was all it had — it could not name the
      // member in a message or derive anything from it.
      given(['pkg/a/x', 'pkg/b/x']);
      final seen = <String?>[];
      await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, do: note}'
            '\n',
        'a',
        verbs: {
          'note': (context) async {
            seen.add(context.member);
            return ExitCode.success;
          },
        },
      );
      expect(seen, ['pkg/a', 'pkg/b']);
    });

    test('and it can run a program the way `run:` does', () async {
      // "Make it a verb" was advice that could not be taken: a verb reaching
      // for `Process.start` lost the resolver's PATH walk and the code that
      // says a tool is missing rather than broken.
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: shell-out}\n',
        'a',
        verbs: {
          'shell-out': (context) => context.run(['ruff', '--fix']),
        },
      );
      expect(starter.started, hasLength(1));
      expect(p.basename(starter.started.single.executable), 'ruff');
      expect(starter.started.single.arguments, ['--fix']);
    });

    test('and it is refused a metacharacter through a batch shim', () async {
      // `runInShell` was computed and this never asked — so a verb could hand
      // `cmd.exe` the one injection the batch-shim rule exists to stop, while
      // the same argv written as a `run:` body was refused.
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: shell-out}\n',
        'a',
        resolver: ExecutableResolver(
          environment: const {'PATH': r'C:\bin', 'PATHEXT': '.BAT'},
          windows: true,
          isRunnable: (path) => path.toLowerCase().endsWith('.bat'),
        ),
        verbs: {
          'shell-out': (context) => context.run(['ruff', 'a&b']),
        },
      );
      expect(code, ExitCode.invalidFile);
      expect(starter.started, isEmpty);
    });

    test('it is told the root apart from where it runs', () async {
      // A set's members are relative to the root and `in:` moves only the
      // working directory, so a verb that had one of the two had to guess
      // the other — and the example guessed `root == workingDirectory`, which
      // holds only for a task without `in:`.
      given(['pkg/a/x']);
      final seen = <(String, String)>[];
      final code = await runFile(
        'version: 1\n'
            'sets:\n  pkgs:\n    include: [pkg/*]\n'
            'tasks:\n'
            r'  a: {desc: x, each: pkgs, in: $each, do: look}'
            '\n',
        'a',
        verbs: {
          'look': (context) async {
            seen.add((context.root, context.workingDirectory));
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.success);
      expect(seen, [(root.path, p.join(root.path, 'pkg', 'a'))]);
    });

    test('and a relative directory is read from the repository root', () async {
      // Against the process's own directory it worked from the root and
      // quietly targeted somewhere else from a subdirectory.
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: shell-out}\n',
        'a',
        verbs: {
          'shell-out': (context) =>
              context.run(['ruff'], workingDirectory: 'packages/a'),
        },
      );
      expect(
        starter.started.single.workingDirectory,
        p.join(root.path, 'packages', 'a'),
      );
    });

    test('and its own directory passed back in is not "outside"', () async {
      // The obvious way for a verb to be explicit, and the way any path
      // composed around `context.workingDirectory` arrives. Refusing every
      // absolute path refused this one and said, of the repository root, that
      // it reaches outside the repository.
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: shell-out}\n',
        'a',
        verbs: {
          'shell-out': (context) => context.run(
            ['ruff'],
            workingDirectory: context.workingDirectory,
          ),
        },
      );
      expect(starter.started.single.workingDirectory, root.path);
    });

    test('and with no directory at all it runs where the task runs', () async {
      // The default the context used to apply itself and the engine now
      // applies one layer down. Nothing asserted it, so the two halves of that
      // move could disagree in silence.
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, in: packages/a, do: shell-out}\n',
        'a',
        verbs: {
          'shell-out': (context) => context.run(['ruff']),
        },
      );
      expect(
        starter.started.single.workingDirectory,
        p.join(root.path, 'packages', 'a'),
      );
    });

    test('and a directory outside the repository is refused', () async {
      // `boundary.dart` says the fence is one function, and that every place
      // turning a written string into a path calls it. This was the third such
      // place and the only one that called nothing: `p.join` walks straight up
      // a `..`, so the child started at the filesystem root and the run
      // answered 0. Code 2 for the reason `remove` answers 2 on the same
      // question — the project is wrong about what it owns.
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: shell-out}\n',
        'a',
        verbs: {
          'shell-out': (context) =>
              context.run(['ruff'], workingDirectory: '../../..'),
        },
      );
      expect(code, ExitCode.invalidFile);
      expect(starter.started, isEmpty);
      expect(logged.join('\n'), contains('outside the repository'));
    });

    test('and so is an absolute one', () async {
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: shell-out}\n',
        'a',
        verbs: {
          'shell-out': (context) =>
              context.run(['ruff'], workingDirectory: '/etc'),
        },
      );
      expect(code, ExitCode.invalidFile);
      expect(starter.started, isEmpty);
    });

    test('and so is one inside the root that links out of it', () async {
      // **The half `in:` was already asked and this was not.** The written
      // form of `linked` is unimpeachable — one segment, relative, nothing
      // climbing — and the machine is where it leaves: `in: linked` was
      // refused for exactly this and `context.run(workingDirectory: 'linked')`
      // was allowed, in the seam whose promise is that a verb starts a program
      // the way a `run:` body does.
      Directory(p.join(root.parent.path, 'outside-the-root')).createSync();
      Link(p.join(root.path, 'linked')).createSync(
        p.join(root.parent.path, 'outside-the-root'),
      );
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: shell-out}\n',
        'a',
        verbs: {
          'shell-out': (context) =>
              context.run(['ruff'], workingDirectory: 'linked'),
        },
      );
      expect(code, ExitCode.invalidFile);
      expect(starter.started, isEmpty);
      expect(logged.join('\n'), contains('outside the repository'));
    }, testOn: 'posix');

    test('and a program it cannot find is still code 3', () async {
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: shell-out}\n',
        'a',
        verbs: {
          'shell-out': (context) => context.run(['missing-tool']),
        },
      );
      expect(code, ExitCode.missingTool);
    });

    test('supports per-call env, unsetEnv, includeParentEnvironment, timeout, '
        'and stdin across run, capture, tee, and which', () async {
      const customBin = '/custom_bin';
      const customTool = '$customBin/mytool';
      late String? resolvedTool;
      await runFile(
        'version: 1\n'
            'tasks:\n'
            '  a:\n'
            '    desc: x\n'
            '    do: v\n'
            '    env: {KEEP: task, DROP: gone}\n',
        'a',
        verbs: {
          'v': (context) async {
            resolvedTool = context.which(
              'mytool',
              env: const {'PATH': customBin},
              includeParentEnvironment: false,
            );
            await context.run(
              const ['mytool', '--flag'],
              env: const {'PATH': customBin, 'EXTRA': '1'},
              unsetEnv: const ['DROP'],
              includeParentEnvironment: false,
              timeout: const Duration(seconds: 7),
              stdin: 'run-input',
            );
            await context.capture(
              const ['ruff'],
              unsetEnv: const ['DROP'],
              env: const {'ADD': '2'},
              timeout: const Duration(seconds: 9),
              stdin: 'cap-input',
            );
            expect(
              context.which('ruff', includeParentEnvironment: false),
              isNull,
            );
            await context.tee(
              const [customTool],
              includeParentEnvironment: false,
              env: const {'ONLY': 'yes'},
              timeout: const Duration(seconds: 11),
              stdin: 'tee-input',
            );
            return ExitCode.success;
          },
        },
      );
      expect(resolvedTool, customTool);
      expect(starter.started.single.executable, customTool);
      expect(starter.started.single.environment, const {
        'PATH': customBin,
        'EXTRA': '1',
      });
      expect(starter.started.single.timeout, const Duration(seconds: 7));
      expect(starter.started.single.stdin, 'run-input');

      expect(starter.captured[0].environment['KEEP'], 'task');
      expect(starter.captured[0].environment.containsKey('DROP'), isFalse);
      expect(starter.captured[0].environment['ADD'], '2');
      expect(starter.captured[0].timeout, const Duration(seconds: 9));
      expect(starter.captured[0].stdin, 'cap-input');

      expect(starter.captured[1].environment, {'ONLY': 'yes'});
      expect(starter.captured[1].timeout, const Duration(seconds: 11));
      expect(starter.captured[1].stdin, 'tee-input');
    });

    test('withScratchDir authorizes scratch paths while active and revokes '
        'them afterwards', () async {
      late String scratchPath;
      late String nestedPath;
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: v}\n',
        'a',
        verbs: {
          'v': (context) async {
            await context.withScratchDir((dir) async {
              scratchPath = dir.path;
              nestedPath = (Directory(
                p.join(dir.path, 'nested'),
              )..createSync()).path;
              final ran = await context.run([
                'ruff',
              ], workingDirectory: dir.path);
              expect(ran, ExitCode.success);
              final cap = await context.capture([
                'black',
              ], workingDirectory: nestedPath);
              expect(cap.exitCode, ExitCode.success);
              if (!Platform.isWindows) {
                Link(p.join(dir.path, 'escape')).createSync(root.parent.path);
                await expectLater(
                  context.run([
                    'ruff',
                  ], workingDirectory: p.join(dir.path, 'escape')),
                  throwsA(isA<RunFailure>()),
                );
              }
            });
            expect(Directory(scratchPath).existsSync(), isFalse);
            await expectLater(
              context.run(['ruff'], workingDirectory: scratchPath),
              throwsA(isA<RunFailure>()),
            );
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.success);
      expect(starter.started.single.workingDirectory, scratchPath);
      expect(starter.captured.single.workingDirectory, nestedPath);
    });

    test('wires interruption state into VerbContext', () async {
      final interruption = Interruption();
      late bool sawInterrupted;
      final startedVerb = Completer<void>();

      final running = runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: v}\n',
        'a',
        interruption: interruption,
        verbs: {
          'v': (context) async {
            expect(context.isInterrupted, isFalse);
            startedVerb.complete();
            await context.interrupted;
            sawInterrupted = context.isInterrupted;
            return ExitCode.taskFailed;
          },
        },
      );
      await startedVerb.future;
      interruption.receive(2, 'SIGINT');
      final code = await running;
      expect(code, 130);
      expect(sawInterrupted, isTrue);
    });

    test('hand-built VerbContext rejects extended overrides cleanly and allows '
        'timeout via collect/relay', () async {
      final ctx = VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: logged.add,
        start: (argv, {workingDirectory}) async => 0,
        locate: (name, {workingDirectory}) => '/bin/$name',
        collect: (argv, {workingDirectory, timeout}) async =>
            (exitCode: 0, stdout: '${timeout?.inSeconds}', stderr: ''),
        relay: (argv, {workingDirectory, timeout}) async =>
            (exitCode: 0, stdout: '${timeout?.inSeconds}', stderr: ''),
      );

      await expectLater(
        ctx.run(['echo'], env: const {'A': '1'}),
        throwsStateError,
      );
      await expectLater(
        ctx.run(['echo'], timeout: const Duration(seconds: 2)),
        throwsStateError,
      );
      expect(
        () => ctx.which('dart', unsetEnv: const ['A']),
        throwsStateError,
      );
      await expectLater(
        ctx.capture(['echo'], stdin: 'hi'),
        throwsStateError,
      );
      await expectLater(
        ctx.tee(['echo'], includeParentEnvironment: false),
        throwsStateError,
      );

      expect(
        (await ctx.capture(
          ['echo'],
          timeout: const Duration(seconds: 5),
        )).stdout,
        '5',
      );
      expect(
        (await ctx.tee(
          ['echo'],
          timeout: const Duration(seconds: 7),
        )).stdout,
        '7',
      );
      expect(
        () => activeScratchDirectories(ctx).add('/tmp/evil'),
        throwsUnsupportedError,
      );
    });

    test('withScratchDir validates prefix, handles nesting, and cleans up on '
        'exception', () async {
      late String outerPath;
      late String innerPath;
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: v}\n',
        'a',
        verbs: {
          'v': (context) async {
            await expectLater(
              context.withScratchDir((_) async {}, prefix: '../bad'),
              throwsArgumentError,
            );
            await expectLater(
              context.withScratchDir((_) async {}, prefix: 'a/b'),
              throwsArgumentError,
            );
            await expectLater(
              context.withScratchDir((dir) async {
                outerPath = dir.path;
                await context.withScratchDir((inner) async {
                  innerPath = inner.path;
                  expect(
                    await context.run(['ruff'], workingDirectory: inner.path),
                    ExitCode.success,
                  );
                });
                expect(Directory(innerPath).existsSync(), isFalse);
                expect(Directory(outerPath).existsSync(), isTrue);
                throw StateError('boom inside scratch');
              }),
              throwsStateError,
            );
            expect(Directory(outerPath).existsSync(), isFalse);
            await expectLater(
              context.run(['ruff'], workingDirectory: outerPath),
              throwsA(isA<RunFailure>()),
            );
            return ExitCode.success;
          },
        },
      );
      expect(code, ExitCode.success);
    });
  });

  group('a body that raises rather than answering', () {
    test("closes its section even when the failure is not this one's to "
        'answer', () async {
      // `XtaskFormatException` leaves through a rethrow, past the annotation
      // that emits `::endgroup::` — reintroducing, for one exception type,
      // the failure this whole block was written to remove.
      await expectLater(
        runFile(
          'version: 1\ntasks:\n  a: {desc: x, do: boom}\n',
          'a',
          verbs: {'boom': (_) => throw XtaskFormatException('nope')},
          markers: const GitHubMarkers(),
        ),
        throwsA(isA<XtaskFormatException>()),
      );
      expect(
        logged.where((l) => l == '::endgroup::'),
        hasLength(1),
      );
    });

    test('and the summary still names what never started', () async {
      // The unwind lets the running tasks finish so the summary is the whole
      // run rather than a mid-run snapshot — and left everything still queued
      // out of it entirely, in neither `failed` nor `skipped`. A task that
      // silently did not happen is indistinguishable from one that passed,
      // which is the failure this tool is about.
      await expectLater(
        runFile(
          'version: 1\ntasks:\n'
              '  a: {desc: x, do: boom}\n'
              '  c: {desc: z, run: [pytest]}\n'
              '  all: {desc: w, needs: [a, c]}\n',
          'all',
          verbs: {'boom': (_) => throw XtaskFormatException('nope')},
        ),
        throwsA(isA<XtaskFormatException>()),
      );
      expect(logged.join('\n'), summaryRow('·', 'c'));
      expect(logged.join('\n'), summaryRow('·', 'all'));
    });

    test('is a task failure, not exit 255', () async {
      final code = await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: boom}\n',
        'a',
        verbs: {'boom': (_) => throw StateError('nope')},
      );
      expect(code, ExitCode.taskFailed);
      expect(logged.join('\n'), contains('task `a` threw StateError'));
    });

    test('closes its section on a host that folds', () async {
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: boom}\n',
        'a',
        verbs: {'boom': (_) => throw StateError('nope')},
        markers: const GitHubMarkers(),
      );
      final marks = logged.where((l) => l.startsWith('::')).toList();
      expect(marks.where((l) => l == '::endgroup::'), hasLength(1));
      expect(marks.last, startsWith('::error::'));
    });

    test("a verb's own ProcessException is not read as this body failing "
        'to start', () async {
      // A verb that shells out to something absent raises the same exception
      // a body does. Reported as "could not be started" it would print
      // `do <verb>` underneath, sending the reader at the wrong command.
      await runFile(
        'version: 1\ntasks:\n  a: {desc: x, do: boom}\n',
        'a',
        verbs: {
          'boom': (_) => throw const ProcessException('git', ['log']),
        },
      );
      final said = logged.join('\n');
      expect(said, contains('threw ProcessException'));
      expect(said, isNot(contains('could not be started')));
    });
  });

  group('which failure answers for the run', () {
    // Taken from the first to FINISH, the exit code depended on scheduling:
    // under `-j`, two tasks failing with different codes answered whichever
    // ended sooner, so the same file answered differently on a busier
    // machine. A tool whose exit code is its shortest bug report cannot roll
    // dice, and the plan's order is the one thing about a run that does not
    // move.
    test('is the first in the plan, not the first to end', () async {
      starter = FakeStarter({'slow': 1});
      starter.holds['slow'] = Completer<void>();
      final run = runFile(
        'version: 1\n'
            'tasks:\n'
            '  slow: {desc: a, run: [slow]}\n'
            '  fast: {desc: b, run: [missingfast]}\n'
            '  both: {desc: c, needs: [slow, fast]}\n',
        'both',
        keepGoing: true,
        concurrency: 2,
      );
      // Long enough that `fast` has certainly finished and recorded its own
      // failure first — which is the whole state this is about.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      starter.holds['slow']!.complete();
      expect(
        await run,
        ExitCode.taskFailed,
        reason:
            '`slow` is first in the plan and answers for the run, though '
            '`fast` failed with 3, the missing-tool code, and ended first',
      );
    });
  });

  group('the real starter, against a real process', () {
    test('`capture` does not wait on a grandchild holding its pipes', () async {
      // `sh -c 'sleep 30 & echo hi'` answers at once and leaves `sleep`
      // holding stdout and stderr. Waiting for them to close hung the run for
      // as long as the background process lived.
      final watch = Stopwatch()..start();
      final answered =
          await SystemProcessStarter(
            grace: const Duration(milliseconds: 200),
          ).capture(
            '/bin/sh',
            ['-c', 'sleep 30 & echo hi'],
            workingDirectory: Directory.current.path,
            environment: const {},
            runInShell: false,
          );
      expect(answered.exitCode, 0);
      expect(answered.stdout, 'hi\n');
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    }, testOn: '!windows');

    test(
      '`capture` of a program that has ended does not wait out the grace',
      () async {
        // The grace bounds a wait for pipes a grandchild holds. Watching the
        // pipes only after the exit meant missing that they had already closed,
        // so nearly every capture waited the whole of it.
        final starter = SystemProcessStarter(
          grace: const Duration(seconds: 30),
        );
        final watch = Stopwatch()..start();
        for (var i = 0; i < 5; i++) {
          final answered = await starter.capture(
            '/bin/sh',
            ['-c', 'printf hi'],
            workingDirectory: Directory.current.path,
            environment: const {},
            runInShell: false,
          );
          expect(answered.stdout, 'hi');
        }
        expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      },
      testOn: '!windows',
    );

    test('`capture` stops a program that outlives its timeout', () async {
      final watch = Stopwatch()..start();
      final answered =
          await SystemProcessStarter(
            grace: const Duration(milliseconds: 200),
          ).capture(
            '/bin/sh',
            ['-c', 'printf started; sleep 30'],
            workingDirectory: Directory.current.path,
            environment: const {},
            runInShell: false,
            timeout: const Duration(milliseconds: 300),
          );
      expect(answered.exitCode, ProcessStarter.timedOut);
      expect(answered.stdout, 'started', reason: 'what it wrote is kept');
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    }, testOn: '!windows');

    test('`capture` keeps each stream apart, and closes the input', () async {
      // `cat` reads its input to the end, so a capture that left it open
      // would wait here for the suite's own timeout.
      final starter = SystemProcessStarter();
      final answered = await starter.capture(
        '/bin/sh',
        ['-c', 'cat; printf out; printf err >&2; exit 3'],
        workingDirectory: Directory.current.path,
        environment: const {},
        runInShell: false,
      );
      expect(answered, (exitCode: 3, stdout: 'out', stderr: 'err'));
    }, testOn: '!windows');

    test('`capture` with an echo shows each line and keeps the text', () async {
      final shown = <String>[];
      final answered =
          await SystemProcessStarter(
            grace: const Duration(milliseconds: 200),
          ).capture(
            '/bin/sh',
            ['-c', r'printf "one\r\ntw"; printf "o\nthree"; printf "e\n" >&2'],
            workingDirectory: Directory.current.path,
            environment: const {},
            runInShell: false,
            echo: shown.add,
          );
      expect(answered.stdout, 'one\r\ntwo\nthree', reason: 'as written');
      expect(answered.stderr, 'e\n');
      expect(shown, containsAll(['one', 'two', 'three', 'e']));
      expect(shown, hasLength(4), reason: 'a chunk boundary splits no line');
    }, testOn: '!windows');

    test('`capture` with an echo still stops at its timeout', () async {
      final shown = <String>[];
      final answered =
          await SystemProcessStarter(
            grace: const Duration(milliseconds: 200),
          ).capture(
            '/bin/sh',
            ['-c', 'echo started; sleep 30'],
            workingDirectory: Directory.current.path,
            environment: const {},
            runInShell: false,
            timeout: const Duration(milliseconds: 300),
            echo: shown.add,
          );
      expect(answered.exitCode, ProcessStarter.timedOut);
      expect(shown, ['started']);
    }, testOn: '!windows');

    test('a flush that never answers does not end the run', () async {
      // The mechanism the CI failure turned out to be. Before an inheriting
      // child this process flushes its own stdout, to order its lines against
      // the child's. On a pipe whose reader has gone that flush can return a
      // future nothing completes — and a Dart isolate whose `main` awaits such
      // a future, with no other IO outstanding, simply ENDS: `exitCode` is
      // never assigned, so the process answers 0. `xtask check | head -1` ran
      // the first task of a gate set and reported success with the rest never
      // started and nothing on stderr.
      //
      // Unbounded, this test hangs until the suite's own timeout. That is the
      // bug, stated as a test.
      final marker = File(
        p.join(Directory.systemTemp.createTempSync('xtask_hang').path, 'ran'),
      );
      addTearDown(() => marker.parent.deleteSync(recursive: true));
      final code =
          await SystemProcessStarter(
            orderingDeadline: const Duration(milliseconds: 50),
            flushStdout: () => Completer<void>().future,
          ).start(
            '/bin/sh',
            ['-c', 'touch ${marker.path}'],
            workingDirectory: Directory.current.path,
            environment: const {},
            runInShell: false,
          );
      expect(code, 0);
      expect(marker.existsSync(), isTrue, reason: 'the child never ran');
    }, testOn: '!windows');

    test('and a slow flush costs the ordering, not every later task', () async {
      // **A deadline reached says the descriptor is SLOW.** It was latched as
      // proof it was dead, and after that `inherits` was false for the rest of
      // the run — so in a sequential run, where nothing collects, every later
      // child's output went to `_nowhere`. The run looked normal and answered
      // the right code with the analyzer's and the test runner's output gone.
      final starter = SystemProcessStarter(
        orderingDeadline: const Duration(milliseconds: 50),
        flushStdout: () => Completer<void>().future,
      );
      final directory = Directory.systemTemp.createTempSync('xtask_slow');
      addTearDown(() => directory.deleteSync(recursive: true));

      Future<int> touch(String name) => starter.start(
        '/bin/sh',
        ['-c', 'touch ${p.join(directory.path, name)}'],
        workingDirectory: Directory.current.path,
        environment: const {},
        runInShell: false,
      );

      expect(await touch('first'), 0);
      final began = DateTime.now();
      expect(await touch('second'), 0);
      final again = DateTime.now().difference(began);

      expect(
        File(p.join(directory.path, 'second')).existsSync(),
        isTrue,
        reason: 'the second child ran',
      );
      expect(
        again,
        lessThan(const Duration(milliseconds: 500)),
        reason: 'the deadline is paid once, not once per task',
      );
    }, testOn: '!windows');

    test('a child still runs when nobody is reading this process', () async {
      // The coupling this removes: with a reader, the engine flushes its own
      // stdout before an inheriting child and hands that descriptor down. With
      // none, both are for nobody — and a run whose tasks depend on who is
      // listening is a run that answers differently down a pipe. `xtask check
      // | head -1` started the first task of a gate set and answered 0 with
      // the rest never run, on CI and on no machine that could reproduce it.
      final marker = File(
        p.join(Directory.systemTemp.createTempSync('xtask_gone').path, 'ran'),
      );
      addTearDown(() => marker.parent.deleteSync(recursive: true));
      final code = await SystemProcessStarter(readerGone: () => true).start(
        '/bin/sh',
        ['-c', 'echo out; touch ${marker.path}'],
        workingDirectory: Directory.current.path,
        environment: const {},
        runInShell: false,
      );
      expect(code, 0);
      expect(marker.existsSync(), isTrue, reason: 'the child never ran');
    }, testOn: '!windows');

    test('a byte that is not UTF-8 is passed through, not raised', () async {
      // The strict decoder throws from inside the stream's data handler, which
      // reaches the root zone as an UNCAUGHT error rather than as something
      // the fan-out could catch: one Latin-1 byte from any task under `-j`
      // ended the process at 255 with the section still open. These bytes are
      // for a person to read, not for this engine to validate.
      final lines = <String>[];
      final code = await SystemProcessStarter().start(
        '/bin/sh',
        ['-c', r"printf 'na\xefve\n'"],
        workingDirectory: Directory.current.path,
        environment: const {},
        runInShell: false,
        output: lines.add,
      );
      expect(code, ExitCode.success);
      expect(lines.single, contains('na'));
      expect(lines.single, contains('ve'));
    }, testOn: '!windows');

    test(
      'and a grandchild holding the pipes does not outlive the run',
      () async {
        // The two subscriptions were never held and never cancelled, so they
        // kept the socket after the report had printed and the exit code was
        // set: `main` had returned and the isolate stayed alive until the
        // grandchild let go. Bounding the wait was half the fix — waiting less
        // does not let go.
        final began = DateTime.now();
        final code =
            await SystemProcessStarter(
              grace: const Duration(milliseconds: 200),
            ).start(
              '/bin/sh',
              ['-c', 'sleep 30 & echo started'],
              workingDirectory: Directory.current.path,
              environment: const {},
              runInShell: false,
              output: (_) {},
            );
        expect(code, ExitCode.success);
        expect(
          DateTime.now().difference(began),
          lessThan(const Duration(seconds: 5)),
          reason: 'it waited for the grandchild rather than for the child',
        );
      },
      testOn: '!windows',
    );

    // The one thing the fake cannot answer. Everything else above is about
    // which processes would start; this is about a process actually starting.
    test('runs it and reports its code', () async {
      final starter = SystemProcessStarter();
      final code = await starter.start(
        Platform.resolvedExecutable,
        ['--version'],
        workingDirectory: Directory.current.path,
        environment: Platform.environment,
        runInShell: false,
      );
      expect(code, 0);
    });

    test(
      'the environment it is handed is the whole of it',
      () async {
        // `env-unset:` is a variable the child must not see, and a starter
        // that added this process's environment back under the map would
        // hand every one of them over again.
        final without = {...Platform.environment}..remove('HOME');
        const script = r'printf "%s\n" "${HOME-gone}"';
        final lines = <String>[];
        await SystemProcessStarter().start(
          '/bin/sh',
          ['-c', script],
          workingDirectory: Directory.current.path,
          environment: without,
          runInShell: false,
          output: lines.add,
        );
        expect(lines, ['gone']);
        final captured = await SystemProcessStarter().capture(
          '/bin/sh',
          ['-c', script],
          workingDirectory: Directory.current.path,
          environment: without,
          runInShell: false,
        );
        expect(captured.stdout.trim(), 'gone');
      },
      testOn: '!windows',
    );

    test('a missing working directory throws rather than answering', () {
      // What makes the wrapper above necessary rather than defensive: the
      // real starter cannot report this as a code, because there is no
      // process to get a code from.
      final starter = SystemProcessStarter();
      expect(
        () => starter.start(
          Platform.resolvedExecutable,
          ['--version'],
          workingDirectory: p.join(Directory.current.path, 'no_such_dir_9f2'),
          environment: Platform.environment,
          runInShell: false,
        ),
        throwsA(isA<ProcessException>()),
      );
    });

    test('a process is stopped when the run gives up on it', () async {
      // The one thing no fake can answer: whether the process actually dies.
      final starter = SystemProcessStarter();
      final giveUp = Completer<void>();
      final began = DateTime.now();
      final running = starter.start(
        Platform.resolvedExecutable,
        ['run', p.join('test', 'fixtures', 'hangs.dart')],
        workingDirectory: Directory.current.path,
        environment: Platform.environment,
        runInShell: false,
        until: giveUp.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      giveUp.complete();
      expect(await running, ProcessStarter.interrupted);
      expect(
        DateTime.now().difference(began),
        lessThan(const Duration(seconds: 20)),
        reason: 'it was stopped, not waited out',
      );
    });

    test('a capture is stopped when it is told to', () async {
      // `start`'s `until:`, for the program a verb captures: a signal that
      // could not reach it would leave it running after the run had ended.
      final starter = SystemProcessStarter(
        grace: const Duration(milliseconds: 200),
      );
      final stop = Completer<void>();
      final began = DateTime.now();
      final capturing = starter.capture(
        '/bin/sh',
        ['-c', 'exec sleep 20'],
        workingDirectory: Directory.current.path,
        environment: Platform.environment,
        runInShell: false,
        until: stop.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      stop.complete();
      expect((await capturing).exitCode, ProcessStarter.interrupted);
      expect(
        DateTime.now().difference(began),
        lessThan(const Duration(seconds: 10)),
        reason: 'it was stopped, not waited out',
      );
    }, testOn: 'posix');

    test('a killed process is not waited out through a grandchild', () async {
      // Collecting ends when stdout and stderr close, and a grandchild that
      // inherited them keeps them open — so `sh -c 'sleep …'` killed at once
      // still took the full sleep to report, which is `interruptible:` giving
      // back nothing and billing the wait as the task's own work.
      final starter = SystemProcessStarter(
        grace: const Duration(milliseconds: 200),
      );
      final giveUp = Completer<void>();
      final began = DateTime.now();
      final running = starter.start(
        '/bin/sh',
        ['-c', 'sleep 20; echo done'],
        workingDirectory: Directory.current.path,
        environment: Platform.environment,
        runInShell: false,
        until: giveUp.future,
        // Piped, which is the mode `-j > 1` uses and the only one where the
        // collecting can outlive the process.
        output: (_) {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      giveUp.complete();
      expect(await running, ProcessStarter.interrupted);
      expect(
        DateTime.now().difference(began),
        lessThan(const Duration(seconds: 10)),
        reason: 'it was stopped, not waited out',
      );
    }, testOn: 'posix');

    test('a process that overstays is killed, and says so', () async {
      // The one thing no fake can answer: whether the process actually dies.
      // A Dart that reads stdin forever is portable and needs no `sleep`.
      final starter = SystemProcessStarter();
      final began = DateTime.now();
      final code = await starter.start(
        Platform.resolvedExecutable,
        ['run', p.join('test', 'fixtures', 'hangs.dart')],
        workingDirectory: Directory.current.path,
        environment: Platform.environment,
        runInShell: false,
        timeout: const Duration(seconds: 2),
      );
      expect(code, ProcessStarter.timedOut);
      expect(
        DateTime.now().difference(began),
        lessThan(const Duration(seconds: 30)),
        reason: 'it waited for the process instead of ending it',
      );
    }, timeout: const Timeout(Duration(seconds: 20)));

    test(
      'and one that ignores being asked is killed anyway',
      () async {
        // SIGTERM is a request. The escalation is what makes `timeout:` a limit
        // rather than a suggestion, and only a process that refuses the request
        // can tell the two apart.
        final starter = SystemProcessStarter(grace: const Duration(seconds: 2));
        final code = await starter.start(
          Platform.resolvedExecutable,
          ['run', p.join('test', 'fixtures', 'ignores_sigterm.dart')],
          workingDirectory: Directory.current.path,
          environment: Platform.environment,
          runInShell: false,
          timeout: const Duration(seconds: 2),
        );
        expect(code, ProcessStarter.timedOut);
      },
      timeout: const Timeout(Duration(seconds: 30)),
      testOn: '!windows',
    );

    test('and one that finishes in time is not touched', () async {
      final starter = SystemProcessStarter();
      final code = await starter.start(
        Platform.resolvedExecutable,
        ['--version'],
        workingDirectory: Directory.current.path,
        environment: Platform.environment,
        runInShell: false,
        timeout: const Duration(seconds: 60),
      );
      expect(code, 0);
    });

    test('a non-zero exit comes back as itself', () async {
      final starter = SystemProcessStarter();
      final code = await starter.start(
        Platform.resolvedExecutable,
        ['run', 'no_such_file_4f3a9.dart'],
        workingDirectory: Directory.current.path,
        environment: Platform.environment,
        runInShell: false,
      );
      expect(code, isNot(0));
    });

    test('delivers stdin cleanly and handles early child exit without '
        'unhandled pipe errors', () async {
      final temp = tempRepo('stdin');
      final reader = File(p.join(temp.path, 'read_stdin.dart'))
        ..writeAsStringSync('''
import 'dart:convert';
import 'dart:io';
Future<void> main() async {
  final text = await stdin.transform(utf8.decoder).join();
  stdout.write(text.toUpperCase());
}
''');
      final earlyExit = File(p.join(temp.path, 'early_exit.dart'))
        ..writeAsStringSync('void main() {}\n');

      final starter = SystemProcessStarter();
      final read = await starter.capture(
        Platform.resolvedExecutable,
        ['run', reader.path],
        workingDirectory: temp.path,
        environment: Platform.environment,
        runInShell: false,
        stdin: 'hello\nworld\n',
      );
      expect(read.exitCode, 0);
      expect(read.stdout, 'HELLO\nWORLD\n');

      // Large payload into a process that exits right away (EPIPE guard).
      final huge = List.filled(256 * 1024, 'x').join();
      final earlyCapture = await starter.capture(
        Platform.resolvedExecutable,
        ['run', earlyExit.path],
        workingDirectory: temp.path,
        environment: Platform.environment,
        runInShell: false,
        stdin: huge,
      );
      expect(earlyCapture.exitCode, 0);

      final streamed = <String>[];
      final started = await starter.start(
        Platform.resolvedExecutable,
        ['run', reader.path],
        workingDirectory: temp.path,
        environment: Platform.environment,
        runInShell: false,
        stdin: 'hello\nworld\n',
        output: streamed.add,
      );
      expect(started, 0);
      expect(streamed, ['HELLO', 'WORLD']);

      final earlyStart = await starter.start(
        Platform.resolvedExecutable,
        ['run', earlyExit.path],
        workingDirectory: temp.path,
        environment: Platform.environment,
        runInShell: false,
        stdin: huge,
      );
      expect(earlyStart, 0);

      // Even when readerGone() returns true, interactive: true keeps
      // inheritStdio.
      final interactiveStarter = SystemProcessStarter(readerGone: () => true);
      final interactiveCode = await interactiveStarter.start(
        Platform.resolvedExecutable,
        ['run', earlyExit.path],
        workingDirectory: temp.path,
        environment: Platform.environment,
        runInShell: false,
        interactive: true,
      );
      expect(interactiveCode, 0);
    }, timeout: const Timeout(Duration(seconds: 60)));
  }, testOn: 'vm');

  group('a fan-out shares the budget it is counted against', () {
    test('so an independent task is not made to wait for it all', () async {
      // **Written as a list literal, every member asked for a place before
      // control returned to the walk** — and a freed place goes straight to
      // whoever has waited longest, so with the queue full of one task's
      // members no other plan step could begin until all of them had. `-j 3`
      // over an eight-member suite ran the suite and only then the
      // independent task that had been asked for first, which is the opposite
      // of what `budget.dart` says counting units buys.
      starter = FakeStarter()..holds['ruff'] = Completer<void>();
      final running = runFile(
        'version: 1\n'
            'sets:\n'
            '  many:\n'
            '    values: [m1, m2, m3, m4, m5, m6, m7, m8]\n'
            'tasks:\n'
            '  all: {desc: a, needs: [suite, fmt]}\n'
            r'  suite: {desc: s, each: many, run: [ruff, $each]}'
            '\n'
            '  fmt: {desc: f, run: [black]}\n',
        'all',
        concurrency: 3,
      );
      await pumpEventQueue();
      expect(
        starter.started.map((s) => p.basename(s.executable)),
        contains('black'),
        reason:
            'the independent task never began while eight held members '
            'occupied the queue',
      );
      starter.holds['ruff']!.complete();
      await running;
    });
  });
}

/// How a real process's wait ends, the same for `start` and `capture`.
void _howAWaitEnds() {
  group('a wait with a deadline or a stop, against a real process', () {
    /// Runs [script] and calls [onReady] when it prints its first line.
    Future<int> run(
      String how,
      String script, {
      Duration? timeout,
      Future<void>? until,
      void Function()? onReady,
    }) async {
      final starter = SystemProcessStarter(
        grace: const Duration(milliseconds: 200),
      );
      void line(String _) => onReady?.call();
      if (how == 'start') {
        return starter.start(
          '/bin/sh',
          ['-c', script],
          workingDirectory: Directory.current.path,
          environment: Platform.environment,
          runInShell: false,
          timeout: timeout,
          until: until,
          output: line,
        );
      }
      final captured = await starter.capture(
        '/bin/sh',
        ['-c', script],
        workingDirectory: Directory.current.path,
        environment: Platform.environment,
        runInShell: false,
        timeout: timeout,
        until: until,
        echo: line,
      );
      return captured.exitCode;
    }

    // `exec`, so that the signal reaches the process that is waiting and no
    // child of it is left behind.
    const holds = 'echo ready; exec sleep 60';
    const ignores = "trap '' TERM; echo ready; exec sleep 60";
    const long = Duration(seconds: 60);
    const short = Duration(milliseconds: 200);

    for (final how in ['start', 'capture']) {
      test('`$how` answers the code of a program that ends first', () async {
        final code = await run(
          how,
          'exit 7',
          timeout: long,
          until: Completer<void>().future,
        );
        expect(code, 7);
      });

      test('`$how` stops a program at its deadline', () async {
        final code = await run(
          how,
          holds,
          timeout: short,
          until: Completer<void>().future,
        );
        expect(code, ProcessStarter.timedOut);
      });

      test('`$how` stops a program when told to', () async {
        final ready = Completer<void>();
        final code = await run(
          how,
          holds,
          timeout: long,
          until: ready.future,
          onReady: ready.complete,
        );
        expect(code, ProcessStarter.interrupted);
      });

      test('`$how` kills a program that ignores being asked', () async {
        final ready = Completer<void>();
        final code = await run(
          how,
          ignores,
          until: ready.future,
          onReady: ready.complete,
        );
        expect(code, ProcessStarter.interrupted);
      });
    }
  }, testOn: '!windows');
}

void _admissionTable() {
  group('what the walk does with one step, as a table', () {
    // The whole ordering rule, asked without running a plan. It defeated four
    // careful readings while a bug was being looked for, which is the reason
    // it is a function with a table under it rather than five conditions
    // inside a loop.
    PlanStep stepOf(
      String name, {
      List<String> needs = const [],
      String? after,
      List<OperatingSystem> platforms = const [],
    }) => PlanStep(
      Task(
        name: name,
        desc: 'd',
        body: const RunBody(['echo']),
        needs: needs,
        platforms: platforms,
      ),
      continuationOf: after,
    );

    Admission ask(
      PlanStep step, {
      Set<String> finished = const {},
      Set<String> stopped = const {},
      bool givenUp = false,
      OperatingSystem host = OperatingSystem.linux,
    }) => admits(
      step,
      finished: finished,
      stopped: stopped,
      givenUp: givenUp,
      host: host,
    );

    test('a step waiting on nothing is ready', () {
      expect(ask(stepOf('a')), isA<Ready>());
    });

    test('a step whose `needs:` has not finished is not yet', () {
      expect(ask(stepOf('a', needs: ['b'])), isA<NotYet>());
      expect(ask(stepOf('a', needs: ['b']), finished: {'b'}), isA<Ready>());
    });

    test('a step whose `needs:` stopped is skipped, and says which', () {
      final verdict = ask(stepOf('a', needs: ['b']), stopped: {'b'});
      expect(verdict, isA<SkipIt>());
      expect((verdict as SkipIt).why, isA<NeedsStopped>());
    });

    test(
      'a continuation waits for its origin, and is skipped if it stopped',
      () {
        expect(ask(stepOf('a', after: 'b')), isA<NotYet>());
        expect(ask(stepOf('a', after: 'b'), finished: {'b'}), isA<Ready>());
        final verdict = ask(stepOf('a', after: 'b'), stopped: {'b'});
        expect((verdict as SkipIt).why, isA<FollowsStopped>());
      },
    );

    test('once the run has given up nothing else starts', () {
      // `--keep-going` never gives up, which is the whole of what it says.
      expect(
        (ask(stepOf('a'), givenUp: true) as SkipIt).why,
        isA<RunStopped>(),
      );
    });

    test('a step for another platform is passed over where it would begin', () {
      const linux = [OperatingSystem.linux];
      expect(ask(stepOf('a', platforms: linux)), isA<Ready>());
      final verdict = ask(
        stepOf('a', platforms: linux),
        host: OperatingSystem.macos,
      );
      expect((verdict as PassOver).why.sentence, 'linux only');
      // Not before: what it waits on is waited for, and what stopped is
      // still the reason.
      expect(
        ask(
          stepOf('a', needs: ['b'], platforms: linux),
          host: OperatingSystem.macos,
        ),
        isA<NotYet>(),
      );
      expect(
        (ask(
                  stepOf('a', needs: ['b'], platforms: linux),
                  stopped: {'b'},
                  host: OperatingSystem.macos,
                )
                as SkipIt)
            .why,
        isA<NeedsStopped>(),
      );
      expect(
        (ask(
                  stepOf('a', platforms: linux),
                  givenUp: true,
                  host: OperatingSystem.windows,
                )
                as SkipIt)
            .why,
        isA<RunStopped>(),
      );
    });

    test('a stopped dependency is the reason given, over the run', () {
      final verdict = ask(
        stepOf('a', needs: ['b']),
        stopped: {'b'},
        givenUp: true,
      );
      expect((verdict as SkipIt).why, isA<NeedsStopped>());
    });
  });

  group('regression checks', () {
    test('VerbContext accepts startWith alone and allows empty env/unsetEnv on '
        'hand-built context', () async {
      final started = <List<String>>[];
      final ctx = VerbContext(
        args: const [],
        env: const {},
        root: Directory.current.path,
        workingDirectory: Directory.current.path,
        log: (_) {},
        startWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async {
              started.add(argv);
              return ExitCode.success;
            },
      );
      expect(await ctx.start(['tool']), ExitCode.success);
      expect(
        await ctx.run(['tool'], env: const {}, unsetEnv: const []),
        ExitCode.success,
      );
      expect(started, [
        ['tool'],
        ['tool'],
      ]);
      expect(
        () => VerbContext(
          args: const [],
          env: const {},
          root: Directory.current.path,
          workingDirectory: Directory.current.path,
          log: (_) {},
        ),
        throwsArgumentError,
      );
    });

    test(
      'SystemProcessStarter.start with stdin and output: null drains what the '
      'child writes',
      testOn: '!windows',
      () async {
        // Far more than a pipe holds: a child nobody reads from would block
        // here and never end.
        final code = await SystemProcessStarter().start(
          '/bin/sh',
          ['-c', 'head -c 1000000 /dev/zero; cat >/dev/null'],
          workingDirectory: Directory.current.path,
          environment: Platform.environment,
          runInShell: false,
          stdin: 'hello stdin\n',
        );
        expect(code, ExitCode.success);
      },
    );
  });
}
