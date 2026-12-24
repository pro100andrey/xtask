/// Whether a task's keys agree with each other.
///
/// Not the parser's: `parse.dart` checks the document against the types, and
/// whether `each:` and `$each` agree is the same kind of question as a
/// dangling `needs:`.
///
/// Answered with a list rather than a throw, so one refusal names every
/// contradiction in a task instead of costing a round of fix-and-rerun each.
/// `parse.dart` is still the gate that refuses on it.
library;

import 'package:source_span/source_span.dart';

import 'errors.dart';
import 'expansion.dart';
import 'model.dart';

/// A `run:` body's argv, or nothing where the body is a verb or absent.
///
/// Both rules below open by asking this, and asked it in the same six lines
/// each — one expression, twice, in one file.
List<String> _argv(Task task) => switch (task.body) {
  RunBody(:final argv) => argv,
  _ => const <String>[],
};

/// Every way [task]'s own keys contradict each other, in the order found.
///
/// Empty when they do not. Needs no filesystem, no graph and no other task —
/// which is what makes it a list rather than a walk.
/// [keySpan] answers where one of [task]'s keys is written, for a rule whose
/// subject is a key rather than the task.
///
/// **A function rather than a field on [Task], and optional rather than
/// required.** Most rules here are about a task as a whole — `all:` beside
/// `each:` is neither key's fault — and point at its name for that reason. Two
/// are not: `timeout:` on a `do:` is a sentence about `timeout:`, and it lost
/// its caret when it moved here from the parser, so a reader was shown the
/// task's name underlined and told something about a key eight lines down.
/// The parser holds the document and can answer this; nothing else has to.
List<XtaskFormatException> incoherences(
  Task task, {
  SourceSpan? Function(String key)? keySpan,
  Iterable<String> fileEnvKeys = const [],
}) => [
  ..._allMarker(task),
  ..._eachMarker(task),
  ..._markerInAName(task),
  ..._setAndUnset(task, keySpan),
  ..._setTwice(task, keySpan),
  ..._requiredAndUnset(task, keySpan),
  ..._spelledTwice(task, keySpan),
  ..._caseVsFileEnv(task, keySpan, fileEnvKeys),
  ..._bodyCannotHonourIt(task, keySpan),
];

/// A variable a task's `env:`, `env-paths:`, `env-required:`, or `env-unset:`
/// spells in a different case from top-level `env:`.
///
/// On POSIX two differently-cased spellings remain distinct variables, whereas
/// Windows reads both as one — so letting both pass validation produces a file
/// that behaves differently per OS.
Iterable<XtaskFormatException> _caseVsFileEnv(
  Task task,
  SourceSpan? Function(String key)? keySpan,
  Iterable<String> fileEnvKeys,
) sync* {
  if (fileEnvKeys.isEmpty) {
    return;
  }
  final topByUpper = {for (final name in fileEnvKeys) name.toUpperCase(): name};
  for (final (key, names) in [
    ('env', task.env.keys),
    ('env-paths', task.envPaths.keys),
    ('env-required', task.envRequired),
    ('env-unset', task.envUnset),
  ]) {
    for (final name in names) {
      final topKey = topByUpper[name.toUpperCase()];
      if (topKey != null && topKey != name) {
        yield XtaskFormatException(
          'task `${task.name}` names `$name` in `$key:`, which differs only '
          'in case from `$topKey` in top-level `env:`. Windows reads both as '
          'one variable — spell them the same way (names are compared without '
          'case, because Windows reads them that way)',
          keySpan?.call(key) ?? task.span,
        );
        break;
      }
    }
  }
}

/// A variable a task's `env:` sets and its `env-unset:` removes.
///
/// **Either answer would be a guess.** Applied in one order the task gets the
/// value, in the other it gets nothing, and the file says both.
///
/// **Compared without case, on every host.** Windows reads `Path` and `PATH`
/// as one variable, so there `env: {Path: x}` beside `env-unset: [PATH]` is
/// the same contradiction spelled twice. The file is one file wherever it is
/// read, and a check that held only on Windows would let it validate clean on
/// the machine it was written on and refuse on the runner. Two variables
/// differing only in case are legal on POSIX and nobody's convention, so
/// refusing them here costs a rename at most.
Iterable<XtaskFormatException> _setAndUnset(
  Task task,
  SourceSpan? Function(String key)? keySpan,
) sync* {
  // `env-paths:` sets a variable as `env:` does, and is the same
  // contradiction beside `env-unset:`.
  final set = {
    for (final name in [...task.env.keys, ...task.envPaths.keys])
      name.toUpperCase(),
  };
  for (final name in task.envUnset) {
    if (set.contains(name.toUpperCase())) {
      yield XtaskFormatException(
        'task `${task.name}` both sets and removes `$name` — `env:` or '
        '`env-paths:` gives it a value and `env-unset:` takes it away, and '
        'which one the body gets '
        'would be the order they were applied in. Keep one (names are '
        'compared without case, because Windows reads them that way)',
        keySpan?.call('env-unset') ?? task.span,
      );
    }
  }
}

/// A variable a task's `env:` and its `env-paths:` both set.
///
/// **Refused rather than ordered**, as [_setAndUnset] refuses its pair: one
/// value is text and the other a path from the root, and which the body gets
/// would be the order the two maps were laid down in. Compared without case,
/// for that function's reason.
Iterable<XtaskFormatException> _setTwice(
  Task task,
  SourceSpan? Function(String key)? keySpan,
) sync* {
  final set = {for (final name in task.env.keys) name.toUpperCase()};
  for (final name in task.envPaths.keys) {
    if (set.contains(name.toUpperCase())) {
      yield XtaskFormatException(
        'task `${task.name}` sets `$name` twice — in `env:` as text and in '
        '`env-paths:` as a path from the root. Keep one (names are compared '
        'without case, because Windows reads them that way)',
        keySpan?.call('env-paths') ?? task.span,
      );
    }
  }
}

/// A variable a task's `env-required:` demands and its `env-unset:` removes.
///
/// **The check would pass and the body would get nothing.** `env-required:`
/// is asked of the environment the run was given, and `env-unset:` then
/// takes the value away from the body — so the one thing the check exists
/// to promise, that the body sees the variable, is the one thing it does not
/// get. Compared without case, for [_setAndUnset]'s reason.
Iterable<XtaskFormatException> _requiredAndUnset(
  Task task,
  SourceSpan? Function(String key)? keySpan,
) sync* {
  final required = {for (final name in task.envRequired) name.toUpperCase()};
  for (final name in task.envUnset) {
    if (required.contains(name.toUpperCase())) {
      yield XtaskFormatException(
        'task `${task.name}` both requires and removes `$name` — '
        '`env-required:` checks that the run was given it and `env-unset:` '
        'then keeps it from the body, so the check passes and the body gets '
        'nothing. Keep one (names are compared without case, because Windows '
        'reads them that way)',
        keySpan?.call('env-unset') ?? task.span,
      );
    }
  }
}

/// The name already in [seen] that Windows reads as the same variable as
/// [name], or null, and then [name] is remembered in [seen].
///
/// The parser asks it of the top-level `env:` and [incoherences] of a task's
/// lists, so that the two agree on what one variable is.
String? earlierSpelling(Map<String, String> seen, String name) {
  final folded = name.toUpperCase();
  final first = seen[folded];
  if (first == null) {
    seen[folded] = name;
  }
  return first;
}

/// One variable spelled twice within one of `env:`, `env-paths:`,
/// `env-required:` or `env-unset:`, in two cases — or, in `env-required:` or
/// `env-unset:`, the same spelling twice.
///
/// **Two keys to YAML, one variable to Windows.** The document has `Path`
/// and `PATH` as two entries, so nothing before this refuses them; the body
/// on Windows is handed both, and which one it reads is the platform's
/// choice rather than the file's. Refused on every host for
/// [_setAndUnset]'s reason: a check that held only on Windows would let the
/// file validate clean where it was written and refuse on the runner.
Iterable<XtaskFormatException> _spelledTwice(
  Task task,
  SourceSpan? Function(String key)? keySpan,
) sync* {
  for (final (key, names) in [
    ('env', task.env.keys),
    ('env-paths', task.envPaths.keys),
    ('env-required', task.envRequired),
    ('env-unset', task.envUnset),
  ]) {
    final seen = <String, String>{};
    for (final name in names) {
      final first = earlierSpelling(seen, name);
      if (first == null) {
        continue;
      }
      if (first == name) {
        // The same spelling twice, which only a list can hold: nothing is
        // read as one by Windows here, and saying so would send the reader
        // looking for a second spelling that is not there.
        yield XtaskFormatException(
          'task `${task.name}` lists `$name` twice in `$key:`. Keep one',
          keySpan?.call(key) ?? task.span,
        );
        break;
      } else {
        yield XtaskFormatException(
          'task `${task.name}` names one variable twice in `$key:` — '
          '`$first` and `$name`, which Windows reads as one, '
          '${switch (key) {
            'env-unset' => 'so one of them removes nothing the other '
                'does not, or was meant to be another variable',
            'env-required' => 'so one of them checks nothing the other '
                'does not, or was meant to be another variable',
            _ => 'so the body there would be handed both and read whichever '
                'the platform picks',
          }}. Keep one (names are compared without case, because Windows '
          'reads them that way)',
          keySpan?.call(key) ?? task.span,
        );
        break;
      }
    }
  }
}

/// A deadline or a stop written on a body that cannot be given one.
///
/// A `run:` body only, for both keys. Dart cannot stop a function from
/// outside, so a `timeout:` on a verb would pass while it went on writing and
/// `interruptible:` would be a promise nothing keeps. A composite has no body
/// at all — its `needs:` are their own tasks and answer for themselves.
Iterable<XtaskFormatException> _bodyCannotHonourIt(
  Task task,
  SourceSpan? Function(String key)? keySpan,
) sync* {
  final name = task.name;
  final at = keySpan ?? (_) => null;
  if (task.timeout != null) {
    if (task.body is DoBody) {
      yield XtaskFormatException(
        'task `$name` puts a `timeout:` on a `do:`, and the engine cannot '
        'honour it: a verb is a Dart function and nothing outside it can stop '
        'one, so the limit would pass while the verb kept running. Put the '
        'deadline inside the verb, which is where logic belongs',
        at('timeout') ?? task.span,
      );
    }
    if (task.body == null) {
      yield XtaskFormatException(
        'task `$name` has a `timeout:` and no body to spend it, so there is '
        'nothing for the limit to be a limit on',
        at('timeout') ?? task.span,
      );
    }
  }
  if (task.interactive) {
    if (task.body is DoBody) {
      yield XtaskFormatException(
        'task `$name` is `interactive:` and its body is a verb. Attaching '
        'terminal stdio and letting a child handle Ctrl-C applies only to '
        'external processes under `run:`',
        at('interactive') ?? task.span,
      );
    }
    if (task.body == null) {
      yield XtaskFormatException(
        'task `$name` is `interactive:` and has no body to hand the terminal '
        'to',
        at('interactive') ?? task.span,
      );
    }
  }
  if (!task.interruptible) {
    return;
  }
  if (task.body is DoBody) {
    yield XtaskFormatException(
      'task `$name` is `interruptible:` and its body is a verb. Stopping '
      'one means stopping a Dart function from outside, which cannot be done — '
      'the flag would be a promise nothing keeps',
      at('interruptible') ?? task.span,
    );
  }
  if (task.body == null) {
    yield XtaskFormatException(
      'task `$name` is `interruptible:` and has no body to stop, so there '
      'is nothing for the flag to be about. Its `needs:` are their own tasks '
      'and say for themselves whether they may be stopped',
      at('interruptible') ?? task.span,
    );
  }
}

/// A marker written where nothing stands for it.
///
/// `exclusive:`, `env-required:`, `env-unset:`, `needs:`, `then:`, `gate:` and
/// the KEYS of `env:` and `env-paths:` hold names, and a name is looked for as
/// written: a token is taken when the walk admits a task, before its set has
/// been read, so there is no member yet for `$each` to stand for; a variable, a
/// task or a gate set called `$each` is one nobody has. Neither refused nor
/// expanded is the one combination that says nothing — `exclusive:
/// [lock-$each]` validated clean and made every member hold the same token,
/// and `env: {$each: '1'}` set a variable literally called `$each` once per
/// member.
Iterable<XtaskFormatException> _markerInAName(Task task) sync* {
  for (final (key, names) in [
    ('exclusive', task.exclusive),
    ('env-required', task.envRequired),
    ('env-unset', task.envUnset),
    ('needs', task.needs),
    ('then', task.then),
    ('gate', task.gate),
    // The keys, not the values: a value is text handed to the child and a
    // marker in one is a substitution like any other.
    ('env', task.env.keys.toList()),
    ('env-paths', task.envPaths.keys.toList()),
  ]) {
    final written = names.where(
      (name) => bareAll.hasMatch(name) || bareEach.hasMatch(name),
    );
    if (written.isEmpty) {
      continue;
    }
    yield XtaskFormatException(
      'task `${task.name}` writes `${written.first}` in `$key:`, and a name '
      'there is looked for as written: there is no member for a marker to '
      'stand for, and left as text it names nothing. Write the name',
      task.span,
    );
  }
}

/// `each:` and its marker have to agree, and the marker has to END what it is
/// written in.
///
/// **The suffix is the line, and it is drawn once.** `$each` standing whole or
/// finishing a string is a value put where a value goes — `packages/$each`,
/// `--flavor=$each`. Text AFTER it is a derived path, `build/$each.dart`, and
/// that is where a substitution stops being a value and becomes a
/// computation. A computation wants a modifier, a modifier wants a language,
/// and this file is not one. Deriving a path is a verb's job.
Iterable<XtaskFormatException> _eachMarker(Task task) sync* {
  final name = task.name;
  final argv = _argv(task);

  if (argv.isNotEmpty && bareEach.hasMatch(argv.first)) {
    yield XtaskFormatException(
      'task `$name` runs `${argv.first}`. The first entry of `run:` is the '
      'program, resolved on PATH before anything is substituted — a member '
      'does not name one',
      task.span,
    );
  }

  final written = [
    ...argv.skip(1),
    ...task.args,
    ...task.env.values,
    // A path from the root composed around a member, as `in:` is.
    ...task.envPaths.values,
    ?task.workingDirectory,
  ];
  // **Every occurrence but a trailing one.** `endsWith` alone looked only at
  // the last, so `$each/$each` passed and the resolver — which substitutes the
  // trailing one — left the other in the argument as literal text.
  final badly = written.where(
    (word) =>
        bareEach.hasMatch(word) &&
        (bareEach.allMatches(word).length > 1 || !word.endsWith(eachMarker)),
  );
  if (badly.isNotEmpty) {
    yield XtaskFormatException(
      'task `$name` writes `${badly.first}`. `\$each` stands for one member '
      'and may end what it is written in, but nothing may follow it: '
      r'`packages/$each` is a path composed around a value, and '
      r'`$each.dart` is a path computed FROM one. Computing belongs in a '
      'verb, where this file cannot go',
      task.span,
    );
  }

  final used = written.any((word) => word.endsWith(eachMarker));
  if (task.each != null && !used) {
    yield XtaskFormatException(
      'task `$name` has `each: ${task.each}` and never writes `\$each`, so '
      'the body runs once per member with no way to tell them apart',
      task.span,
    );
  }
  if (task.each == null && used) {
    yield XtaskFormatException(
      'task `$name` writes `\$each` and has no `each:` to say which set its '
      'members come from',
      task.span,
    );
  }

  // **The one pairing that is provably wrong.** `in: $each` says the member IS
  // the directory, so the member is a path from the repository root and the
  // body runs inside it; the same member in argv is then a path read from two
  // different places. A COMPOSED `in:` — `packages/$each` — says the opposite,
  // that the member is a name, and both halves are legitimate at once.
  if (task.workingDirectory == eachMarker &&
      [...argv.skip(1), ...task.args].any((w) => w.endsWith(eachMarker))) {
    yield XtaskFormatException(
      'task `$name` puts `\$each` in its arguments and also runs `in: '
      r'$each`. A member is a path from the repository root, and `in:` moves '
      'into it — the two would be relative to different places. Compose the '
      r'directory instead, `in: some/dir/$each`, so the member is a name',
      task.span,
    );
  }
}

/// `all:` and its marker have to agree, and the marker has to be a whole
/// argument.
///
/// **Refused here rather than left to make a strange run.** A set named and
/// never used is a task that quietly does not check what its author thought;
/// a marker with no set is a program handed the literal text `$all`. Neither
/// fails — both succeed at the wrong thing, which is what this tool is against.
///
/// A marker inside a larger string is refused too, and that is the line the
/// no-language rule draws: `$all` stands for N arguments, and there is nothing
/// for N arguments to mean inside one. Splitting a string is a shell's job and
/// this has no shell.
Iterable<XtaskFormatException> _allMarker(Task task) sync* {
  final name = task.name;
  final argv = _argv(task);

  // **The program is not an argument.** `run:` names an executable first, and
  // the resolver finds it on PATH before anything is substituted — so `$all`
  // there is not a set expanded into position, it is a program by that name. It
  // counted as a marker here while the resolver substituted only over the
  // arguments, which let a file declare a set, satisfy every check below and
  // reach the command line with nothing: the run then answered 3, saying the
  // machine lacked a tool, about a file that was wrong.
  if (argv.isNotEmpty && bareAll.hasMatch(argv.first)) {
    yield XtaskFormatException(
      'task `$name` runs `${argv.first}`. `\$all` stands for arguments, and '
      'the first entry of `run:` is the program — there is nothing for a set '
      'to expand into there',
      task.span,
    );
  }

  final oneThing =
      [
        ?task.workingDirectory,
        ...task.env.values,
        ...task.envPaths.values,
      ].where(
        bareAll.hasMatch,
      );
  if (oneThing.isNotEmpty) {
    final where = oneThing.first;
    // Neither refused nor substituted before, so the body ran in a directory
    // literally called `$all` and failed much later as "could not be started".
    yield XtaskFormatException(
      'task `$name` writes `\$all` in `$where`. It stands for every member of '
      'a set, and a directory and an environment value are each one thing — '
      'there is nothing for a list to be there',
      task.span,
    );
  }

  final written = [...argv.skip(1), ...task.args];
  final markers = written.where((word) => word == allMarker).length;
  // A delimited token, so that `--allow=\$allowlist` — a literal argument for
  // a tool that does its own expansion — is text and not a mistake.
  final embedded = written.where(
    (word) => word != allMarker && bareAll.hasMatch(word),
  );

  if (embedded.isNotEmpty) {
    yield XtaskFormatException(
      'task `$name` writes `${embedded.first}`. `\$all` stands for every '
      'member of a set, so it is a whole argument or nothing — there is no '
      'meaning for several arguments inside one, and no shell here to split '
      'them',
      task.span,
    );
  }
  if (task.all != null && markers == 0) {
    yield XtaskFormatException(
      'task `$name` has `all: ${task.all}` and never writes `\$all`, so the '
      r'set reaches nothing. Put `$all` where its members belong',
      task.span,
    );
  }
  if (task.all == null && markers > 0) {
    yield XtaskFormatException(
      'task `$name` writes `\$all` and has no `all:` to say which set it '
      'stands for',
      task.span,
    );
  }
  if (markers > 1) {
    yield XtaskFormatException(
      'task `$name` writes `\$all` $markers times. One set expanded twice into '
      'one command line is two answers to what the task is about',
      task.span,
    );
  }
  if (task.all != null && task.each != null) {
    // The combination that means nothing anybody wants: every member of the
    // `each:` set would receive the WHOLE `all:` set.
    yield XtaskFormatException(
      'task `$name` has both `each:` and `all:`. One runs the body once per '
      'member and the other runs it once for all of them; a task is one or '
      'the other',
      task.span,
    );
  }
}

// ── a key that does nothing ─────────────────────────────────────────────────
//
// **Refused by `--validate` alone**: the parser asks [incoherences] and none of
// these, so a file that trips one still runs. A `timeout:`, `interruptible:`
// or `interactive:` on a task with no body is the parser's to refuse, and is
// among [incoherences] with what a verb cannot honour.

/// A task with no body, nothing to depend on and nothing to continue into is a
/// task that does nothing.
///
/// **`then:` counts.** A task whose whole content is a continuation is
/// reached, runs nothing of its own, and then runs what follows it — which is
/// something: `publish then verify`, `verify then notify` runs all three, and
/// the gate doc/reference.md tells every project to adopt must accept what
/// the run accepts.
void checkDoesSomething(Task task, List<XtaskFormatException> problems) {
  if (task.body != null || task.needs.isNotEmpty || task.then.isNotEmpty) {
    return;
  }
  problems.add(
    XtaskFormatException(
      'task `${task.name}` has no body, no `needs:` and no `then:`, so running '
      'it does nothing. A gate set gathers tasks; a task that gathers nothing '
      'is a name with a description attached',
      task.span,
    ),
  );
}

/// A `serial:` with nothing to serialise: it orders the members of an `each:`,
/// and on a task with no `each:` there is one body.
void checkSerial(Task task, List<XtaskFormatException> problems) {
  if (task.serial && task.each == null) {
    problems.add(
      XtaskFormatException(
        'task `${task.name}` is `serial:` and has no `each:`, so there is '
        'one body and nothing for it to be in order with',
        task.span,
      ),
    );
  }
}

/// An `alone:` beside a key it leaves with nothing to do.
///
/// **The same refusal `serial:` without `each:` gets: a key that does nothing,
/// said out loud.** Nothing runs beside a task that runs alone, so a token it
/// holds keeps it apart from nobody, its members are already one at a time,
/// and there is nothing whose failure could stop it where it stands. Each of
/// those reads in the file as a guarantee being made, and the next person to
/// delete `alone:` would believe the one left behind still made it. A task
/// with no body has nothing of its own to run alone.
void checkAlone(Task task, List<XtaskFormatException> problems) {
  if (!task.runsAlone) {
    return;
  }
  if (task.interactive && task.alone) {
    problems.add(
      XtaskFormatException(
        'task `${task.name}` sets both `interactive:` and `alone:` — '
        '`interactive:` already runs alone, so `alone:` is redundant. Drop '
        '`alone:`',
        task.span,
      ),
    );
  }
  final label = task.interactive ? 'interactive:' : 'alone:';
  final idle = <String>[];
  if (task.body == null && !task.interactive) {
    idle.add(
      'has no body, so there is nothing of its own to run with nothing beside '
      'it. Drop `alone:`',
    );
  }
  if (task.exclusive.isNotEmpty) {
    idle.add(
      'holds `exclusive:` tokens, which keep it apart from tasks that already '
      'cannot run beside it. Drop the tokens',
    );
  }
  if (task.serial) {
    idle.add(
      'is `serial:`, which orders members that already run one at a time. '
      'Drop `serial:`',
    );
  }
  if (task.interruptible) {
    idle.add(
      'is `interruptible:`, which lets a failure elsewhere stop it — and '
      'nothing else is running to fail. Drop `interruptible:`',
    );
  }
  for (final reason in idle) {
    problems.add(
      XtaskFormatException(
        'task `${task.name}` is `$label` and $reason',
        task.span,
      ),
    );
  }
}
