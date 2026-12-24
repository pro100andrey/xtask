/// What a run says about itself: before it, on a signal, and the summary.
library;

import '../outcome.dart';
import '../style.dart';

/// What the run came to: one row per task in plan order — its status, how
/// long it took, and why where it did not pass — with the members of an
/// `each:` under it and the total last.
///
/// **Printed after the last task and outside every section**, which is the
/// whole design of it: a CI job runs one invocation, so the job's own
/// duration is the duration of everything and "which task took four minutes"
/// has no answer anywhere else. Beside the task is the wrong place, because a
/// line inside a `::group::` is folded away with it, and the moment somebody
/// wants a duration is exactly the moment they have expanded nothing. Last,
/// too, because it is the part somebody has to act on and the terminal
/// scrolls.
///
/// **Rendered from [Ended], what `--report` writes, and nothing else.** The
/// status a row shows is the report's [Result]; a second reckoning of which
/// tasks failed, here, is a summary that can disagree with the report about
/// the same run.
///
/// **Every task, a lone failure too.** It used to be left out — it had
/// printed itself where it happened — but that was a rule about a heading
/// over a list of failures. A row is also the task's time, printed for it
/// anyway, and a tree with every task but the red one in it reads as a run
/// with nothing red. A skipped task is the reason the rows exist at all: it
/// prints nothing of its own, and this is the only place it is ever named.
///
/// [narrowed] is what `--only` left of each narrowed task's set, which no
/// [Ended] carries; [concurrent] is whether two units could have run at once.
///
/// **Drawn in [style], and coloured only by what the row already says**: the
/// mark by its result, the code a task failed with in red, the times and the
/// reasons faint. The name is left as it is, because it is what a reader
/// copies into the next command.
List<String> summary(
  RunSoFar run, {
  required bool concurrent,
  Map<String, ({int kept, int of})> narrowed = const {},
  Style style = Style.plain,
}) {
  if (run.tasks.isEmpty) {
    return const [];
  }

  /// The members [ended] has a row for each of — none where there is one,
  /// which is the task said twice.
  List<Ended> listed(Ended ended) =>
      ended.members.length > 1 ? ended.members : const [];

  /// The members that began: each of those has a time, and only those.
  Iterable<Ended> began(Ended ended) =>
      listed(ended).where((member) => member.took != null);

  /// How much work [ended] was, which is not how long it took when its
  /// members ran together.
  ///
  /// A fanned-out task's row is how long you waited: four members of a second
  /// each at `-j 4` is a one-second row and four seconds of work. Summing the
  /// rows would report a run that gained nothing from `-j`. Where fewer than
  /// two members began, the row IS the work.
  Duration workOf(Ended ended) {
    final timed = began(ended);
    return timed.length < 2
        ? ended.took!
        : timed.map((member) => member.took!).reduce((a, b) => a + b);
  }

  /// What a fanned-out task's members added up to, and how much of its set
  /// that was.
  ///
  /// **The work only where the members could run together.** Over forty
  /// packages at four at a time, how much work there was is the half of the
  /// answer the row does not give, and without it a run that halved its wall
  /// clock looks exactly like one that had less to do. One after another the
  /// work is the row, give or take the gaps, and `0.8s  0.8s over 2 members`
  /// was one number printed twice.
  ///
  /// **How much of the set, wherever `--only` narrowed it**: two packages of
  /// seventeen is not the gate, and a summary reading as though it were is
  /// the green nobody checked.
  String note(Ended ended) {
    final part = narrowed[ended.name];
    final of = part == null ? '' : ' of ${part.of}';
    final timed = began(ended).length;
    if (concurrent && timed > 1) {
      return '${asTime(workOf(ended))} over $timed$of members';
    }
    // How many RAN, where that is known: `--only` keeping five and the first
    // failing is one of seventeen, not five. Without `each:` the kept members
    // went to one invocation, and all of them reached it.
    return part == null ? '' : '${timed > 0 ? timed : part.kept}$of members';
  }

  /// Why [ended] did not pass, as its row says it: the code it failed with,
  /// or the sentence for why it did not run.
  ///
  /// A task's code is left to the member that failed with it, where that
  /// member has a row of its own: one red member under a red task is one
  /// failure, and two `exit 1`s read as two.
  String reason(Ended ended) => switch (ended.result) {
    Result.passed => '',
    Result.failed when listed(ended).any((m) => m.result == Result.failed) =>
      '',
    Result.failed => 'exit ${ended.code}',
    Result.skipped || Result.notRun => ended.why ?? '',
  };

  // **Where a name begins**: past the widest mark and its space. A member's
  // mark and the total are drawn there, under the name, so a member reads as
  // part of its task whatever the marks are — one character or `FAIL`.
  final marks = style.glyphs.markWidth;
  final under = ' ' * (marks + 1);

  final rows = <_Row>[];
  void add(Ended ended, {required String indent, String note = ''}) {
    final why = reason(ended);
    rows.add((
      indent: indent,
      mark: _mark(ended, style.glyphs),
      name: ended.name,
      time: ended.took == null ? null : asTime(ended.took!),
      detail: [
        if (note.isNotEmpty) (note, Tint.faint),
        if (why.isNotEmpty)
          (why, ended.result == Result.failed ? Tint.failed : Tint.faint),
      ],
    ));
  }

  for (final ended in run.tasks) {
    add(ended, indent: '', note: note(ended));
    for (final member in listed(ended)) {
      add(member, indent: under);
    }
  }

  final timed = [
    for (final ended in run.tasks)
      if (ended.took != null) ended,
  ];
  // A total under one number is that number written twice, so a run with
  // one timed task gets none.
  if (timed.length > 1) {
    rows.add((
      indent: under,
      mark: null,
      name: 'total',
      time: asTime(timed.map(workOf).reduce((a, b) => a + b)),
      detail: const [],
    ));
  }

  // One column for every name, the members' and the total's with them, so
  // each time sits under the one above it whatever depth it is at. Each
  // row's first column is measured once, and that one number is both what
  // the column is the widest of and what the row is padded from.
  final labels = [
    for (final row in rows)
      row.indent.length + (row.mark == null ? 0 : marks + 1) + row.name.length,
  ];
  final width = labels.fold(0, (a, b) => a > b ? a : b);
  final column = widest(rows.map((row) => row.time ?? ''));
  // **Two numbers, and only where they differ**, after the total's own.
  // Sequentially the sum of the tasks IS how long the run took. Run together
  // they are different questions — how much work there was, and how long you
  // waited — and printing only the first would report three minutes for a
  // run that took one. Only ever on the last row, which is then the total.
  final sum = timed.length > 1 && concurrent
      ? ' spent, ${asTime(run.took)} taken'
      : '';
  return [
    '',
    for (final (at, row) in rows.indexed)
      render([
        (row.indent, null),
        // The one place a mark is padded: painted as itself, so no colour is
        // drawn around the spaces after a short one.
        if (row.mark case (final mark, final tint)) ...[
          (mark, tint),
          (' ' * (marks - mark.length + 1), null),
        ],
        (row.name, null),
        (' ' * (width - labels[at]), null),
        // No column at all where nothing has a time — a run of tasks that
        // are all for other platforms — rather than a gap with nothing in it.
        if (column > 0) ...[
          ('  '.padRight(2 + column - (row.time ?? '').length), null),
          (row.time ?? '', Tint.faint),
        ],
        if (at == rows.length - 1) (sum, Tint.faint),
        for (final (text, tint) in row.detail) ...[('  ', null), (text, tint)],
      ], style),
  ];
}

/// One row of the summary, in the parts it is drawn in.
typedef _Row = ({
  String indent,
  (String, Tint)? mark,
  String name,
  String? time,
  List<(String, Tint)> detail,
});

/// The mark a row begins with: the report's [Result], and for `not-run`
/// whether it began.
///
/// **Two marks for one result, from what the result already carries.** A
/// task that began and was stopped has a time and may have left work half
/// done; one never begun has neither, and the two are read differently by
/// whoever looks for what to rerun. Whether it began is whether it has a
/// time — nothing new is reckoned to tell them apart.
///
/// The tint goes with it: a task stopped part-way is yellow as a skipped one
/// is, since both are work still to do, and one never begun is faint, since
/// nothing about it happened.
(String, Tint) _mark(Ended ended, Glyphs glyphs) => switch (ended.result) {
  Result.passed => (glyphs.passed, Tint.passed),
  Result.failed => (glyphs.failed, Tint.failed),
  Result.skipped => (glyphs.skipped, Tint.warned),
  Result.notRun =>
    ended.took == null
        ? (glyphs.notBegun, Tint.faint)
        : (glyphs.stopped, Tint.warned),
};

/// What a run says the moment it receives [signal]: that it is stopping,
/// and why it has not stopped yet.
///
/// **Said at once, because the run does not end at once.** Each process is
/// asked to stop and given a moment to write what it has before it is made
/// to, and a verb is Dart nothing outside it can stop — so the run can go on
/// for seconds after a Ctrl-C, and silence through them reads as a Ctrl-C
/// that did nothing.
String stopping(String signal) =>
    'xtask: received $signal — stopping what is running and starting nothing '
    'more';

/// What a parallel run is about to do, before it goes quiet.
///
/// A parallel run collects each task's output and prints it whole when that
/// task ends, so the first thing a long one does is nothing at all. This says
/// the silence is expected.
///
/// One line, no spinner and no carriage returns: it is read as often from a CI
/// log as from a terminal, and a log is a file. What it has to answer is "is
/// it stuck", and the answer is the count and the width.
List<String> starting(int tasks, int concurrency) {
  // Built here rather than inside the list: two string parts side by side in
  // a list literal read as a missing comma, and the lint that says so is
  // right about every other case.
  //
  // **One task is not one thing to wait for.** A fanned-out task is as many
  // as it has members, and "running 1 task" beside a four-way budget reads as
  // an announcement about nothing, followed by a silence with no reason given.
  final line = tasks == 1
      ? 'running up to $concurrency at once — output arrives as each ends'
      : 'running $tasks tasks, up to $concurrency at once — '
            "each task's output arrives when that task ends";
  return [line, ''];
}

/// A duration a person reads, not one a machine parses.
String asTime(Duration took) {
  if (took.inMinutes < 1) {
    return '${(took.inMilliseconds / 1000).toStringAsFixed(1)}s';
  }
  final seconds = (took.inSeconds % 60).toString().padLeft(2, '0');
  return '${took.inMinutes}m ${seconds}s';
}
