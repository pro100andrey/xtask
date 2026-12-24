/// `--why` and `--graph`: what reaches a task, and what a task reaches.
library;

import '../gates.dart';
import '../graph.dart';
import '../model.dart';
import '../outcome.dart';
import '../style.dart';

/// `--why`: every entry point that reaches [task], and the route to it.
///
/// A route that is empty means the entry point IS the task. A [routes] with no
/// entries means nothing reaches it — not an error, and the answer worth
/// having: a task no run includes looks from the outside exactly like one that
/// is checked.
List<String> why(String task, Map<String, List<PlanEdge>> routes) {
  if (routes.isEmpty) {
    return ['nothing reaches `$task` — no run includes it'];
  }
  return [
    for (final MapEntry(key: entry, value: route) in routes.entries) ...[
      entry,
      if (route.isEmpty)
        '  nothing else names it: `$task` is where a run starts',
      for (final edge in route) '  $edge',
    ],
  ];
}

/// What an `each:` task fans out over, as `--graph` draws it.
///
/// **Handed in, not found here.** A glob set's members are on disk and this
/// module reads nothing; the command line expands the set the way a run
/// would and says what it came to.
sealed class Fan {
  const Fan();
}

/// The members the set has now.
final class Members extends Fan {
  const Members(this.members);

  final List<String> members;
}

/// A `produced-by:` set that is empty because its task has not run.
///
/// **Not yet is not the same as none**, which is `--dry-run`'s rule and in
/// its words: a set another task makes is empty before that task runs, and a
/// picture that said "×0" would draw a working file as a broken one.
final class MembersNotYet extends Fan {
  const MembersNotYet(this.producer);

  /// The task its `produced-by:` names.
  final String producer;
}

/// A set that is empty, in a picture of the whole file.
///
/// **A row's detail, not the answer's refusal.** Bare `--graph` draws every
/// gate set and every task none of them reaches; refusing all of it for an
/// empty set that one task outside every gate set fans out over drew
/// nothing at all about the gates the person asked to see. The set is still
/// refused where the task is named, as a run of it would be.
final class NoMembers extends Fan {
  const NoMembers(this.set);

  /// The set's name.
  final String set;
}

/// How many members of an `each:` the tree names before it counts the rest.
///
/// **Three, and never "and 1 more".** The members share one line with the
/// task, so a set of forty is a count and not a list; three is enough to
/// see what kind of thing the set holds. A fourth is named rather than
/// counted, because "and 1 more" is no shorter than the name it stands for.
const graphMembersNamed = 3;

/// `--graph`: what [name] pulls in, drawn as a tree — its `needs:`, then
/// its `then:`, each under the task that names it, all the way down.
///
/// The opposite direction from [why], which starts at a task and looks up
/// for whoever pulls it in. This starts where a person types and looks down,
/// so the two answer "why is this here" and "what does this bring".
///
/// [name] is a gate set or a task the command line has already planned, so
/// a name nothing answers to never reaches this. Null draws every gate set
/// in the order `gates:` declares, then the tasks none of them reaches,
/// grouped as `--list` groups them.
///
/// **A task is drawn once**, and every later edge to it says `(see above)`
/// — cargo tree's `(*)` — because a shared need drawn again under each
/// task that needs it is a tree that grows with the square of the file and
/// reads as two runs of one task. The run, too, reaches it once. Across the
/// trees of one answer as well, since they are printed together.
///
/// `then:` is its own word and never a `needs`: one runs before and the
/// other after, which is the distinction `--why` keeps for the same reason.
///
/// A task for another OS than [host] is marked `⊘` with its `platforms:`,
/// the summary's mark and sentence for it; its set is not expanded, since
/// the run would not expand it here. Every other `each:` task is asked
/// [fanOf] for its members.
///
/// Drawn in [style]: its branches are its glyphs, and what is said beside a
/// task is coloured as the summary colours it — `⊘` yellow, the rest faint,
/// a name with no task red.
List<String> graph(
  XtaskFile file, {
  required OperatingSystem host,
  required Fan Function(Task task) fanOf,
  String? name,
  Style style = Style.plain,
}) {
  final glyphs = style.glyphs;
  final drawn = <String>{};

  /// [at] and everything below it, onto [rows]. [lead] begins its own line
  /// and [under] the lines of what it names.
  void draw(
    List<_Drawn> rows,
    String at, {
    required String lead,
    required String under,
    String edge = '',
  }) {
    // `then  announce` lines up with `needs build`: the edge is a column of
    // its own, so the names under one task start at one place.
    final label = '$lead${edge.isEmpty ? '' : '${edge.padRight(5)} '}$at';
    final task = file.tasks[at];
    if (task == null) {
      // A dangling name is `--validate`'s to report, and a named graph has
      // been planned first, so only the picture of a whole broken file
      // meets one. Drawn, because leaving it out draws a file that is fine.
      rows.add((label: label, detail: ('there is no such task', Tint.failed)));
      return;
    }
    if (!drawn.add(at)) {
      rows.add((label: label, detail: ('(see above)', Tint.faint)));
      return;
    }
    final (count, detail) = !task.isFor(host)
        ? (
            '',
            (
              '${glyphs.skipped} ${OffPlatform(task.platforms).sentence}',
              Tint.warned,
            ),
          )
        : task.each == null
        ? ('', ('', Tint.faint))
        : switch (fanOf(task)) {
            Members(:final members) => (
              ' ${glyphs.times}${members.length}',
              (_named(members), Tint.faint),
            ),
            MembersNotYet(:final producer) => (
              '',
              (
                'cannot be resolved yet ${glyphs.dash} task `$producer` makes '
                    'its members',
                Tint.faint,
              ),
            ),
            NoMembers(:final set) => ('', ('set `$set` is empty', Tint.failed)),
          };
    rows.add((label: '$label$count', detail: detail));
    final edges = [
      for (final need in task.needs) ('needs', need),
      for (final next in task.then) ('then', next),
    ];
    for (final (index, (kind, next)) in edges.indexed) {
      final last = index == edges.length - 1;
      draw(
        rows,
        next,
        lead: '$under${last ? glyphs.lastBranch : glyphs.branch}',
        under: '$under${last ? '   ' : glyphs.through}',
        edge: kind,
      );
    }
  }

  /// A tree whose first line is [heading] rather than a task, with
  /// [roots] under it and no edge word: a gate set runs its members, and
  /// nothing about that is a `needs:` or a `then:`.
  List<_Drawn> grouped(
    String heading,
    List<String> roots, {
    String empty = '',
  }) {
    final rows = <_Drawn>[
      (label: heading, detail: (roots.isEmpty ? empty : '', Tint.faint)),
    ];
    for (final (index, root) in roots.indexed) {
      final last = index == roots.length - 1;
      draw(
        rows,
        root,
        lead: last ? glyphs.lastBranch : glyphs.branch,
        under: last ? '   ' : glyphs.through,
      );
    }
    return rows;
  }

  List<_Drawn> gateTree(String gate) => grouped(
    'gate $gate',
    [for (final task in tasksInGate(file, gate)) task.name],
    // Only in the picture of the whole file: named, an empty gate set is
    // refused before this, as running it is.
    empty: 'no task is in it',
  );

  List<_Drawn> taskTree(String at) {
    final rows = <_Drawn>[];
    draw(rows, at, lead: '', under: '');
    return rows;
  }

  final List<List<_Drawn>> trees;
  if (name != null) {
    trees = [
      if (file.gates.containsKey(name)) gateTree(name) else taskTree(name),
    ];
  } else {
    trees = [for (final gate in file.gates.keys) gateTree(gate)];
    // What no gate set reached: the tasks nothing names first, so a shared
    // one is drawn under them rather than as a root of its own, then
    // whatever a ring left with no way in. A root's whole reach is counted
    // before the next is chosen, so nothing it pulls in becomes a root too.
    final reached = {...drawn};
    final roots = <String>[];
    for (final at in [...entryPoints(file), ...file.tasks.keys]) {
      if (_reach(file, at, reached)) {
        roots.add(at);
      }
    }
    trees.addAll(
      // With no gate sets there is nothing to group by, and one heading
      // over the whole file would be a grouping it does not have — as
      // `--list` has none there either.
      file.gates.isEmpty
          ? [for (final root in roots) taskTree(root)]
          : [if (roots.isNotEmpty) grouped('ungated', roots)],
    );
  }

  return [
    for (final (index, rows) in trees.indexed) ...[
      if (index > 0) '',
      ..._columns(rows, style),
    ],
  ];
}

/// Adds [from] and every task it reaches to [reached], answering whether
/// [from] was not in it already.
///
/// A stack of its own rather than recursion: a chain as deep as the planner
/// allows is a thousand frames, and this is only bookkeeping.
bool _reach(XtaskFile file, String from, Set<String> reached) {
  if (!reached.add(from)) {
    return false;
  }
  final pending = [from];
  while (pending.isNotEmpty) {
    final task = file.tasks[pending.removeLast()];
    for (final next in [...?task?.needs, ...?task?.then]) {
      if (file.tasks.containsKey(next) && reached.add(next)) {
        pending.add(next);
      }
    }
  }
  return true;
}

/// [members], as many as [graphMembersNamed] says and then a count.
String _named(List<String> members) {
  if (members.length <= graphMembersNamed + 1) {
    return members.join(', ');
  }
  return '${members.take(graphMembersNamed).join(', ')} and '
      '${members.length - graphMembersNamed} more';
}

/// One line of `--graph`: the tree and the task, and what is said beside it.
typedef _Drawn = ({String label, (String, Tint) detail});

/// [rows], each detail in one column past the widest label of its tree.
List<String> _columns(List<_Drawn> rows, Style style) {
  final width = widest(rows.map((row) => row.label));
  return [
    for (final row in rows)
      render([
        (row.label.padRight(width), null),
        if (row.detail.$1.isNotEmpty) ...[('  ', null), row.detail],
      ], style),
  ];
}
