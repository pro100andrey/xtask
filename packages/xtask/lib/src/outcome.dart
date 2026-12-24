/// What became of a run's tasks: why one did not run, and the row the summary
/// and `--report` are both written from.
library;

import 'model.dart';

/// Why a task in the plan did not run.
///
/// **A value, not a string.** One template — `skipped $name (needs $blocker)`
/// — is a true sentence for one of these reasons and a false one for the
/// rest: a task stopped because something *else* failed does not need
/// anything. A reason that carries its own sentence cannot be put into the
/// wrong one.
sealed class Skipped {
  const Skipped();

  /// What the summary says after the task's name.
  String get sentence;
}

/// Something it needs failed, or was itself skipped.
final class NeedsStopped extends Skipped {
  const NeedsStopped(this.name);

  final String name;

  @override
  String get sentence => 'needs `$name`, which did not pass';
}

/// It is the continuation of a task that did not succeed.
///
/// Separate from [NeedsStopped] because `then:` is not `needs:`: a publish that
/// failed is not something the announcement *required*, it is something the
/// announcement was to follow, and saying the first would misdescribe the file.
final class FollowsStopped extends Skipped {
  const FollowsStopped(this.name);

  final String name;

  @override
  String get sentence => 'follows `$name`, which did not pass';
}

/// Something else failed and this run is not keeping going.
final class RunStopped extends Skipped {
  const RunStopped();

  @override
  String get sentence => 'the run stopped at an earlier failure';
}

/// The run was refused before any task in it began, and this one was not
/// the reason.
///
/// Apart from [RunStopped]: nothing ran and nothing failed — a task whose
/// `unchanged:` set could not be read refused the whole run up front — and
/// a reader told of "an earlier failure" looks for a task that ran first and
/// broke, which is not there.
final class RunRefused extends Skipped {
  const RunRefused();

  @override
  String get sentence => 'the run was refused before it began';
}

/// It began, and the run gave up before all of its members had.
///
/// A member that has not started is what has not started, so a failure
/// elsewhere stops it — and the task then reads, from its own section, as
/// though every member ran. This is the line that says otherwise.
final class PartlyRun extends Skipped {
  const PartlyRun({required this.attempted, required this.members});

  final int attempted;
  final int members;

  @override
  String get sentence =>
      'stopped after $attempted of $members members, at an earlier failure';
}

/// Nothing that could have started it ever finished.
///
/// **A guard against a plan that is not in order, not a case that happens.**
/// `planRun` emits every requirement before the task that needs it, so by the
/// time the walk reaches a step its needs have all been taken off the queue —
/// this cannot fire. It exists because the alternative to noticing is
/// spinning: a walk with nothing running and nothing startable would loop
/// forever, and a hang is the one failure with nothing to read afterwards.
final class NeverStartable extends Skipped {
  const NeverStartable();

  @override
  String get sentence => 'nothing that would let it start ever finished';
}

/// It was running when an earlier failure answered the run, and it was
/// `interruptible:`, so it was stopped part-way.
///
/// The task's own section already says it was stopped; its row in the
/// summary says it again, because the row is also the task's time, and a
/// tree missing one task reads as a run that did not have it. A program
/// reading the report has only this.
final class Interrupted extends Skipped {
  const Interrupted();

  @override
  String get sentence =>
      'stopped part-way: an earlier failure had already answered the run';
}

/// The process received a signal, and the run stopped there: before this task
/// began, or part-way through it.
///
/// Apart from [RunStopped], [PartlyRun] and [Interrupted], whose sentences
/// all say "an earlier failure": a run stopped by a Ctrl-C may have had no
/// failure at all, and a reader told to look for one looks for something that
/// is not there.
final class Signalled extends Skipped {
  const Signalled(this.signal, {required this.began});

  /// The signal's name — `SIGINT`.
  final String signal;

  /// Whether the task had begun.
  final bool began;

  @override
  String get sentence => began
      ? 'stopped part-way: the run received $signal'
      : 'the run received $signal before it began';
}

/// The run has not got to its end — what a report written during the run
/// says of a task, and what it still says when the run is cut off there.
///
/// Never in the summary, which is written once the run has ended and so
/// never meets a task that has not.
final class CutOff extends Skipped {
  const CutOff({required this.began});

  /// Whether the task was running, rather than not yet begun.
  final bool began;

  @override
  String get sentence => began
      ? 'the run ended while it was running'
      : 'the run ended before it began';
}

/// It is for other operating systems than this one — its `platforms:`.
///
/// **The one reason that is not about something going wrong.** Every other
/// [Skipped] says the run did not get to the task; this one says the file
/// decided it has no business here, which is why what needs it, or follows it
/// by `then:`, goes on as though it had passed (see `admits`). Reported all
/// the same, in the summary and the report: a task that did not run on this
/// machine and said nothing would read as one that did.
final class OffPlatform extends Skipped {
  const OffPlatform(this.platforms);

  /// The task's `platforms:`, as written.
  final List<OperatingSystem> platforms;

  /// `linux only`, `linux and macos only`: what the task is for, which is the
  /// part a reader acts on — the machine they are on, they know.
  @override
  String get sentence => '${platforms.map((os) => os.name).join(' and ')} only';
}

/// Which [Result] a task that did not run to its end is reported as.
///
/// Written out case by case, so that the next reason a task does not run is
/// a decision about which of the two it is rather than a default.
Result resultOf(Skipped why) => switch (why) {
  NeedsStopped() || FollowsStopped() || OffPlatform() => Result.skipped,
  RunStopped() ||
  RunRefused() ||
  PartlyRun() ||
  NeverStartable() ||
  Interrupted() ||
  Signalled() ||
  CutOff() => Result.notRun,
};

/// What became of one task, or one member of an `each:`.
///
/// **Four, because a reader acts on four.** Passed and failed are the run's
/// verdict; the other two are both "did not run" and are told apart because
/// they are fixed in different places: a task skipped is waiting on one that
/// failed, and fixing that one runs it — or is for another platform, which
/// nothing on this machine fixes, and its `why` says which — while a task not
/// run was stopped by the run ending — a failure elsewhere, or the run cut
/// off — and says nothing about anything it needs.
enum Result {
  /// It ran to its end and passed.
  passed('passed'),

  /// It ran and failed — its body, its `unchanged:` set, or a refusal at its
  /// start such as a missing tool.
  failed('failed'),

  /// It never started: what it needs, or the task whose `then:` it follows,
  /// did not pass — or its `platforms:` do not include this machine.
  skipped('skipped'),

  /// It did not run, or did not run to its end, because the run stopped first.
  notRun('not-run');

  const Result(this.written);

  /// How the report writes it. `not-run` rather than the Dart name, because
  /// the report is read by programs in other languages, and by people.
  final String written;
}

/// One task, or one member of an `each:`, as the report says it ended.
final class Ended {
  const Ended(
    this.name,
    this.result, {
    this.took,
    this.code,
    this.why,
    this.members = const [],
    this.narrowed,
  });

  /// The task's name, or the member's.
  final String name;

  final Result result;

  /// How long it ran. Null where it never started — and for a member where
  /// it was the only one, whose time is its task's.
  final Duration? took;

  /// The code it failed with, from the exit code table: a `run:` body that
  /// failed is 1 whatever its program exited with, which [why] says, and a
  /// continuation is its own failure's code although the run answers 4.
  final int? code;

  /// What the run said about it, where it did not pass: the failure as it was
  /// printed, or why it did not run.
  final String? why;

  /// For an `each:` task, every member in the set's order.
  final List<Ended> members;

  /// What `--only` left of the set this task expanded — null where it was not
  /// narrowed, or not expanded yet, and for a member.
  final ({int kept, int of})? narrowed;
}

/// What a run has come to so far: each task of its plan in order, and how
/// long it has been going.
typedef RunSoFar = ({List<Ended> tasks, Duration took});
