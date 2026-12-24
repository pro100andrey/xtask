/// `unchanged:` — what a set's files held, and what became of it.
///
/// The question every freshness gate asks: generated code is committed, so
/// regenerating it must change nothing. Projects wrote it as a verb each — one
/// read the files before and after, one asked `git status`, one built the
/// check into the generator — and each covered a different part of it. This
/// is the part they share, asked by the engine: the files a set names, byte
/// for byte, before and after.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'errors.dart';
import 'exit_codes.dart';
import 'graph.dart';
import 'model.dart';
import 'sets.dart';

/// Why [task]'s `unchanged:` cannot be compared, or null when it can.
///
/// **One sentence for every reader**: `--validate` reports it when the file
/// is read, and `--dry-run` and the run refuse it, through [unchangedReach],
/// before any task has started — a gate that could not compare must not run
/// the generator and then say nothing.
String? unchangedRefusal(Task task, Map<String, NamedSet> sets) {
  final name = task.unchanged;
  if (name == null) {
    return null;
  }
  final set = sets[name];
  if (set == null) {
    return noSuchSet(task: task.name, key: 'unchanged', name: name);
  }
  if (set is ValueSet) {
    // Values are not paths, and the engine has been told so: there is no
    // file called `dev` to read, and reading one anyway would compare
    // whatever happened to be lying at the root under that name.
    return 'task `${task.name}` has `unchanged: $name`, and set `$name` holds '
        'values rather than paths, so there are no files to compare. Name a '
        'set of paths: a list, or a glob';
  }
  return null;
}

/// What a set reaches: its members, or none and the set's own refusal.
///
/// `empty` is kept rather than thrown, because a set the run is about to
/// fill is empty before it and that is a change, not a mistake. Only a set
/// empty before AND after has nothing to compare.
typedef SetReach = ({List<String> members, EmptySetException? empty});

/// What [task]'s `unchanged:` set reaches when the run begins, or why it
/// cannot be compared.
///
/// **One answer for `--dry-run` and the run**, which had two: the dry run
/// asked [unchangedRefusal] alone and answered 0 for a set the run then
/// refused with 2 — one outside the root, a pattern that is no pattern, a
/// set empty with nothing in the run to fill it. Every refusal here is known
/// before anything has run, and the run says them before anything does: a
/// gate that cannot compare must not run the generator first.
///
/// An empty set is refused here unless a task is to make it (`produced-by:`),
/// the rule every other reader of a set keeps. Before this, the run read such
/// a set as a moment rather than a mistake and refused it only at the end,
/// after the generator — answering 1, "added", where the generator wrote
/// into it and 2 where it did not.
///
/// Throws [RunFailure].
SetReach unchangedReach(
  SetExpander expander,
  Task task,
  Map<String, NamedSet> sets,
) {
  if (unchangedRefusal(task, sets) case final refusal?) {
    throw RunFailure(ExitCode.invalidFile, refusal);
  }
  final name = task.unchanged!;
  final reach = _reach(expander, task, name, sets[name]!);
  if (reach.empty case final empty? when !empty.onlyYet) {
    throw RunFailure(
      ExitCode.invalidFile,
      'task `${task.name}` has nothing to compare:\n$empty',
    );
  }
  return reach;
}

/// The members of set [name], for [task]: an empty set kept, anything else
/// the set refuses thrown as the task's [RunFailure], since a set that cannot
/// be expanded stops a task wherever it is read.
SetReach _reach(SetExpander expander, Task task, String name, NamedSet set) {
  try {
    return (members: expander.expand(name, set), empty: null);
  } on EmptySetException catch (problem) {
    return (members: const <String>[], empty: problem);
  } on XtaskFormatException catch (problem) {
    throw RunFailure(
      ExitCode.invalidFile,
      'task `${task.name}` cannot run:\n$problem',
    );
  }
}

/// Every file a set reaches, by its path from the root, with its bytes.
///
/// [empty] is the set's own refusal when it had no members — see [SetReach].
final class Holding {
  const Holding(this.files, {this.empty});

  final Map<String, Uint8List> files;

  final EmptySetException? empty;
}

/// What set [name] holds on disk now, for [task]: what [reach] found, where
/// the caller has already expanded it, and otherwise the set expanded here.
///
/// A member that is a directory is every file beneath it: a set of generated
/// TREES, one directory per target, is how one project names them, and
/// comparing the directory as an entry would see nothing that happened
/// inside it. A link is not followed and not read, as the set walk follows
/// none; a member that is not there is simply not held, so one that appears
/// is a file added.
///
/// Throws [RunFailure]: a set that cannot be read stops the task as a set
/// that cannot be expanded does.
Holding holding(
  SetExpander expander,
  Task task,
  String name,
  NamedSet set, {
  SetReach? reach,
}) {
  final (:members, :empty) = reach ?? _reach(expander, task, name, set);
  if (empty != null) {
    return Holding(const {}, empty: empty);
  }

  final files = <String, Uint8List>{};
  void read(String relative) {
    final path = p.joinAll([expander.root, ...p.posix.split(relative)]);
    try {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.file) {
        files[relative] = File(path).readAsBytesSync();
      } else if (type == FileSystemEntityType.directory) {
        final entries = Directory(path).listSync(followLinks: false)
          ..sort((a, b) => a.path.compareTo(b.path));
        for (final entry in entries) {
          read('$relative/${p.basename(entry.path)}');
        }
      }
      // Absent, a link, or something that is neither: nothing to hold.
    } on FileSystemException catch (problem) {
      // Refused rather than passed over, for the reason the set walk gives: a
      // file that cannot be read may be the one that changed, and a check
      // that quietly read less is a green nobody earned.
      throw RunFailure(
        ExitCode.taskFailed,
        'task `${task.name}` cannot read `$relative` of set `$name`: '
        '${problem.osError?.message ?? problem.message}',
      );
    }
  }

  members.forEach(read);
  return Holding(files);
}

/// What changed between [before] and [after], one line per file, by path.
///
/// Empty when nothing did. A file added and a file removed are changes like
/// any other: a generator that stopped writing one is as stale as one that
/// writes it differently.
List<String> changes(Holding before, Holding after) {
  final paths = {...before.files.keys, ...after.files.keys}.toList()..sort();
  return [
    for (final path in paths)
      if (_change(before.files[path], after.files[path]) case final change?)
        '$change  $path',
  ];
}

/// What happened to one file, padded so that the paths line up, or null.
String? _change(Uint8List? was, Uint8List? now) => switch ((was, now)) {
  (null, _) => 'added  ',
  (_, null) => 'removed',
  (final was?, final now?) => _same(was, now) ? null : 'changed',
};

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) {
    return false;
  }
  for (var at = 0; at < a.length; at++) {
    if (a[at] != b[at]) {
      return false;
    }
  }
  return true;
}

/// The failure a task that changed its `unchanged:` set ends with.
///
/// The files are named, a screenful at most: the fix is to look at them, and
/// a list that has to be found again in `git status` is half an answer.
RunFailure changedASet(Task task, String set, List<String> changed) {
  const shown = 20;
  final opening =
      'task `${task.name}` changed what set `$set` holds, and it is to leave '
      'it as the run found it:';
  // Left as the task wrote them, and said so: the regenerated files are the
  // fix, and putting the old ones back would only make somebody run the
  // generator again to get them.
  const advice =
      'They are left as the task wrote them. If they are what the sources '
      'make now, review them and commit them';
  return RunFailure(
    ExitCode.taskFailed,
    [
      opening,
      for (final line in changed.take(shown)) '  $line',
      if (changed.length > shown) '  … and ${changed.length - shown} more',
      advice,
    ].join('\n'),
  );
}

/// The `unchanged:` check over one plan: what each task's set held before
/// anything ran, and what became of it.
final class UnchangedGuard {
  UnchangedGuard({required String root, required this.sets, required this.os})
    : _expander = SetExpander(root: root);

  final Map<String, NamedSet> sets;

  /// The machine the plan is for: a task it will not run holds nothing.
  final OperatingSystem os;

  /// What an `unchanged:` set is expanded with, under the resolver's rules.
  ///
  /// Its own rather than the resolver's, because `--only` narrows what the
  /// resolver hands a body and must not narrow this: a generator run for one
  /// member can still rewrite another's files, and that is a change too.
  final SetExpander _expander;

  /// What each `unchanged:` task's set held when [hold] read it, by task.
  final _found = <String, Holding>{};

  final _unreadable = <String, RunFailure>{};

  /// Why a task's `unchanged:` could not be read by [hold], by task.
  Map<String, RunFailure> get unreadable => _unreadable;

  /// The tasks of [plan] that hold a set on [os], in the plan's order.
  ///
  /// A task this machine will not run holds nothing: its set is not the
  /// question here, and one that cannot be read would be a refusal kept for a
  /// task that never reaches the point of saying it.
  Iterable<Task> _holders(Plan plan) => [
    for (final step in plan.steps)
      if (step.task.unchanged != null && step.task.isFor(os)) step.task,
  ];

  /// The first refusal in [plan] of a set that cannot be compared, or null:
  /// what `--dry-run` answers. No file is read.
  RunFailure? refusal(Plan plan) {
    for (final task in _holders(plan)) {
      try {
        unchangedReach(_expander, task, sets);
      } on RunFailure catch (failure) {
        return failure;
      }
    }
    return null;
  }

  /// Reads every `unchanged:` set in [plan], before anything has run.
  ///
  /// **When the run begins, not when the task is reached, and not when its
  /// `needs:` begin.** A generation is often several steps — `gen-l10n`, then
  /// `build_runner` — and the task that holds the set is the composite over
  /// them, so the set has to be read before its `needs:`. And a `needs:` runs
  /// once per invocation, for whichever branch of the graph reaches it first:
  /// in a gate where `test` needs `build` and is listed ahead of `codegen`,
  /// `build` has regenerated everything before `codegen`'s own steps would
  /// begin, and a set read then compares the regenerated files with
  /// themselves — stale committed code, passed. Before the walk is the one
  /// moment that is before every step of every branch.
  ///
  /// The price is said in doc/reference.md: anything in the run that writes the
  /// set before the task ends counts against it. That is the question asked —
  /// whether the committed files are what this run leaves — and a task that is
  /// to write them is not one to hold them unchanged.
  void hold(Plan plan) {
    // Per set, so two tasks holding one set read it once: both are read at
    // the same moment, so they would read the same thing.
    final read = <String, Holding>{};
    for (final task in _holders(plan)) {
      final name = task.unchanged!;
      try {
        final reach = unchangedReach(_expander, task, sets);
        _found[task.name] = read[name] ??= holding(
          _expander,
          task,
          name,
          sets[name]!,
          reach: reach,
        );
      } on RunFailure catch (failure) {
        _unreadable[task.name] = failure;
      }
    }
  }

  /// Why [task] fails, measured against what its set held when [hold] read
  /// it, or null: nothing changed, or nothing was held for it.
  RunFailure? changed(Task task) {
    final before = _found[task.name];
    if (before == null) {
      return null;
    }
    final name = task.unchanged!;
    final Holding after;
    try {
      after = holding(_expander, task, name, sets[name]!);
    } on RunFailure catch (failure) {
      return failure;
    }
    if ((before.empty, after.empty) case (_?, final empty?)) {
      // Empty then and empty now: nothing was compared, and a check that
      // compared nothing is the green result nobody checked. A set the run
      // filled, or emptied, is a change and is said as one below.
      return RunFailure(
        ExitCode.invalidFile,
        'task `${task.name}` has nothing to compare:\n$empty',
      );
    }
    final changed = changes(before, after);
    return changed.isEmpty ? null : changedASet(task, name, changed);
  }
}
