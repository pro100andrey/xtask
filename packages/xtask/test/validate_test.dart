import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/src/parse.dart';
import 'package:xtask/src/sets.dart';
import 'package:xtask/src/validate.dart';

import 'helpers.dart';

void main() {
  group('a task that does nothing', () {
    test('is one with no body, no `needs:` and no `then:`', () {
      final report = validateFile(
        parseXtaskFile(
          'version: 1\ntasks:\n  idle: {desc: x}\n',
        ),
        knownVerbs: const {},
      );
      expect(report.ok, isFalse);
      expect('$report', contains('`idle`'));
    });

    test('and a pure continuation is not one', () {
      // `publish then verify`, `verify then notify` runs all three and answers
      // 0, while this reported the middle one as a name with a description
      // attached: a file the run accepts and the gate doc/reference.md tells
      // every project to adopt refuses.
      final report = validateFile(
        parseXtaskFile(
          'version: 1\ntasks:\n'
          '  publish: {desc: a, run: [echo, up], then: [verify]}\n'
          '  verify:  {desc: b, then: [notify]}\n'
          '  notify:  {desc: c, run: [echo, done]}\n',
        ),
        knownVerbs: const {},
      );
      expect(report.ok, isTrue, reason: '$report');
    });
  });

  group('the repository boundary, on the one body that deletes', () {
    // `--validate`'s promise is that this class is found without running
    // anything, and for `do: remove` it was not: `in:` and the sets were
    // checked and the verb's own arguments were not. A file aiming a recursive
    // delete at `/etc` was answered "nothing wrong" here and refused by the
    // run.
    ValidationReport check(String args) => validateFile(
      parseXtaskFile(
        'version: 1\ntasks:\n'
        '  clean: {desc: x, do: remove, args: $args}\n',
      ),
      knownVerbs: const {'remove'},
    );

    test('refuses an argument that climbs out of the repository', () {
      final report = check("['../outside']");
      expect(report.ok, isFalse);
      expect('$report', contains('../outside'));
      expect('$report', contains('outside the repository'));
    });

    test('and an absolute one', () {
      expect(check("['/etc']").ok, isFalse);
    });

    test('and names every one of them, not the first', () {
      // `--validate` opens by saying everything wrong with a file rather than
      // the first thing; three bad paths answered one at a time is three
      // round trips.
      final report = check("['/etc', '../..', '/var/lib']");
      expect(report.problems, hasLength(3));
    });

    test('and the members of a set those arguments stand for', () {
      // `$all` and `$each` stand for what a set holds, and a `values:` set is
      // exempt from the boundary everywhere else — its members are not paths.
      // Fed to the one verb that deletes they are, and this answered "nothing
      // wrong" about a file `--dry-run` and the run both refuse.
      final report = validateFile(
        parseXtaskFile(
          'version: 1\n'
          "sets:\n  danger:\n    values: ['/etc', 'build']\n"
          'tasks:\n'
          r'  wipe: {desc: x, do: remove, all: danger, args: [$all]}'
          '\n',
        ),
        knownVerbs: const {'remove'},
      );
      expect(report.ok, isFalse);
      expect('$report', contains('/etc'));
    });

    test('and a member composed into an argument, not only substituted', () {
      // `_checkWorkingDirectory` composes for `in:` and this did not, so
      // `args: ['out/\$each']` over a set holding `../../etc` was called clean
      // and refused by the run as `out/../../etc`.
      final report = validateFile(
        parseXtaskFile(
          'version: 1\n'
          "sets:\n  s:\n    values: ['../../etc']\n"
          'tasks:\n'
          r'  c: {desc: x, do: remove, each: s, args: [out/$each]}'
          '\n',
        ),
        knownVerbs: const {'remove'},
      );
      expect(report.ok, isFalse);
      expect(report.problems.join('\n'), contains('out/../../etc'));
    });

    test('and says nothing about arguments that stay inside', () {
      expect(check("['build', 'coverage']").ok, isTrue);
    });

    test('and leaves another verb alone', () {
      // The check is this verb's, not every verb's: `args:` for a project's own
      // verb is whatever that verb wants, and `remove` puts no boundary on it.
      final report = validateFile(
        parseXtaskFile(
          'version: 1\ntasks:\n'
          '  ship: {desc: x, do: notify, args: [/etc]}\n',
        ),
        knownVerbs: const {'notify'},
      );
      expect(report.ok, isTrue, reason: '$report');
    });
  });

  late Directory root;

  setUp(() => root = tempRepo('validate'));

  void given(List<String> paths) {
    for (final path in paths) {
      File(p.join(root.path, p.joinAll(p.posix.split(path))))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('');
    }
  }

  ValidationReport check(
    String yaml, {
    Set<String> verbs = const {'remove'},
    bool withFilesystem = false,
  }) => validateFile(
    parseXtaskFile(yaml),
    knownVerbs: verbs,
    sets: withFilesystem ? SetExpander(root: root.path) : null,
  );

  group('an `in:` that leaves the repository', () {
    test('is a problem --validate reports, not one only a run finds', () {
      // The set half of this fence was already reachable from here through
      // `_checkSetsExpand`, so leaving `in:` to resolve time made one boundary
      // answer at two moments: `--validate` said nothing wrong and `--dry-run`
      // refused the same file.
      for (final where in ['../..', '/etc', r'..\..', r'\\server\share']) {
        final report = check(
          'version: 1\ntasks:\n'
          '  a: {desc: x, in: "${where.replaceAll(r'\', r'\\')}", '
          'run: [dart]}\n',
        );
        expect(
          report.problems.map((p) => p.toString()).join('\n'),
          contains('reaches outside the repository'),
          reason: where,
        );
      }
    });
  });

  group('an `in:` composed out of values', () {
    test('is checked here too, not only when a run reaches it', () {
      // A `values:` set is exempt from the boundary — its members are not
      // paths — and `in: sub/$each` builds one out of them. Checking only the
      // written string left a file `--validate` called clean and `--dry-run`
      // refused, which is the gap this check exists to close.
      final report = check(
        'version: 1\n'
        "sets:\n  f:\n    values: [dev, '../../etc']\n"
        'tasks:\n'
        r'  a: {desc: x, each: f, in: sub/$each, run: [dart]}'
        '\n',
      );
      expect(report.toString(), contains('reaches outside the repository'));
    });

    test('and so is an `env-paths:` value composed out of them', () {
      final report = check(
        'version: 1\n'
        "sets:\n  f:\n    values: [dev, '../../etc']\n"
        'tasks:\n'
        r'  a: {desc: x, each: f, run: [d, $each], env-paths: {X: c/$each}}'
        '\n',
      );
      expect(
        report.toString(),
        contains('`X` in `env-paths:` of task `a` says `c/../../etc`'),
      );
    });

    test('and ordinary values say nothing', () {
      final report = check(
        'version: 1\n'
        'sets:\n  f:\n    values: [dev, prod]\n'
        'tasks:\n'
        r'  a: {desc: x, each: f, in: sub/$each, run: [dart]}'
        '\n',
      );
      expect(report.ok, isTrue, reason: report.toString());
    });
  });

  group('a key that guarantees nothing is said out loud', () {
    test('a token only one task holds keeps it apart from nobody', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, exclusive: [port], run: [dart]}\n',
      );
      expect(report.toString(), contains('nothing is being kept apart'));
    });

    test('and the same token twice on one task is still one holder', () {
      // Counting occurrences rather than tasks let this slip past the very
      // check it is the case for.
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, exclusive: [db, db], run: [dart]}\n',
      );
      expect(report.toString(), contains('nothing is being kept apart'));
    });

    test('and two holders are what the key is for', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, exclusive: [port], run: [dart]}\n'
        '  b: {desc: y, exclusive: [port], run: [dart]}\n',
      );
      expect(report.ok, isTrue, reason: report.toString());
    });

    test('`serial:` with no `each:` has nothing to put in order', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, serial: true, run: [dart]}\n',
      );
      expect(report.toString(), contains('nothing for it to be in order'));
    });

    test('`alone:` beside a key it leaves nothing to do', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, alone: true, exclusive: [b, c], run: [dart]}\n'
        '  b: {desc: y, exclusive: [b], run: [dart]}\n'
        '  c: {desc: y, exclusive: [c], run: [dart]}\n'
        '  d: {desc: z, alone: true, serial: true, interruptible: true, '
        r'each: s, run: [dart, $each]}'
        '\n'
        '  e: {desc: w, alone: true, needs: [a]}\n'
        'sets:\n  s: {values: [one]}\n',
      );
      final said = report.toString();
      expect(said, contains('task `a` is `alone:` and holds `exclusive:`'));
      expect(said, contains('task `d` is `alone:` and is `serial:`'));
      expect(said, contains('task `d` is `alone:` and is `interruptible:`'));
      expect(said, contains('task `e` is `alone:` and has no body'));
    });

    test('and on its own it is clean', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, alone: true, run: [dart]}\n'
        '  b: {desc: y, interactive: true, run: [dart]}\n',
      );
      expect(report.ok, isTrue, reason: report.toString());
    });

    test('`interactive:` beside redundant or contradicted keys', () {
      final report = check(
        'version: 1\n'
        'sets:\n  s: {values: [one]}\n'
        'tasks:\n'
        '  a: {desc: x, interactive: true, alone: true, exclusive: [lock], '
        'run: [dart]}\n'
        '  b: {desc: y, interactive: true, serial: true, interruptible: true, '
        r'each: s, run: [dart, $each]}'
        '\n',
      );
      final said = report.toString();
      expect(said, contains('both `interactive:` and `alone:`'));
      expect(
        said,
        contains('task `a` is `interactive:` and holds `exclusive:`'),
      );
      expect(said, contains('task `b` is `interactive:` and is `serial:`'));
      expect(
        said,
        contains('task `b` is `interactive:` and is `interruptible:`'),
      );
    });
  });

  group('a set another task produces is not judged before it runs', () {
    test('and the file that used to be called invalid is clean', () {
      // It ran green and both `--validate` and `--dry-run` called it broken:
      // one question with three answers, and the gate `--validate` calls the
      // first to adopt was the one saying a working file is wrong.
      given(['build/keep/x']);
      final report = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['build/*.txt']\n"
        '    produced-by: make\n'
        'tasks:\n'
        '  make: {desc: p, run: [touch, build/a.txt]}\n'
        r'  use: {desc: c, needs: [make], all: made, run: [echo, $all]}'
        '\n',
        withFilesystem: true,
      );
      expect(report.ok, isTrue, reason: report.toString());
    });

    test('but a set nothing runs before is still checked', () {
      // `needs:` is a task saying out loud that something runs first. Without
      // it, an empty set is the typo the rule exists for.
      final report = check(
        'version: 1\n'
        "sets:\n  src:\n    include: ['nothing-matches/*']\n"
        'tasks:\n'
        r'  a: {desc: x, all: src, run: [echo, $all]}'
        '\n',
        withFilesystem: true,
      );
      expect(report.toString(), contains('is empty'));
    });

    test('and only its emptiness is passed over', () {
      // Skipping the whole expansion took the repository boundary with it —
      // and that fence exists because a set is fed to verbs that delete.
      final report = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['/etc/host*']\n    produced-by: make\n"
        'tasks:\n'
        '  make: {desc: p, run: [touch]}\n'
        r'  a: {desc: x, needs: [make], all: made, run: [echo, $all]}'
        '\n',
        withFilesystem: true,
      );
      expect(report.toString(), contains('reaches outside the repository'));
    });

    test(
      'and a `containing:` path that leaves the member is still refused',
      () {
        // Nothing is made yet, so no member exists to ask it of — and the path
        // is wrong regardless of what the producer makes.
        final report = check(
          'version: 1\n'
          "sets:\n  made:\n    include: ['build/*']\n"
          "    containing: ['../x']\n    produced-by: make\n"
          'tasks:\n'
          '  make: {desc: p, run: [touch]}\n'
          r'  a: {desc: x, needs: [make], all: made, run: [echo, $all]}'
          '\n',
          withFilesystem: true,
        );
        expect(report.toString(), contains('`containing: [../x]`'));
      },
    );

    test('the producer has to exist', () {
      final report = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['build/*']\n    produced-by: mkae\n"
        'tasks:\n'
        '  make: {desc: p, run: [touch]}\n'
        r'  a: {desc: x, needs: [make], all: made, run: [echo, $all]}'
        '\n',
      );
      expect(report.toString(), contains('`produced-by: mkae`'));
      expect(report.toString(), contains('no such task'));
    });

    test('and every reader reaches it through `needs:`', () {
      // The name is what makes the edge checkable. In the file's order `make`
      // runs first; under `-j` nothing says so, and a reader that does not
      // need its producer reads a set that is not there yet.
      final report = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['build/*']\n    produced-by: make\n"
        'tasks:\n'
        '  make: {desc: p, run: [touch]}\n'
        r'  a: {desc: x, all: made, run: [echo, $all]}'
        '\n',
      );
      expect(report.toString(), contains('nothing makes `make` run first'));
      expect(report.toString(), contains('`needs:`'));
    });

    test('and a task cannot read the set it produces', () {
      final report = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['build/*']\n    produced-by: make\n"
        'tasks:\n'
        r'  make: {desc: p, all: made, run: [touch, $all]}'
        '\n',
      );
      expect(report.toString(), contains('is the task that produces it'));
    });

    test('a pattern that is not a pattern is still reported', () {
      final report = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['[']\n    produced-by: make\n"
        'tasks:\n'
        '  make: {desc: p, run: [touch]}\n'
        r'  a: {desc: x, needs: [make], all: made, run: [echo, $all]}'
        '\n',
        withFilesystem: true,
      );
      expect(report.problems, isNotEmpty, reason: report.toString());
    });

    test('`unchanged:` also enforces `produced-by:` ordering', () {
      final missingNeeds = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['build/*']\n    produced-by: make\n"
        'tasks:\n'
        '  make: {desc: p, run: [touch]}\n'
        '  a: {desc: x, unchanged: made, run: [echo, ok]}\n',
      );
      expect(missingNeeds.toString(), contains('checks set `made`'));
      expect(missingNeeds.toString(), contains('`needs:`'));

      final ordered = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['build/*']\n    produced-by: make\n"
        'tasks:\n'
        '  make: {desc: p, run: [touch]}\n'
        '  a: {desc: x, needs: [make], unchanged: made, run: [echo, ok]}\n',
      );
      expect(ordered.ok, isTrue, reason: '$ordered');

      final selfCheck = check(
        'version: 1\n'
        "sets:\n  made:\n    include: ['build/*']\n    produced-by: make\n"
        'tasks:\n'
        '  make: {desc: p, unchanged: made, run: [touch]}\n',
      );
      expect(selfCheck.ok, isTrue, reason: '$selfCheck');
    });
  });

  group('a file with nothing wrong', () {
    test('reports nothing', () {
      final report = check(
        'version: 1\ngates: [check]\ntasks:\n'
        '  a: {desc: x, gate: [check], run: [dart, analyze]}\n'
        '',
      );
      expect(report.ok, isTrue, reason: report.toString());
      expect(report.problems, isEmpty);
    });
  });

  group('a task that does nothing', () {
    test('is refused', () {
      final report = check('version: 1\ntasks:\n  idle: {desc: x}\n');
      expect(report.problems, hasLength(1));
      expect(report.toString(), contains('running it does nothing'));
    });

    test('but a composite that gathers a gate set is fine', () {
      final report = check(
        'version: 1\ngates: [check]\ntasks:\n'
        '  a: {desc: y, gate: [check], run: [dart]}\n',
      );
      expect(report.ok, isTrue, reason: report.toString());
    });

    test('and so is one that only depends on others', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  all: {desc: x, needs: [a]}\n'
        '  a: {desc: y, run: [dart]}\n',
      );
      expect(report.ok, isTrue);
    });
  });

  group('a verb nobody has', () {
    test('is refused, and the known ones are listed', () {
      final report = check(
        'version: 1\ntasks:\n  a: {desc: x, do: ghost}\n',
        verbs: {'remove', 'regen'},
      );
      // One sentence for the rule, wherever it is reported. The validator and
      // the resolver had one each: this half — the list of known verbs — was
      // the validator's, and the half saying what a verb IS was the
      // resolver's. Each had learnt something the other had not.
      expect(report.toString(), contains('has not registered'));
      expect(report.toString(), contains('a Dart function'));
      expect(report.toString(), contains('regen, remove'));
    });

    test('a registered one passes', () {
      final report = check(
        'version: 1\ntasks:\n  a: {desc: x, do: regen}\n',
        verbs: {'regen'},
      );
      expect(report.ok, isTrue);
    });
  });

  group('a name that refers to nothing', () {
    test('`each:` naming a missing set', () {
      final report = check(
        'version: 1\ntasks:\n'
        r'  a: {desc: x, each: ghost, in: $each, run: [dart]}'
        '\n',
      );
      expect(report.toString(), contains('there is no set called `ghost`'));
    });

    test('`argv-from:` naming a missing set', () {
      final report = check(
        'version: 1\ntasks:\n  a: {desc: x, all: ghost, run: [dart, \$all]}\n',
      );
      expect(report.toString(), contains('there is no set called `ghost`'));
    });

    test('`needs:` naming a missing task', () {
      final report = check(
        'version: 1\ntasks:\n  a: {desc: x, needs: [ghost]}\n',
      );
      expect(report.toString(), contains('there is no such task'));
    });

    test('`then:` naming a missing task', () {
      final report = check(
        'version: 1\ntasks:\n  a: {desc: x, run: [dart], then: [ghost]}\n',
      );
      expect(report.toString(), contains('there is no such task'));
    });
  });

  group('cycles', () {
    test('are found, with the ring spelled out', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, needs: [b]}\n'
        '  b: {desc: y, needs: [a]}\n',
      );
      expect(report.toString(), contains('a → b → a'));
    });

    test('a ring nothing depends on is still found', () {
      // The reason every task is planned rather than one entry point: a cycle
      // off to the side is invisible to a run and fatal the day something
      // reaches it.
      final report = check(
        'version: 1\ntasks:\n'
        '  main: {desc: x, run: [dart]}\n'
        '  orphan-a: {desc: y, needs: [orphan-b]}\n'
        '  orphan-b: {desc: z, needs: [orphan-a]}\n',
      );
      expect(report.toString(), contains('orphan-a → orphan-b → orphan-a'));
    });

    test('one ring is reported once, not once per member', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, needs: [b]}\n'
        '  b: {desc: y, needs: [c]}\n'
        '  c: {desc: z, needs: [a]}\n',
      );
      expect(report.problems, hasLength(1));
    });
  });

  group('a gate set is declared before it is used', () {
    test('a misspelled `gate:` says what the declared names are', () {
      final report = check(
        'version: 1\ngates: [check]\ntasks:\n'
        '  a: {desc: x, gate: [chekc], run: [dart]}\n'
        '',
      );
      expect(report.toString(), contains('names the gate set `chekc`'));
    });

    test('a declared gate nothing is in is refused', () {
      final report = check(
        'version: 1\ngates: [check, release]\ntasks:\n'
        '  a: {desc: x, gate: [check], run: [dart]}\n'
        '',
      );
      expect(report.toString(), contains('gate set `release` is declared'));
      expect(report.toString(), contains('checks nothing'));
    });

    test('using gate sets without declaring any says how to start', () {
      final report = check(
        'version: 1\ntasks:\n'
        '  a: {desc: x, gate: [check], run: [dart]}\n'
        '',
      );
      expect(report.toString(), contains('`gates: [check]`'));
    });

    test('a file that neither declares nor uses gate sets is fine', () {
      // The rule is about a file that USES them. A file with no gate sets at
      // all is a legitimate file and this says nothing about it. (Declaring
      // one nothing is in is the case above, and it is a refusal.)
      final report = check('version: 1\ntasks:\n  a: {desc: x, run: [d]}\n');
      expect(report.ok, isTrue, reason: report.toString());
    });
  });

  group('a gate set and a task are two kinds of thing with one name space', () {
    test('sharing a name is refused, because a person types one word', () {
      final report = check(
        'version: 1\ngates: [check]\ntasks:\n'
        '  check: {desc: x, gate: [check], run: [dart]}\n',
      );
      expect(report.toString(), contains('both a gate set and a task'));
    });

    test('`needs:` naming a gate set says so once, and accurately', () {
      // It used to say `there is no task called \`check\`` first — false,
      // the file declares that name — and the accurate sentence second.
      final report = check(
        'version: 1\ngates: [check]\ntasks:\n'
        '  a: {desc: x, gate: [check], run: [dart]}\n'
        '  b: {desc: y, needs: [check], run: [dart]}\n',
      );
      expect(report.problems, hasLength(1), reason: report.toString());
      expect(report.toString(), isNot(contains('there is no task')));
    });

    test('`needs:` may not name a gate set', () {
      // An edge runs between tasks. A gate set is a list, not a step, and
      // letting one be a node would give the run order two authors.
      final report = check(
        'version: 1\ngates: [check]\ntasks:\n'
        '  a: {desc: x, gate: [check], run: [dart]}\n'
        '  b: {desc: y, needs: [check], run: [dart]}\n',
      );
      expect(report.toString(), contains('edges between tasks'));
    });

    test('`then:` may not either', () {
      final report = check(
        'version: 1\ngates: [check]\ntasks:\n'
        '  a: {desc: x, gate: [check], run: [dart]}\n'
        '  b: {desc: y, then: [check], run: [dart]}\n',
      );
      expect(report.toString(), contains('edges between tasks'));
    });
  });

  group('a set that matches nothing', () {
    test('is caught without running any task', () {
      given(['lib/a.dart']);
      final report = check(
        'version: 1\n'
        "sets:\n  srcs: {include: ['**/*.lake']}\n"
        'tasks:\n  a: {desc: x, all: srcs, run: [dart, \$all]}\n',
        withFilesystem: true,
      );
      expect(report.toString(), contains('is empty'));
    });

    test('a set that matches is fine', () {
      given(['a.lake']);
      final report = check(
        'version: 1\n'
        "sets:\n  srcs: {include: ['**/*.lake']}\n"
        'tasks:\n  a: {desc: x, all: srcs, run: [dart, \$all]}\n',
        withFilesystem: true,
      );
      expect(report.ok, isTrue, reason: report.toString());
    });

    test('without a filesystem the check is simply not done', () {
      // Stated as behaviour so that nobody reads a clean report from a
      // filesystem-less run as proof the globs match something.
      final report = check(
        'version: 1\n'
        "sets:\n  srcs: {include: ['**/*.lake']}\n"
        'tasks:\n  a: {desc: x, all: srcs, run: [dart, \$all]}\n',
      );
      expect(report.ok, isTrue);
    });
  });

  group('everything wrong at once, rather than the first thing', () {
    // The departure from the parser, and the reason for it: `--validate` calls
    // this the first gate a project adopts, and a gate that takes five runs to
    // list five problems is one people stop running.
    late final ValidationReport report;

    setUpAll(() {
      report = validateFile(
        parseXtaskFile(
          'version: 1\ngates: [nobody]\ntasks:\n'
          '  idle: {desc: does nothing}\n'
          '  ghost-verb: {desc: y, do: nope}\n'
          '  ghost-set: {desc: z, all: nowhere, run: [dart, \$all]}\n'
          '  orphan: {desc: w, gate: [nobody, missing], run: [dart]}\n'
          '  ring-a: {desc: v, needs: [ring-b]}\n'
          '  ring-b: {desc: u, needs: [ring-a]}\n',
        ),
        knownVerbs: const {'remove'},
      );
    });

    test('all five are reported in one run', () {
      expect(report.problems, hasLength(5), reason: report.toString());
    });

    test('and each names its own task', () {
      final text = report.toString();
      // A cycle names its members bare, as a chain: `a` → `b` → `a` would be
      // noise around the one thing the line is for.
      for (final name in ['idle', 'ghost-verb', 'ghost-set', 'orphan']) {
        expect(text, contains('`$name`'), reason: name);
      }
      expect(text, contains('ring-a → ring-b → ring-a'));
    });

    test('and each carries the line it was written on', () {
      // Only possible because the model carries spans. Every one of these is
      // raised after parsing, which is exactly the case that used to say
      // "somewhere in your file".
      for (final problem in report.problems) {
        expect(problem.span, isNotNull, reason: problem.message);
      }
      expect(report.toString(), contains('line 4'));
    });
  });

  group('the boundary a link crosses', () {
    // **`--validate` asked the written form and stopped there.** A directory
    // inside the root that is a link to one outside it passes every question
    // a string can be asked, so `in: linked` and `remove`'s `linked/secret`
    // were called "nothing wrong" here and refused by the run — the split
    // this module says it exists to close, in the two places that reach a
    // working directory and a recursive delete.
    //
    // Asked only where the filesystem is: `sets` is already what decides that,
    // and it carries the root the fence is measured from.
    late Directory root;

    setUp(() {
      root = tempRepo('validate_link');
      Directory(p.join(root.parent.path, 'outside-the-root')).createSync();
      Link(
        p.join(root.path, 'linked'),
      ).createSync(p.join(root.parent.path, 'outside-the-root'));
    });

    String reportFor(String yaml) => validateFile(
      parseXtaskFile(yaml),
      knownVerbs: const {'remove'},
      sets: SetExpander(root: root.path),
    ).toString();

    test('is refused for a working directory', () {
      expect(
        reportFor(
          'version: 1\n'
          'tasks:\n'
          '  a: {desc: x, in: linked, run: [echo, hi]}\n',
        ),
        contains('outside the repository'),
      );
    });

    test('and for what `remove` would delete', () {
      expect(
        reportFor(
          'version: 1\n'
          'tasks:\n'
          '  a: {desc: x, do: remove, args: [linked/secret]}\n',
        ),
        contains('through a link'),
      );
    });

    test('and a directory the root really owns is still clean', () {
      Directory(p.join(root.path, 'sub')).createSync();
      expect(
        validateFile(
          parseXtaskFile(
            'version: 1\n'
            'tasks:\n'
            '  a: {desc: x, in: sub, run: [echo, hi]}\n',
          ),
          knownVerbs: const {'remove'},
          sets: SetExpander(root: root.path),
        ).problems,
        isEmpty,
      );
    });

    test('and without a filesystem the question is not asked', () {
      // `sets: null` is what "the filesystem is genuinely unavailable" means
      // here, and it has always meant the checks that read the disk are not
      // done rather than that they answer wrongly.
      expect(
        validateFile(
          parseXtaskFile(
            'version: 1\n'
            'tasks:\n'
            '  a: {desc: x, in: linked, run: [echo, hi]}\n',
          ),
          knownVerbs: const {'remove'},
        ).problems,
        isEmpty,
      );
    });
  }, testOn: 'posix');

  group('`--validate` fences `remove` exactly as the verb does', () {
    // **Written out here rather than called, it drifted the other way.** The
    // verb fences against the repository root; this fenced against the task's
    // own directory, so a link that stays INSIDE the repository was refused by
    // `--validate` with a sentence saying it leaves — about a file the run
    // accepts and carries out.
    late Directory root;

    setUp(() {
      root = tempRepo('validate_fence');
      Directory(p.join(root.path, 'inside')).createSync();
      File(p.join(root.path, 'inside', 'gone')).writeAsStringSync('x');
      Directory(p.join(root.path, 'sub')).createSync();
      Link(p.join(root.path, 'sub', 'escape')).createSync('../inside');
    });

    String reportFor(String yaml) => validateFile(
      parseXtaskFile(yaml),
      knownVerbs: const {'remove'},
      sets: SetExpander(root: root.path),
    ).toString();

    test('so a link that stays inside the repository is not refused', () {
      expect(
        validateFile(
          parseXtaskFile(
            'version: 1\n'
            'tasks:\n'
            '  clean: {desc: c, in: sub, do: remove, args: [escape/gone]}\n',
          ),
          knownVerbs: const {'remove'},
          sets: SetExpander(root: root.path),
        ).problems,
        isEmpty,
      );
    });

    test('and an empty argument is refused here too', () {
      expect(
        reportFor(
          'version: 1\n'
          'tasks:\n'
          "  clean: {desc: c, in: sub, do: remove, args: ['']}\n",
        ),
        contains('names the directory the task runs in'),
      );
    });
  }, testOn: 'posix');

  group('`entry:`', () {
    late Directory root;

    setUp(() => root = tempRepo('entry'));

    ValidationReport check() => validateFile(
      parseXtaskFile('version: 1\nentry: tools/bin/xtask.dart\n'),
      knownVerbs: const {},
      sets: SetExpander(root: root.path),
    );

    test('names a file in a package: nothing wrong', () {
      File(p.join(root.path, 'tools', 'bin', 'xtask.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      File(p.join(root.path, 'tools', 'pubspec.yaml')).writeAsStringSync(
        'name: tools\n',
      );
      expect(check().ok, isTrue, reason: '${check()}');
    });

    test('names no file: said', () {
      expect('${check()}', contains('names no file'));
    });

    test('names a file in no package: said', () {
      File(p.join(root.path, 'tools', 'bin', 'xtask.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      expect('${check()}', contains('is in no package'));
    });

    test('escapes the repository via symlink: refused', () {
      final outside = Directory.systemTemp.createTempSync('xtask_outside_');
      addTearDown(() => outside.deleteSync(recursive: true));
      final outsideFile = File(p.join(outside.path, 'evil.dart'))
        ..writeAsStringSync('void main() {}\n');
      final link = Link(p.join(root.path, 'tools', 'bin', 'xtask.dart'));
      link.parent.createSync(recursive: true);
      link.createSync(outsideFile.path);
      expect('${check()}', contains('escapes the repository'));

      final defaultLink = Link(p.join(root.path, 'bin', 'xtask.dart'));
      defaultLink.parent.createSync(recursive: true);
      defaultLink.createSync(outsideFile.path);
      final report = validateFile(
        parseXtaskFile('version: 1\n'),
        knownVerbs: const {},
        sets: SetExpander(root: root.path),
      );
      expect('$report', contains('escapes the repository'));
    }, testOn: 'posix');
  });
}
