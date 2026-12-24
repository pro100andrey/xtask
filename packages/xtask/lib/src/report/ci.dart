/// What `--check-ci` says about each job's steps.
library;

import '../ci.dart';
import '../request.dart';

/// `--check-ci`: what each job runs, and which gate sets nothing runs.
///
/// The unrun list is reported and **not judged**: a gate set is named after
/// who runs it, and that is the jobs plus the human entry points.
/// Nothing in the file tells those apart, and a key that claimed to would be a
/// second place saying what the workflow already says.
List<String> workflow(CiReport report) {
  final unrun = report.unrun.map((gate) => '`$gate`').join(', ');
  final nobody =
      'no job runs: $unrun — right if somebody runs them by hand, wrong if a '
      'job was forgotten, and xtask cannot tell those apart';
  return [
    for (final invocation in report.invocations)
      _ran(invocation.step, invocation.gate),
    // Named rather than passed over. Such a step is not a problem and is not
    // a gate either, and a listing that showed neither would leave a reader
    // unable to tell it had been read at all.
    for (final question in report.questions)
      _asked(question.step, question.mode),
    // **Counted, not silent.** An exemption nobody sees is one nobody
    // revisits, and a workflow that has quietly exempted its way to green
    // should say so in the same breath as it passes.
    for (final step in report.exempted) _exempted(step),
    if (report.ok && report.unrun.isNotEmpty) ...['', nobody],
    if (report.ok && report.unreached.isNotEmpty) ...[
      '',
      ..._unreached(report.unreached),
    ],
  ];
}

/// `, from <where>` when a step's directory is not its own key.
String _movedBy(CiStep step) =>
    step.movedBy == null ? '' : ' (from ${step.movedBy})';

/// The tasks no job reaches, grouped by the gate sets they are in.
///
/// **Grouped, because the grouping is the signal.** A file with a people's
/// gate set beside the jobs' has whole families no job is meant to reach —
/// an editor extension's checks, say — and those come back every run. The
/// task somebody forgot to give a job's label arrives as a group of its own,
/// in the people's set alone, which is the line worth reading.
List<String> _unreached(
  List<({String task, List<String> gates})> unreached,
) {
  final bySets = <String, List<String>>{};
  for (final (:task, :gates) in unreached) {
    // Sorted: `[a, b]` and `[b, a]` are one membership, and two groups for it
    // would hide the one group worth reading among them.
    bySets
        .putIfAbsent(
          ([...gates]..sort()).map((g) => '`$g`').join(', '),
          () => [],
        )
        .add('`$task`');
  }
  const heading =
      'no job reaches these tasks, though each is in a gate set — right if '
      "somebody runs those by hand, wrong if a task was given a person's "
      "gate set and not a job's:";
  return [
    heading,
    for (final MapEntry(key: sets, value: tasks) in bySets.entries)
      '  ${tasks.join(', ')} — in $sets',
  ];
}

String _ran(CiStep step, String gate) =>
    '${step.workflow}: job `${step.job}` runs the gate set `$gate`'
    // The condition is quoted, not judged: whether it holds is the
    // workflow's business, and a reader deciding whether the gate is covered
    // needs to see it beside the gate.
    '${step.condition == null ? '' : ', when `${step.condition}`'}';

String _asked(CiStep step, String mode) =>
    '${step.workflow}: job `${step.job}` asks `$mode`, which is a question '
    'rather than a gate set';

String _exempted(CiStep step) =>
    '${step.workflow}: job `${step.job}` exempts `${step.command}` '
    '— ${step.exemption}';

/// `--check-ci`: why each step is not a job running a gate set.
///
/// The prefix — which workflow, which job, what it runs — is written once
/// here, for the three refusals and for the one line above that is not a
/// refusal at all.
List<String> refusals(CiReport report) => [
  for (final problem in report.problems) _about(problem.step, _why(problem)),
];

String _about(CiStep step, String what) =>
    '${step.workflow}: job `${step.job}` $what';

String _why(CiProblem problem) => switch (problem) {
  RunsACommand(:final step) =>
    'runs `${step.command}`. What runs belongs in the task file as '
        'a task in a gate set; a job runs the gate, so that the two cannot '
        'drift apart',
  RunsAScript(:final lines) =>
    'runs a script of $lines lines, and a script is not read here — a job '
        'runs one invocation of one gate set. Give a gate set a step of its '
        'own, and if the rest must stay a script, say why with '
        '`$exemptionMarker — …` after the `|`',
  RunsAnExpression(:final step) =>
    'runs `${step.command}`, which holds a `\${{ … }}` expression this '
        'checker cannot read. Name the gate set as written, or say why the '
        'step is not one',
  // **The command line's own sentence, not a guess at it.** Such a step may
  // name a gate set correctly and still exit before doing anything, and
  // "what runs belongs in the task file" about it sends the reader to move a
  // task that is already where it should be.
  RunsSomethingRefused(:final step, :final refusal) =>
    'runs `${step.command}`, which xtask refuses: $refusal',
  RunsAnUndeclaredGate(:final gate, :final declared) =>
    'runs the gate set `$gate`, which this file does not declare — so the job '
        'runs nothing'
        '${declared.isEmpty ? '' : '. Declared: ${_names(declared)}'}',
  RunsSomewhereElse(:final step, :final gate, :final where) =>
    isExpression(where)
        ? 'runs `$gate` under `working-directory: $where`'
              '${_movedBy(step)}, an expression — so which `$xtaskFileName` '
              'it reads cannot be said here, and a value that names a '
              "directory with a file of its own runs THAT file's `$gate`. "
              'Name the directory, or say why this step is not this '
              "file's gate"
        : 'runs `$gate` under `working-directory: $where`'
              '${_movedBy(step)}, which has an `$xtaskFileName` of its own — '
              'so the invocation reads that file and runs ITS `$gate`, and '
              "says nothing about this one. This file's gate set is left with "
              'no job running it: name it in a step at the root, or say why '
              'this one is not it',
  RunsAGateThatCannotFail(:final gate, :final onTheJob, :final written) =>
    isExpression(written)
        ? 'runs the gate set `$gate` with `continue-on-error: $written` on '
              '${onTheJob ? 'its job' : 'the step'}, an expression — so '
              'whether a red gate stops anything cannot be said here, and '
              'where it is true it stops nothing. Remove the key, or say why '
              "this step is not this file's gate"
        : 'runs the gate set `$gate` with `continue-on-error: true` on '
              '${onTheJob ? 'its job' : 'the step'}, so the gate can go red '
              'and stop nothing. A gate nothing enforces is the green nobody '
              'checked, which is the whole of what this mode is for',
  RunsATaskNotAGate(:final task, :final declared) =>
    'runs the task `$task` rather than a gate set. The job does run it — and '
        'only it: the next task added to the gate this one is in is a task no '
        'job runs, which is the drift a job naming a gate set cannot have'
        '${declared.isEmpty ? '' : '. Declared: ${_names(declared)}'}',
  RunsPartOfAGate(:final gate, :final sets) =>
    'runs `$gate` with `--only` over '
        '${sets.map((set) => '`$set`').join(', ')}, so the job runs part '
        'of it and reads as all of it — a member added later is one no job '
        'checks. Drop `--only`, or say why this step is not the gate',
  NamesAGateWithoutRunningIt(:final mode, :final named) =>
    'names the gate set `$named` under `$mode`, which asks about it rather '
        'than running it — so the job passes having run nothing of it',
  // The reason is the whole price of the exemption. Without it the marker is
  // a way of turning a red gate green and leaving nothing behind that says
  // who did it or what for.
  ExemptsWithoutSaying(:final step) =>
    'exempts `${step.command}` and gives no reason. Write it after '
        '`$exemptionMarker`: the reason is what someone reads before deleting '
        'the line, and what makes an exemption possible to weigh',
  ExemptsNothing(:final step, :final reaches) =>
    'exempts `${step.command}`, which reaches xtask as `$reaches` — '
        'so the marker excuses '
        'nothing — the step was never going to be reported as a command. A '
        'marker that excuses nothing hides the findings under it and makes '
        'the load-bearing ones impossible to find',
};

/// [of], sorted and joined.
///
/// Not shared beyond this file on purpose. Three modules render a list of gate
/// set names, and they are three different questions — a task naming an
/// undeclared one, a workflow step naming one, `--gate-members` given one —
/// so what they have in common is a one-line idiom rather than a rule. A
/// formatter reaching into the type module to save that line would be putting
/// message rendering where the shapes live.
String _names(Iterable<String> of) => (of.toList()..sort()).join(', ');
