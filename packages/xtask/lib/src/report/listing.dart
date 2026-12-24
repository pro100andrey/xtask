/// What is said about a file without running it: `--list` and `--validate`.
library;

import '../model.dart';
import '../outcome.dart';
import '../style.dart';

/// `--list`: every task with what it is for, in one column.
///
/// A task for another OS than [host] says so after its description, with
/// the summary's mark and sentence for it — `⊘ linux only` — so that the
/// list a person reads before a run says what that run will skip here.
/// Drawn in [style]: the mark yellow, as the summary draws it.
List<String> listing(
  Iterable<Task> tasks, {
  OperatingSystem? host,
  Style style = Style.plain,
}) {
  final width = widest(tasks.map((task) => task.name));
  return [for (final task in tasks) _listed(task, width, host, style)];
}

/// [task]'s `--list` row, its name padded to [width]: its description, and
/// after it, where [host] is not an OS it is for, what the summary says of
/// it then.
String _listed(Task task, int width, OperatingSystem? host, Style style) {
  final row = '${task.name.padRight(width)}  ${task.desc}';
  if (host == null || task.isFor(host)) {
    return row;
  }
  final skipped =
      '${style.glyphs.skipped} ${OffPlatform(task.platforms).sentence}';
  return '$row  ${style.paint(skipped, Tint.warned)}';
}

/// `--list` over a whole file: the tasks grouped under the gate sets that run
/// them, in the order the file declares.
///
/// A task in two sets appears under both, which is what it is. `ungated` is
/// complete only because the declaration says what all the gates are, so a
/// task under it is one nothing runs rather than one this report did not think
/// of — which is what a gate set existing by being mentioned could not
/// promise.
///
/// A task for another OS than [host] is marked as [listing] marks it.
List<String> grouping(
  XtaskFile file, {
  OperatingSystem? host,
  Style style = Style.plain,
}) {
  if (file.gates.isEmpty) {
    // Nothing to group by. A single heading over the whole file would be a
    // grouping the file does not have.
    return listing(file.tasks.values, host: host, style: style);
  }

  final width = widest(file.tasks.keys);
  String row(Task task) => '  ${_listed(task, width, host, style)}';

  final groups = <List<String>>[
    for (final gate in file.gates.keys)
      [
        'gate $gate',
        for (final task in file.tasks.values)
          if (task.gate.contains(gate)) row(task),
      ],
    [
      'ungated',
      // **Every task no DECLARED gate set runs**, not only the ones that
      // claim no gate. A task whose `gate:` is misspelled belongs to no
      // declared set, and matching neither bucket made it vanish from the
      // listing entirely — one transposed letter turning this report into a
      // lie by omission, which is the failure grouping was added to prevent.
      // `--validate` is what names the misspelling; this only has to be
      // complete.
      for (final task in file.tasks.values)
        if (!task.gate.any(file.gates.containsKey)) row(task),
    ],
  ]..removeWhere((group) => group.length == 1);

  return [
    for (final (at, group) in groups.indexed) ...[
      if (at > 0) '',
      ...group,
    ],
  ];
}

/// `--validate`, when there is nothing to say.
///
/// Not silence. Silence is what a gate that never ran also prints, and naming
/// the file proves it read the one somebody meant.
String validated(String path, int tasks, int gates, int sets) => [
  '$path: ${_count(tasks, 'task')}',
  // Named only when there are any: a file with no gate sets is a legitimate
  // file, and "0 gate sets" reads as something missing.
  if (gates > 0) _count(gates, 'gate set'),
  _count(sets, 'set'),
  'nothing wrong',
].join(', ');

String _count(int n, String noun) => '$n $noun${n == 1 ? '' : 's'}';
