/// Checking that the CI file and the gate sets still agree.
///
/// A checker rather than a generator: producing the workflow means a template
/// inside `xtask.yaml`, and templating is where an expression language starts.
/// A check closes the same drift by reading the workflow somebody wrote and
/// comparing it with the gate sets, in both directions.
///
/// The rule is that a `run:` step is one invocation of one declared gate set,
/// and it is applied to the step **as written**. This module runs no shell and
/// knows little of one: quotes, redirections, and the operators that make a
/// line more than one command. No builtins and no expansion. Every further
/// reading of shell a checker attempts is a way for a step that runs nothing
/// to be counted as running something, so a step this cannot read whole is
/// reported rather than guessed at, and [exemptionMarker] is what a person
/// writes where the rule is wrong.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'boundary.dart';
import 'errors.dart';
import 'gates.dart';
import 'graph.dart';
import 'model.dart';
import 'readable.dart' show withoutByteOrderMark;
import 'request.dart';

/// Where a workflow lives, relative to the repository root.
const workflowDirectory = '.github/workflows';

/// One `run:` step of one job.
final class CiStep {
  const CiStep(
    this.workflow,
    this.job,
    this.command, {
    this.exemption,
    this.condition,
    this.readsAnotherFile,
    this.movedBy,
    this.directory,
    this.cannotFail = false,
    this.jobCannotFail = false,
    this.continueOnError = 'true',
  });

  /// The file it came from, relative to the repository root.
  final String workflow;

  final String job;

  /// The step's `run:`, trimmed, with a `\` at the end of a line joining it to
  /// the next. A step whose `run:` still holds a line break is a script.
  final String command;

  /// The reason written after [exemptionMarker] on the `run:` line, or null
  /// when there is no marker. Empty when the marker gives no reason.
  final String? exemption;

  /// The step's `if:`, as written, or null.
  ///
  /// Reported beside the gate the step runs and not judged: whether the
  /// condition holds is the workflow's business, and a checker that decided
  /// it would be reading an expression language it does not have.
  final String? condition;

  /// The step's `working-directory:` — its own, or the default its job or
  /// workflow gives it — when a different `xtask.yaml` is there, or when it is
  /// a `${{ … }}` expression and which file it reaches cannot be said; as
  /// written, and null otherwise.
  ///
  /// **An expression is not read as "nowhere".** `working-directory:
  /// ${{ matrix.package }}` moves each cell into a directory this checker
  /// cannot name, and counting it as the root's gate would credit the root
  /// with a run that may read a different file in every cell — the guess the
  /// rest of this file refuses to make about a `run:` line.
  ///
  /// **`working-directory:` is the sanctioned prefix and stays one.** A step
  /// that moves into a directory with no file of its own still reaches this
  /// one, because the file is looked for upwards — so the gate it names is
  /// this file's gate and the credit is right. What is not right is a
  /// directory holding its own `xtask.yaml`: the invocation reads THAT file,
  /// runs its gate set of that name, and says nothing about this one, while
  /// being counted here as the job that runs it. A silent green in the mode
  /// written to prevent them.
  ///
  /// Decided where the root is known and carried as a fact, so that judging a
  /// step stays a question about the step.
  final String? readsAnotherFile;

  /// The step's `working-directory:` as a path from the root, with `/`,
  /// where it is one written out and inside the root; null for the root, an
  /// expression, and a path that leaves it.
  ///
  /// What a relative path on the `run:` line is read from: `dart run
  /// bin/tasks.dart` under `working-directory: tools` runs
  /// `tools/bin/tasks.dart`, and matched as written against `entry:
  /// tools/bin/tasks.dart` it was called any other program.
  final String? directory;

  /// Where [readsAnotherFile] came from when it is not the step's own key —
  /// `its job's \`defaults: run:\`` or `the workflow's …` — so a reader looks
  /// where it is written; null for the step's own.
  final String? movedBy;

  /// Whether `continue-on-error:` on the step or its job means the result
  /// cannot fail the job.
  ///
  /// A gate whose red does not stop anything is a gate nothing enforces, and
  /// it was being credited as an invocation. The sibling key `if:` was read
  /// from the first; this one was not read at all.
  final bool cannotFail;

  /// Whether the key is on the JOB rather than on this step — which is where a
  /// reader has to go to remove it, and the only reason the two are separate.
  final bool jobCannotFail;

  /// The `continue-on-error:` behind [cannotFail], as written: `true`, or a
  /// `${{ … }}` expression, which may be true and so is not credited as
  /// enforcing — the rule [readsAnotherFile] follows for a directory.
  final String continueOnError;
}

/// What a person writes on a `run:` line that is not a gate set.
///
/// The rule is blanket, so the exception is written where the exception is,
/// by the person who knows why — and only there: on the step's own `run:`
/// line, after the command, or after the `|` of a block. One placement,
/// because every further placement is a line that may belong to something
/// else.
///
/// The reason is required. A marker with nothing after it is refused, because
/// a marker with nothing after it is what this becomes when it is reached for
/// to make a red gate green.
const exemptionMarker = '# xtask: not a gate';

/// Why a step is not a job running a gate set.
///
/// A value rather than a sentence: `report.dart` is where the tool's sentences
/// live, and a reason that carries its own facts cannot be put into the wrong
/// one.
sealed class CiProblem {
  const CiProblem(this.step);

  /// The step it is about.
  final CiStep step;
}

/// A step that names a command rather than a gate set.
///
/// The duplicate list growing back, and it grows exactly like this: somebody
/// adds `- run: dart analyze` instead of a task to the file.
final class RunsACommand extends CiProblem {
  const RunsACommand(super.step);
}

/// A step whose `run:` is more than one line.
///
/// A script is not read, because reading it means reading shell. What it
/// contains is the author's to say: a marker on the `run: |` line excuses the
/// whole of it, and a gate set it invokes belongs in a step of its own.
final class RunsAScript extends CiProblem {
  const RunsAScript(super.step, this.lines);

  final int lines;
}

/// A step whose `run:` contains a `${{ … }}` expression.
///
/// What the expression comes to is decided by the CI host when the job runs,
/// so nothing about this step can be checked here.
final class RunsAnExpression extends CiProblem {
  const RunsAnExpression(super.step);
}

/// A step the command line itself would turn away.
///
/// It may name a gate set correctly and still exit before doing anything —
/// `-j abc`, a trailing `-j`, arguments after `--` for a gate set that has no
/// body. [refusal] is the command line's own sentence about it.
final class RunsSomethingRefused extends CiProblem {
  const RunsSomethingRefused(super.step, this.refusal);

  final String refusal;
}

/// A step that names a gate set in a mode, so the job does not run it.
///
/// `xtask --dry-run ci-analyze` reads, in a job called `ci-analyze`, as though
/// the gate is covered; nothing of it happens.
final class NamesAGateWithoutRunningIt extends CiProblem {
  const NamesAGateWithoutRunningIt(super.step, this.mode, this.named);

  /// The mode flag that made it a question rather than a run.
  final String mode;

  /// The gate set or task the step named.
  final String named;
}

/// A step that runs a gate set narrowed by `--only`.
///
/// `xtask ci --only packages=packages/a` runs the gate over one package of
/// however many there are, in a job that reads as the gate. Every package
/// added after it is one no job checks.
final class RunsPartOfAGate extends CiProblem {
  const RunsPartOfAGate(super.step, this.gate, this.sets);

  /// The gate set or task the step names.
  final String gate;

  /// The sets the step narrows, in the order it wrote them.
  final List<String> sets;
}

/// An exemption marker with nothing after it.
final class ExemptsWithoutSaying extends CiProblem {
  const ExemptsWithoutSaying(super.step);
}

/// An exemption on a step that reaches xtask after all.
///
/// The marker says the step is not a gate set. On a step that names one, or
/// asks xtask a question, it says something untrue and excuses nothing — and
/// a marker that excuses nothing is how the load-bearing ones become
/// impossible to find.
final class ExemptsNothing extends CiProblem {
  const ExemptsNothing(super.step, this.reaches);

  /// What the step turned out to be: a gate set, or the mode it asks for.
  final String reaches;
}

/// A step naming a gate set this file does not declare — so the job runs
/// nothing.
final class RunsAnUndeclaredGate extends CiProblem {
  const RunsAnUndeclaredGate(super.step, this.gate, this.declared);

  final String gate;

  /// The gate sets the file does declare, for the message to name.
  final Set<String> declared;
}

/// A step that runs a gate set somewhere other than the repository root.
///
/// The invocation reads the `xtask.yaml` in that directory, so it says nothing
/// about this one. Counted as this file's gate it is a silent green: the gate
/// looked run, and the task added to it next week is run by nothing.
final class RunsSomewhereElse extends CiProblem {
  const RunsSomewhereElse(super.step, this.gate, this.where);

  final String gate;

  /// The step's `working-directory:`, as written.
  final String where;
}

/// A step whose result cannot fail its job.
///
/// `continue-on-error: true`, on the step or on the job. The gate runs and its
/// red stops nothing, so nothing is enforced — and it was being counted as the
/// invocation that enforces it.
final class RunsAGateThatCannotFail extends CiProblem {
  const RunsAGateThatCannotFail(
    super.step,
    this.gate,
    this.onTheJob,
    this.written,
  );

  final String gate;

  /// Whether the key is on the job rather than on the step, which is where a
  /// reader has to go to remove it.
  final bool onTheJob;

  /// The value as written: `true`, or an expression that may be.
  final String written;
}

/// A step naming a task where a gate set belongs.
///
/// **Its own finding, because the other one's sentence is untrue about it.**
/// A step running a declared task runs something; reported as an undeclared
/// gate set it was told "the job runs nothing", which sends the reader to look
/// for a typo in a name that is spelt correctly. What is actually wrong is
/// that the CI file has named a MEMBER of a list where the list belongs, so
/// the next task added to that gate is one no job runs and nothing says so.
final class RunsATaskNotAGate extends CiProblem {
  const RunsATaskNotAGate(super.step, this.task, this.declared);

  /// The task the step names.
  final String task;

  /// The gate sets the file declares, for the message to point at.
  final Set<String> declared;
}

/// What `--check-ci` found.
final class CiReport {
  const CiReport({
    required this.invocations,
    required this.problems,
    required this.unrun,
    required this.questions,
    required this.exempted,
    this.unreached = const [],
  });

  /// Every step that is a well-formed invocation, by gate set.
  final List<({CiStep step, String gate})> invocations;

  /// Steps that reach xtask without running a gate — `--validate`, `--list`,
  /// `--check-ci`.
  ///
  /// Reported and not judged: such a step names no command that could drift
  /// from the task file, and `--check-ci` itself is one.
  final List<({CiStep step, String mode})> questions;

  /// Steps a person exempted, with the reason each gave.
  ///
  /// Counted rather than passed over: an exemption nobody can see is one
  /// nobody revisits.
  final List<CiStep> exempted;

  /// Steps that are not one invocation of one declared gate set.
  final List<CiProblem> problems;

  /// Gate sets no job runs.
  ///
  /// Not a problem. A gate set is named after who runs it, and that is the
  /// jobs *plus the people*; nothing in the file distinguishes those, and a
  /// key that claimed to would be a second place saying what the workflow
  /// already says.
  final List<String> unrun;

  /// Tasks in some gate set that no job's run reaches, in file order, each
  /// with the gate sets it is in.
  ///
  /// **What [unrun] cannot show.** A file with a gate set for people and
  /// gate sets for jobs asks every task in the first to carry one of the
  /// second as well, and the people's set is always on [unrun] — so the task
  /// added to it next week without a job's label is on no list, and CI never
  /// runs it. Reached means anywhere in the plan of a gate set a job runs,
  /// `needs:` and `then:` included. Reported and not judged, for [unrun]'s
  /// reason.
  final List<({String task, List<String> gates})> unreached;

  bool get ok => problems.isEmpty;
}

/// What one step turns out to be: the findings it carries, and the one thing
/// it counts as.
typedef StepVerdict = ({
  List<CiProblem> problems,
  String? gate,
  String? question,
  bool exempted,
});

/// Reads one step and says what it is.
///
/// Pure, and the whole of the rule: no directory, no file, no other step.
///
/// A step may carry more than one finding. The marker is one fact and what it
/// stands over is another — a misspelled gate set under an exemption is both
/// a job that runs nothing and a marker that excuses nothing — and reporting
/// one instead of the other is how a silent green gets in.
StepVerdict judge(
  CiStep step,
  Set<String> declared,
  Set<String> tasks, {
  String? entry,
}) {
  final problems = <CiProblem>[];
  final written = step.exemption;
  if (written != null && written.isEmpty) {
    problems.add(ExemptsWithoutSaying(step));
  }
  // An exemption IS its reason; without one there is nothing to weigh, and
  // the step is read as though the marker were not there.
  final reason = written == null || written.isEmpty ? null : written;

  StepVerdict verdict({
    String? gate,
    String? question,
    bool exempted = false,
  }) => (
    problems: List.unmodifiable(problems),
    gate: gate,
    question: question,
    exempted: exempted,
  );

  // The marker is weighed last, and only against a step that would otherwise
  // be reported as a command. What it says is "this step is not a gate set",
  // which is a sentence about exactly one of the readings below.
  switch (_readStep(step.command, entry: entry, from: step.directory)) {
    case _Refused(:final refusal):
      problems.add(RunsSomethingRefused(step, refusal));
      if (reason != null) {
        problems.add(ExemptsNothing(step, 'a step the command line refuses'));
      }
      return verdict();
    case _Gate(:final gate, :final narrowed):
      // **Two questions about one step: is the name right, and does this
      // invocation ENFORCE the gate here?** The second is what
      // `working-directory:` and `continue-on-error:` answer, and neither is
      // about how the command line is spelt.
      final elsewhere = step.readsAnotherFile;
      final enforces = elsewhere == null && !step.cannotFail;

      // The marker excuses a step that was never this file's gate to begin
      // with — a nested package running its own, or one deliberately allowed
      // to be soft — which is exactly what an exemption is for. A step that
      // DOES enforce the gate is not excused by it: it runs, and saying it is
      // not a gate set would be untrue.
      if (reason != null && !enforces) {
        return verdict(exempted: true);
      }

      final undeclared = !declared.contains(gate);
      if (undeclared) {
        // Which of the two it is decides the sentence, and one of them would
        // be false about the other.
        problems.add(
          tasks.contains(gate)
              ? RunsATaskNotAGate(step, gate, declared)
              : RunsAnUndeclaredGate(step, gate, declared),
        );
      }
      // A step narrowed by `--only` and marked is a job per package on
      // purpose, which is what an exemption is for — and it excuses the
      // narrowing, not the name: `chek --only …` under a marker still runs
      // nothing of `check`.
      if (reason != null && narrowed.isNotEmpty) {
        return problems.isEmpty ? verdict(exempted: true) : verdict();
      }
      if (elsewhere != null) {
        problems.add(RunsSomewhereElse(step, gate, elsewhere));
      }
      if (step.cannotFail) {
        problems.add(
          RunsAGateThatCannotFail(
            step,
            gate,
            step.jobCannotFail,
            step.continueOnError,
          ),
        );
      }
      if (reason != null) {
        problems.add(ExemptsNothing(step, gate));
      }
      if (narrowed.isNotEmpty) {
        // Said only of a declared gate set: of a task or a misspelling, the
        // sentence above is the one that is true, and this one would not be.
        if (!undeclared) {
          problems.add(RunsPartOfAGate(step, gate, narrowed));
        }
        return verdict();
      }
      if (!enforces) {
        return verdict();
      }
      // The job runs it whatever the marker says, so it is not left unrun.
      return verdict(gate: undeclared ? null : gate);
    case _GateWithArguments(:final name):
      // A gate set has no body, so the arguments reach nothing and the step
      // exits 2. A task with one takes them, and the step is then naming a
      // task where a gate set belongs — which has its own sentence.
      if (tasks.contains(name) && !declared.contains(name)) {
        problems.add(RunsATaskNotAGate(step, name, declared));
      } else {
        problems.add(
          RunsSomethingRefused(
            step,
            'a gate set gathers tasks and runs nothing of its own, so there '
            'is nothing for the arguments after `--` to be arguments to',
          ),
        );
      }
      if (reason != null) {
        problems.add(ExemptsNothing(step, 'a step the command line refuses'));
      }
      return verdict();
    case _Names(:final mode, :final named):
      problems.add(NamesAGateWithoutRunningIt(step, mode, named));
      if (reason != null) {
        problems.add(ExemptsNothing(step, named));
      }
      return verdict();
    case _Question(:final mode):
      if (reason != null) {
        problems.add(ExemptsNothing(step, mode));
        return verdict();
      }
      return verdict(question: mode);
    case _Command():
      if (reason != null) {
        return verdict(exempted: true);
      }
      problems.add(RunsACommand(step));
      return verdict();
    case _Script(:final lines):
      if (reason != null) {
        return verdict(exempted: true);
      }
      problems.add(RunsAScript(step, lines));
      return verdict();
    case _Expression():
      if (reason != null) {
        return verdict(exempted: true);
      }
      problems.add(RunsAnExpression(step));
      return verdict();
  }
}

/// Every `run:` step of every workflow under [root], in a stable order.
///
/// Sorted, because `listSync` answers in the filesystem's order and two
/// workflows would then print their findings one way on one machine and the
/// other way on the next.
List<CiStep> workflowSteps(String root) {
  final directory = Directory(underRoot(root, workflowDirectory));
  if (!directory.existsSync()) {
    throw XtaskFormatException(
      'there is no `$workflowDirectory` under `$root`, so there is nothing to '
      'check this file against',
    );
  }

  final List<FileSystemEntity> present;
  try {
    present = directory.listSync();
  } on FileSystemException catch (problem) {
    // `existsSync` above is a window: it can be true and this still fail.
    throw XtaskFormatException(
      'cannot read `$workflowDirectory` under `$root`: '
      '${problem.osError?.message ?? problem.message}',
    );
  }

  final files = present.whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    for (final workflow in files)
      if (_isAWorkflow(p.basename(workflow.path)))
        ..._steps(
          workflow,
          p.posix.join(workflowDirectory, p.basename(workflow.path)),
          root,
        ),
  ];
}

bool _isAWorkflow(String name) =>
    name.endsWith('.yml') || name.endsWith('.yaml');

/// What the workflows under [root] run, checked against [file]'s gate sets.
///
/// Throws [XtaskFormatException] when there is nothing to check. A repository
/// with no workflow, or one whose workflow never invokes `xtask`, is not a
/// repository this question has an answer for — and answering 0 would let a
/// gate that asks it pass after somebody deleted the CI file.
CiReport checkCi(XtaskFile file, {required String root}) {
  final declared = file.gates.keys.toSet();

  final invocations = <({CiStep step, String gate})>[];
  final questions = <({CiStep step, String mode})>[];
  final exempted = <CiStep>[];
  final problems = <CiProblem>[];

  for (final step in workflowSteps(root)) {
    final verdict = judge(
      step,
      declared,
      file.tasks.keys.toSet(),
      entry: file.entry,
    );
    problems.addAll(verdict.problems);
    if (verdict.gate case final gate?) {
      invocations.add((step: step, gate: gate));
    }
    if (verdict.question case final mode?) {
      questions.add((step: step, mode: mode));
    }
    if (verdict.exempted) {
      exempted.add(step);
    }
  }

  // Only a run or a finding counts as something to check against. A step
  // somebody exempted does not invoke xtask, and a step that asks xtask a
  // question runs no gate — so a workflow of nothing but `- run: xtask
  // --check-ci` would otherwise pass with its actual invocation deleted.
  if (invocations.isEmpty && problems.isEmpty) {
    throw XtaskFormatException(
      questions.isEmpty
          ? 'nothing under `$workflowDirectory` invokes xtask, so there is '
                'nothing to check this file against'
          : 'nothing under `$workflowDirectory` runs a gate set — the steps '
                'there ask xtask questions, and a question checks nothing '
                'against this file',
    );
  }

  final run = {for (final invocation in invocations) invocation.gate};
  final reached = {
    for (final gate in run)
      for (final step in _planOrNothing(file, gate)) step.task.name,
  };
  return CiReport(
    unreached: List.unmodifiable([
      for (final task in file.tasks.values)
        if (task.gate.isNotEmpty && !reached.contains(task.name))
          (task: task.name, gates: task.gate),
    ]),
    invocations: List.unmodifiable(invocations),
    questions: List.unmodifiable(questions),
    exempted: List.unmodifiable(exempted),
    problems: List.unmodifiable(problems),
    unrun: List.unmodifiable([
      for (final gate in declared.toList()..sort())
        if (!run.contains(gate) && tasksInGate(file, gate).isNotEmpty) gate,
    ]),
  );
}

/// The steps a run of [gate] would take, or none when the file refuses it.
///
/// A gate set that cannot be planned — empty, or in a cycle — is `--validate`'s
/// to report, and a run of it reaches nothing; this question is only about
/// what IS reached.
List<PlanStep> _planOrNothing(XtaskFile file, String gate) {
  try {
    return planFor(file, gate).steps;
  } on XtaskFormatException {
    return const [];
  }
}

// ── reading one step ────────────────────────────────────────────────────────

/// What one step's `run:` turns out to be.
sealed class _Reading {
  const _Reading();
}

/// A step naming something and passing arguments after `--`.
///
/// Whether that reaches anything depends on what the name is, which only the
/// file can say — so the reading carries the fact and the judgement decides.
final class _GateWithArguments extends _Reading {
  const _GateWithArguments(this.name);

  final String name;
}

/// One invocation of the gate set (or task) [gate].
final class _Gate extends _Reading {
  const _Gate(this.gate, [this.narrowed = const []]);

  final String gate;

  /// The sets `--only` narrowed, which makes it a run of part of [gate].
  final List<String> narrowed;
}

/// An invocation the command line refuses, in its own words.
final class _Refused extends _Reading {
  const _Refused(this.refusal);

  final String refusal;
}

/// A question asked of xtask — a mode that names nothing.
final class _Question extends _Reading {
  const _Question(this.mode);

  final String mode;
}

/// A mode that names a gate set without running it.
final class _Names extends _Reading {
  const _Names(this.mode, this.named);

  final String mode;
  final String named;
}

/// A command line that does not invoke xtask.
final class _Command extends _Reading {
  const _Command();
}

/// More than one line.
final class _Script extends _Reading {
  const _Script(this.lines);

  final int lines;
}

/// A `${{ … }}` in it.
final class _Expression extends _Reading {
  const _Expression();
}

/// What [command] turns out to be, read as written.
///
/// One command line, its redirections set aside and the rest split on
/// whitespace. The words after xtask are handed to the command line's own
/// parser, so `--check-ci` and `xtask` cannot disagree about what a step would
/// do.
_Reading _readStep(String command, {String? entry, String? from}) {
  if (command.contains('\n')) {
    return _Script(command.split('\n').length);
  }
  if (isExpression(command)) {
    return const _Expression();
  }
  final line = _withoutRedirections(command);
  if (line == null) {
    return const _Command();
  }
  final words = line.trim().split(RegExp(r'\s+'));
  final arguments = _argumentsToXtask(words, entry: entry, from: from);
  if (arguments == null) {
    return const _Command();
  }
  return _readWords([for (final word in arguments) _unquoted(word)]);
}

/// A redirection's operator, without the descriptor number before it.
final _redirection = RegExp(r'>>|>&|>\||>|<&|<');

/// [command] without its redirections, or null when it is more than one
/// command, or cannot be told apart from that.
///
/// A redirection changes neither which program runs nor the status it exits
/// with, so `xtask check >> "$GITHUB_STEP_SUMMARY"` is the gate's step. A
/// pipe, `&&`, `||`, `;`, `&` and command substitution run something else or
/// hide that status, written with or without spaces around them. A heredoc,
/// process substitution, a redirection with no target and a quote left open
/// are not read. Nor is `&>`: `bash` sends both streams to the file, and `sh`
/// runs what precedes it in the background.
String? _withoutRedirections(String command) {
  final kept = StringBuffer();
  String? quote;
  // Null outside a redirection; inside one, whether its target has begun.
  bool? target;
  for (var i = 0; i < command.length; i++) {
    final c = command[i];
    final next = i + 1 < command.length ? command[i + 1] : '';
    if (quote != "'" && (c == '`' || (c == r'$' && next == '('))) {
      return null;
    }
    if (quote == null) {
      final redirects = c == '<' || c == '>';
      final blank = c == ' ' || c == '\t';
      if (target != null && (redirects || blank)) {
        if (target) {
          target = null;
        } else if (blank) {
          continue;
        } else {
          return null;
        }
      }
      if (redirects) {
        final operator = _redirection.matchAsPrefix(command, i)!;
        if (operator.end < command.length &&
            '<>&|('.contains(command[operator.end])) {
          return null;
        }
        // The number in `2>` belongs to the operator, not to the words.
        final before = kept.toString();
        kept
          ..clear()
          ..write(before.replaceFirst(_descriptor, ''))
          ..write(' ');
        target = false;
        i = operator.end - 1;
        continue;
      }
      if (c == ';' || c == '|' || c == '&') {
        return null;
      }
      if (target == false && c == '#') {
        return null;
      }
    }
    var read = c;
    if (quote != "'" && c == r'\' && next.isNotEmpty) {
      read = '$c$next';
      i++;
    } else if (quote == null && (c == '"' || c == "'")) {
      quote = c;
    } else if (c == quote) {
      quote = null;
    }
    if (target == null) {
      kept.write(read);
    } else {
      target = true;
    }
  }
  return quote != null || target == false ? null : kept.toString();
}

/// The descriptor number at the end of what precedes a redirection's operator,
/// where it is a word of its own.
final _descriptor = RegExp(r'(?<![^ \t])[0-9]+$');

/// The words after xtask, where xtask is being **run**, or null.
///
/// In command position only: the first word, or the program `dart` is told to
/// run. A mention anywhere else — `echo run xtask check`, `cp ./xtask
/// /usr/local/bin`, `timeout 600 ./xtask check` — is a command like any other,
/// because telling the ones that run xtask from the ones that mention it
/// means knowing what every program does with its arguments, and that list is
/// never finished. A step that needs a prefix has a key for it: `timeout:` on
/// the task, `working-directory:` on the step.
List<String>? _argumentsToXtask(
  List<String> words, {
  String? entry,
  String? from,
}) {
  if (_namesXtask(words.first, entry: entry, from: from)) {
    return words.skip(1).toList();
  }
  if (words.first != 'dart') {
    return null;
  }
  for (var at = 1; at < words.length; at++) {
    final word = words[at];
    if (word == 'run' || word.startsWith('-')) {
      continue;
    }
    return _namesXtask(word, entry: entry, from: from)
        ? words.skip(at + 1).toList()
        : null;
  }
  return null;
}

/// Whether [word] is how a project reaches xtask.
///
/// Loose about the path and the platform — `xtask`, `./xtask`, `:xtask`,
/// `xtask:xtask`, `bin/xtask.dart`, `.\xtask.exe` — because the entry point
/// is the project's, and a checker that only recognised one spelling would
/// report a working workflow as broken. A file named by `entry:` is one
/// more: `dart run tool/tasks.dart check` runs a gate set in a project whose
/// entry point is that file.
///
/// **That file by its whole path, not its name.** A name like `xtask` is
/// this tool's and nobody else's, so any directory may come before it; a
/// name like `main.dart` is everybody's, and `dart run bin/main.dart serve`
/// beside `entry: tool/main.dart` is the application starting, not a gate
/// set called `serve` that the file does not declare. The word must end in
/// every segment of `entry:` — `./tool/main.dart` and
/// `$GITHUB_WORKSPACE/tool/main.dart` do. A bare `main.dart` under
/// `working-directory: tool` does not: read as a command, it is reported,
/// which is a question asked where the looser reading would have been a
/// guess — unless the step's `working-directory:` is a directory written
/// out, [from]: then a relative word is read from it, as the shell reads it,
/// and `bin/main.dart` under `tool` is `tool/main.dart`'s own path.
bool _namesXtask(String word, {String? entry, String? from}) {
  final name = word.replaceAll(r'\', '/');
  final base = name.substring(name.lastIndexOf('/') + 1);
  return (entry != null && _endsWith(_fromRoot(name, from), entry)) ||
      base == 'xtask' ||
      base == 'xtask.exe' ||
      base == 'xtask.bat' ||
      base == 'xtask.dart' ||
      base.endsWith(':xtask');
}

/// [name], a path with `/`, read from the directory [from] under the root
/// where it is relative, and as written otherwise: absolute, a variable's,
/// or climbing out of the root, which is nothing this checker can follow.
String _fromRoot(String name, String? from) {
  if (from == null ||
      name.startsWith(r'$') ||
      name.startsWith('~') ||
      p.posix.isAbsolute(name) ||
      p.windows.isAbsolute(name)) {
    return name;
  }
  final joined = p.posix.normalize(p.posix.join(from, name));
  return joined == '..' || joined.startsWith('../') ? name : joined;
}

/// Whether the path [name] ends in every segment of [entry], both with `/`
/// — and neither with a `.` or an empty segment, which name nothing.
bool _endsWith(String name, String entry) {
  List<String> segments(String path) => [
    for (final segment in path.split('/'))
      if (segment != '.' && segment.isNotEmpty) segment,
  ];
  final whole = segments(name);
  final tail = segments(entry);
  if (whole.length < tail.length) {
    return false;
  }
  for (var at = 1; at <= tail.length; at++) {
    if (whole[whole.length - at] != tail[tail.length - at]) {
      return false;
    }
  }
  return true;
}

/// [word] without a pair of quotes around the whole of it.
///
/// `-j "2"` is an ordinary thing to write, and `2` is what the child sees. A
/// word that is only partly quoted is left as written, and is then whatever
/// the parser makes of it.
String _unquoted(String word) {
  if (word.length >= 2 &&
      (word.startsWith('"') || word.startsWith("'")) &&
      word.endsWith(word[0])) {
    return word.substring(1, word.length - 1);
  }
  return word;
}

/// What [arguments] make of themselves, read by the command line's own parser.
_Reading _readWords(List<String> arguments) {
  final request = parseArguments(
    arguments,
    // The number is discarded — only whether it PARSES is being asked — and a
    // check that read this machine's width would vouch differently for one
    // workflow on two runners.
    processors: () => 1,
  );
  return switch (request) {
    // Read as the gate it names, so every question asked of a gate step is
    // asked of it too — and then it is not the gate running.
    RunTask(:final task, arguments: [], :final only) => _Gate(
      task,
      only.keys.toList(),
    ),
    // A gate set has no body, so the arguments reach nothing and the step
    // exits 2. The command line does not refuse this — only the file can say
    // whether the name has a body — so the sentence is written here.
    // Whether the arguments reach anything depends on what the name IS, and
    // this function does not have the file. Carried up to `judge`, which
    // does: a task with a body takes arguments, and calling that "a gate set
    // gathers tasks" was a refusal a correct step could not get out of.
    RunTask(:final task) => _GateWithArguments(task),
    ShowUsage(problem: final problem?) => _Refused(problem),
    // The one mode that reads as a run and is not one: `--dry-run ci-analyze`
    // in a job called `ci-analyze` is the shape a step takes when somebody was
    // debugging and left the flag in. Its siblings are inspection, and a job
    // that reports on a gate set never claimed to run it.
    DryRunTask(:final task) => _Names('--dry-run', task),
    ShowUsage() => const _Question('--help'),
    ListTasks() => const _Question('--list'),
    GateMembers() => const _Question('--gate-members'),
    WhyTask() => const _Question('--why'),
    ShowGraph() => const _Question('--graph'),
    Validate() => const _Question('--validate'),
    CheckCi() => const _Question('--check-ci'),
    ShowVersion() => const _Question('--version'),
    ListNames() => const _Question('--names'),
    ShowCompletion() => const _Question('--completion'),
    EmitSchema() => const _Question('--emit-schema'),
    CheckSchema() => const _Question('--check-schema'),
  };
}

// ── reading the workflow ────────────────────────────────────────────────────

Iterable<CiStep> _steps(File workflow, String name, String root) sync* {
  final source = withoutByteOrderMark(_source(workflow, name));
  final document = _document(source, name);
  if (document is! YamlMap || document['jobs'] is! YamlMap) {
    return;
  }
  final lines = source.split('\n');
  for (final entry in (document['jobs'] as YamlMap).entries) {
    final job = entry.value;
    if (job is! YamlMap || job['steps'] is! YamlList) {
      continue;
    }
    for (final step in job['steps'] as YamlList) {
      if (step is! YamlMap) {
        continue;
      }
      final run = _entry(step, 'run');
      if (run == null || run.value.value is! String) {
        continue;
      }
      final condition = step.nodes['if'];
      // GitHub's order: the step's own key, else the job's default, else the
      // workflow's. Reading only the step's let a job-level default move
      // every step into a package with its own file, unseen.
      final own = step.nodes['working-directory'];
      final fromJob = own == null ? _runDefault(job) : null;
      final fromWorkflow = own == null && fromJob == null
          ? _runDefault(document)
          : null;
      final where = own ?? fromJob ?? fromWorkflow;
      final movedBy = fromJob != null
          ? "its job's `defaults: run:`"
          : fromWorkflow != null
          ? "the workflow's `defaults: run:`"
          : null;
      final onTheJob = _mayBeTrue(job.nodes['continue-on-error']);
      final soft = onTheJob ?? _mayBeTrue(step.nodes['continue-on-error']);
      yield CiStep(
        name,
        '${entry.key}',
        _joined((run.value.value as String).trim()),
        exemption: _exemptionOn(lines, run.key, run.value),
        condition: condition == null ? null : '${condition.value}',
        readsAnotherFile: _anotherFile(root, where),
        movedBy: movedBy,
        directory: _directoryOf(where),
        // Either place says it: GitHub applies a job's to every step.
        cannotFail: soft != null,
        jobCannotFail: onTheJob != null,
        continueOnError: soft ?? 'true',
      );
    }
  }
}

/// `defaults: run: working-directory:` on a job or a workflow, or null.
YamlNode? _runDefault(YamlMap owner) {
  final defaults = owner['defaults'];
  if (defaults is! YamlMap) {
    return null;
  }
  final run = defaults['run'];
  return run is YamlMap ? run.nodes['working-directory'] : null;
}

/// [where], when a `working-directory:` of that name holds its own task file,
/// or when it is an expression and nothing here can say which file it holds.
///
/// `.` and `./` are the root written out and move nothing. A directory that is
/// not there, or one outside the repository, is not this checker's to refuse —
/// the workflow is GitHub's file — so it is read as moving nowhere and the
/// step is judged on its command line alone.
String? _anotherFile(String root, YamlNode? where) {
  if (where == null) {
    return null;
  }
  final written = '${where.value}'.trim().replaceAll(r'\', '/');
  if (written.isEmpty || written == '.' || written == './') {
    return null;
  }
  if (isExpression(written)) {
    return written;
  }
  if (leavesRoot(written)) {
    return null;
  }
  var directory = underRoot(root, written);
  while (p.isWithin(root, directory)) {
    if (File(p.join(directory, xtaskFileName)).existsSync()) {
      return written;
    }
    directory = p.dirname(directory);
  }
  return null;
}

/// [where] as a path from the root with `/`, where it is one written out
/// inside the root and not the root itself; null otherwise.
String? _directoryOf(YamlNode? where) {
  if (where == null) {
    return null;
  }
  final written = '${where.value}'.trim().replaceAll(r'\', '/');
  if (written.isEmpty || isExpression(written) || leavesRoot(written)) {
    return null;
  }
  final normal = p.posix.normalize(written);
  return normal == '.' ? null : normal;
}

/// [node] as written when it is `true` or may be, and null when it is not.
///
/// A `${{ … }}` expression is not read: it is not this checker's language.
/// Reading it as false credited `continue-on-error: ${{ matrix.experimental }}`
/// as enforcing — the guess, in the direction that passes, that the rest of
/// this file refuses to make.
String? _mayBeTrue(YamlNode? node) {
  final value = node?.value;
  if (value == true) {
    return 'true';
  }
  return value is String && isExpression(value) ? value.trim() : null;
}

/// Whether [written] holds a `${{ … }}` expression, which this checker does
/// not evaluate — in a `run:` line, a directory or a flag alike.
bool isExpression(String written) => written.contains(r'${{');

/// The key node and the value node of [key] in [map], or null.
///
/// The key's node is wanted for its span: the line the key is written on is
/// where the exemption marker is looked for, and it is not the line a block
/// scalar's value begins on.
({YamlNode key, YamlNode value})? _entry(YamlMap map, String key) {
  for (final entry in map.nodes.entries) {
    final written = entry.key;
    if (written is YamlNode && written.value == key) {
      return (key: written, value: entry.value);
    }
  }
  return null;
}

String _source(File workflow, String name) {
  try {
    return workflow.readAsStringSync();
  } on FileSystemException catch (problem) {
    // A file that is not UTF-8 and a file this process may not open both
    // arrive here, and both are a sentence rather than a stack trace.
    throw XtaskFormatException(
      '$name: ${problem.osError?.message ?? problem.message}',
    );
  }
}

YamlNode _document(String source, String name) {
  try {
    return loadYamlNode(withoutByteOrderMark(source));
  } on YamlException catch (e) {
    throw XtaskFormatException('$name: ${e.message}');
  }
}

/// [command] with a shell's line continuations joined.
///
/// A `\` at the end of a line means the next one is the same command, and a
/// long command line in a `run: |` block is written exactly that way. This
/// is the one thing read into a script, because without it a one-line
/// invocation wrapped for width is a two-line script.
String _joined(String command) =>
    command.replaceAll(RegExp(r'\\\r?\n[ \t]*'), ' ');

/// The reason written after [exemptionMarker] on the line [key] is written
/// on, or null when there is none.
///
/// Read out of the source, because the parse does not keep comments. The
/// marker counts only where YAML has finished reading the value: after the
/// value's span, or on the `|` line of a block scalar, where the block has not
/// begun. A marker inside a quoted string is what the step prints, not what
/// the step claims.
String? _exemptionOn(List<String> lines, YamlNode key, YamlNode value) {
  final line = key.span.start.line;
  if (line >= lines.length) {
    return null;
  }
  final text = lines[line];
  final at = text.indexOf(exemptionMarker);
  if (at == -1) {
    return null;
  }
  final offset = key.span.start.offset - key.span.start.column + at;
  final block =
      value is YamlScalar &&
      (value.style == ScalarStyle.LITERAL || value.style == ScalarStyle.FOLDED);
  final afterTheValue = offset >= value.span.end.offset;
  final onTheIndicator = block && line == value.span.start.line;
  if (!afterTheValue && !onTheIndicator) {
    return null;
  }
  return _reasonAfter(text.substring(at + exemptionMarker.length));
}

/// What somebody wrote after the marker, as the report should print it.
///
/// The dash or colon between the marker and the reason is punctuation, and the
/// report supplies its own.
String _reasonAfter(String written) =>
    written.replaceFirst(RegExp(r'^[\s—–:,-]+'), '').trim();
