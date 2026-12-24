/// Refusals about a name somebody wrote: what it is, and which one they
/// probably meant.
library;

import 'package:source_span/source_span.dart';

import 'errors.dart';
import 'model.dart';

/// The refusal for a name the file gives to a gate set and to a task.
///
/// **One sentence, because a person types one name.** The planner, the
/// validator and the command line all refuse this, and three wordings of one
/// fact is how one of them comes to be wrong — "`check` is a gate set, not a
/// task" is false about a file that declares both.
XtaskFormatException bothAGateSetAndATask(String name, SourceSpan? span) =>
    XtaskFormatException(
      '`$name` is both a gate set and a task, and a person types one name. '
      'Rename one of them: a gate set is run by being named, so there is '
      'nothing left for a task of the same name to be',
      span,
    );

/// Refuses [name] unless it is a task `--why` can answer about.
///
/// **The same table the planner walks, asked from the other side.** The
/// command line asked `gates.containsKey` first and had no arm for a name that
/// is both, so a colliding name was reported as a gate set and not a task —
/// about a file where it is also a task, and where every other mode says so.
void refuseUnlessATask(XtaskFile file, String name) {
  final isGate = file.gates.containsKey(name);
  final isTask = file.tasks.containsKey(name);
  if (isGate && isTask) {
    throw bothAGateSetAndATask(name, file.gates[name]);
  }
  if (isGate) {
    // Answerable, but not this question. What puts a gate set in a plan is
    // that somebody typed it; what is IN it is `--gate-members`.
    throw XtaskFormatException(
      '`$name` is a gate set, not a task — a run reaches it because somebody '
      'typed it. For what it runs, `--gate-members $name`',
      file.gates[name],
    );
  }
  if (!isTask) {
    throw XtaskFormatException(
      'there is no task called `$name`'
      '${unknownNameHint(name, file.tasks.keys)}',
    );
  }
}

/// What follows "there is no task called `[name]`": the names in [known] it
/// is probably a misspelling of, or [otherwise].
///
/// **A typo is the likeliest reason a name is unknown**, and `chek` is one
/// letter from `check`; the sentence that leaves the reader to find that
/// out from `--list` is the longer road to the same place. Near means the
/// name is a prefix of it, or it is at most a third of what was typed away
/// — rounded down, and never more than two: `test` is two letters from
/// `rust`, and suggesting it suggests nothing.
///
/// Every lookup of a name somebody typed answers through this, so a gate
/// set, a task and a set are not three different kinds of unknown.
String unknownNameHint(
  String name,
  Iterable<String> known, {
  String otherwise = ' — `xtask --list` shows what there is',
}) {
  final limit = (name.length ~/ 3).clamp(0, 2);
  final near = [
    for (final candidate in known)
      if (candidate.startsWith(name) && name.length > 1)
        (candidate, 0)
      else if (_edits(name, candidate) case final edits
          when edits > 0 && edits <= limit)
        (candidate, edits),
  ]..sort((a, b) => a.$2 != b.$2 ? a.$2 - b.$2 : a.$1.compareTo(b.$1));
  if (near.isEmpty) {
    return otherwise;
  }
  final named = near.take(3).map((n) => '`${n.$1}`').join(' or ');
  return ' — did you mean $named?';
}

/// How many single-character insertions, deletions, substitutions and
/// swaps of two neighbours turn [a] into [b].
int _edits(String a, String b) {
  // The first row and column are that many insertions, or deletions.
  final rows = List.generate(
    a.length + 1,
    (i) => List.generate(b.length + 1, (j) => i == 0 ? j : (j == 0 ? i : 0)),
  );
  for (var i = 1; i <= a.length; i++) {
    for (var j = 1; j <= b.length; j++) {
      final cost = a[i - 1] == b[j - 1] ? 0 : 1;
      var best = [
        rows[i - 1][j] + 1,
        rows[i][j - 1] + 1,
        rows[i - 1][j - 1] + cost,
      ].reduce((x, y) => x < y ? x : y);
      if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1]) {
        best = best < rows[i - 2][j - 2] + 1 ? best : rows[i - 2][j - 2] + 1;
      }
      rows[i][j] = best;
    }
  }
  return rows[a.length][b.length];
}

/// [gate], if the file declares it.
///
/// A gate set that is not declared is a typo, and the answer to a typo must
/// not be an empty list: `--gate-members ci-analize` printing nothing reads as
/// "that job checks nothing", which is the failure this whole tool is about.
/// Whether a DECLARED gate has members is `--validate`'s question, not
/// this one's.
String declaredGate(XtaskFile file, String gate) {
  final known = file.gates.keys.toSet();
  if (known.contains(gate)) {
    return gate;
  }
  throw XtaskFormatException(
    'there is no gate set called `$gate`'
    '${unknownNameHint(gate, known, otherwise: theFileHas(known))}',
  );
}

/// What follows an unknown name when nothing is near it: every name there
/// is, where the list is short enough to be the answer.
String theFileHas(Iterable<String> known) => known.isEmpty
    ? ''
    : ' — this file has '
          '${(known.toList()..sort()).map((n) => '`$n`').join(', ')}';

/// Why `do: [verb]` on task [task] is refused.
///
/// **Here rather than at either caller, for `boundary.dart`'s reason.** The
/// resolver refuses this when a run reaches the task and `--validate` refuses
/// it when the file is read, and the two had a sentence each — one of which
/// had learnt to list the known verbs while the other had learnt to say what a
/// verb IS. Each knew something the other did not, which is drift already
/// under way.
String unknownVerb({
  required String task,
  required String verb,
  required Set<String> known,
}) =>
    'task `$task` names the verb `$verb`, which this project has not '
    'registered. The engine ships no project verbs: a verb is a Dart function '
    'the project hands to `runXtask`'
    '${known.isEmpty ? '' : ' — known: '
              '${(known.toList()..sort()).join(', ')}'}';
