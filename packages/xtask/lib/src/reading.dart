/// Reading the file from a directory: what every command does first, and what
/// a project's own entry point may ask without starting a second engine.
///
/// **One reading, two callers.** The command line and the exported
/// [gateMembers] both come through here, so the answer a project gets
/// in-process is the answer `--gate-members` prints, refusals included. Kept
/// apart from `cli.dart` because nothing here writes anywhere: a function a
/// project calls must not reach for a terminal that belongs to the project.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import 'errors.dart';
import 'gates.dart';
import 'graph.dart';
import 'model.dart';
import 'parse.dart';
import 'request.dart';

/// The directory holding `xtask.yaml`, looked for from [from] upwards, or
/// null when neither [from] nor any directory above it has one.
///
/// **Upwards, and that is a decision.** The file lives at the repository
/// root, and everything in it is relative to that root: `in:`, a set's globs,
/// what `remove` is allowed to touch. Reading `./xtask.yaml` would be correct
/// only when somebody happens to be standing at the top — from `packages/lake`
/// it finds nothing, and the obvious repair, taking the current directory as
/// the root, resolves every path against the wrong place without saying so.
/// Walking up makes the root a property of the repository rather than of where
/// the terminal is.
String? findRoot(String from) {
  var directory = p.absolute(from);
  while (true) {
    if (File(p.join(directory, xtaskFileName)).existsSync()) {
      return directory;
    }
    final parent = p.dirname(directory);
    if (parent == directory) {
      return null;
    }
    directory = parent;
  }
}

/// The file found from [workingDirectory], read and parsed: where its root
/// is, the path it was read from, and what it says.
///
/// Throws [XtaskFormatException] where there is no file to read, where the
/// one found cannot be read, and where it does not parse. The first two carry
/// no span — they have no line to point at — and are worded as the command
/// line says them, `xtask:` and all, because the command line says exactly
/// what this throws.
({String root, String path, XtaskFile file}) readFrom(
  String workingDirectory,
) {
  final root = findRoot(workingDirectory);
  if (root == null) {
    throw XtaskFormatException(
      'xtask: no `$xtaskFileName` in `$workingDirectory` or any directory '
      'above it. It belongs at the repository root, and every path in it '
      'is relative to wherever it is',
    );
  }
  final path = p.join(root, xtaskFileName);
  final String text;
  try {
    text = File(path).readAsStringSync();
  } on FileSystemException catch (problem) {
    // `findRoot` proved the file is there, so this is a permission or a
    // device — worth a sentence rather than a stack trace.
    throw XtaskFormatException(
      'xtask: cannot read `$path`: ${problem.osError?.message ?? problem}',
    );
  }
  return (
    root: root,
    path: path,
    file: parseXtaskFile(text, sourceUrl: Uri.file(path)),
  );
}

/// Immutable summary of one declared task, returned by [readTaskFile].
final class TaskInfo {
  const TaskInfo({
    required this.name,
    required this.desc,
    required this.gate,
    required this.needs,
    required this.then,
    required this.args,
    required this.env,
    required this.envRequired,
    required this.envUnset,
    required this.envPaths,
    required this.exclusive,
    required this.platforms,
    required this.alone,
    required this.interactive,
    required this.serial,
    required this.interruptible,
    this.each,
    this.all,
    this.workingDirectory,
    this.unchanged,
    this.timeout,
    this.verb,
    this.run,
  });

  /// The task's name in `xtask.yaml`.
  final String name;

  /// One-line description (`desc:`).
  final String desc;

  /// Declared gate sets this task belongs to.
  final List<String> gate;

  /// Direct `needs:` dependencies.
  final List<String> needs;

  /// Declared `then:` continuations.
  final List<String> then;

  /// Extra arguments (`args:`) appended to the body.
  final List<String> args;

  /// Task-level `env:` declarations as written.
  final Map<String, String> env;

  /// Environment variables required by `env-required:`.
  final List<String> envRequired;

  /// Environment variables removed by `env-unset:`.
  final List<String> envUnset;

  /// Repository-relative `env-paths:` declarations as written.
  final Map<String, String> envPaths;

  /// Concurrency exclusion tokens (`exclusive:`).
  final List<String> exclusive;

  /// Target operating system names (`platforms:`), or empty for every OS.
  final List<String> platforms;

  /// Whether `alone: true` is declared.
  final bool alone;

  /// Whether `interactive: true` is declared.
  final bool interactive;

  /// Whether `serial: true` is declared.
  final bool serial;

  /// Whether `interruptible: true` is declared.
  final bool interruptible;

  /// Set named by `each:`, if any.
  final String? each;

  /// Set named by `all:`, if any.
  final String? all;

  /// Working directory (`in:`), if any.
  final String? workingDirectory;

  /// Set named by `unchanged:`, if any.
  final String? unchanged;

  /// Timeout in seconds (`timeout:`), if any.
  final int? timeout;

  /// Whether this task has a `do:` or `run:` body (false for composites).
  bool get hasBody => verb != null || run != null;

  /// Verb named by `do:`, or null.
  final String? verb;

  /// Argv of `run:`, or null.
  final List<String>? run;
}

/// Read-only view of an `xtask.yaml` file returned by [readTaskFile].
final class TaskFileInfo {
  const TaskFileInfo({
    required this.root,
    required this.path,
    required this.gates,
    required this.env,
    required this.sets,
    required this.tasks,
    this.entry,
  });

  /// Directory containing `xtask.yaml`.
  final String root;

  /// Full path to `xtask.yaml`.
  final String path;

  /// Optional custom Dart entry point (`entry:`).
  final String? entry;

  /// Declared gate sets in declaration order.
  final List<String> gates;

  /// Top-level `env:` variables declared on the file.
  final Map<String, String> env;

  /// Declared set names in declaration order.
  final List<String> sets;

  /// Declared tasks keyed by name in declaration order.
  final Map<String, TaskInfo> tasks;
}

TaskInfo _taskInfoOf(Task task) {
  final (:verb, :run) = switch (task.body) {
    DoBody(:final verb) => (verb: verb, run: null),
    RunBody(:final argv) => (verb: null, run: List<String>.unmodifiable(argv)),
    null => (verb: null, run: null),
  };
  return TaskInfo(
    name: task.name,
    desc: task.desc,
    gate: List.unmodifiable(task.gate),
    needs: List.unmodifiable(task.needs),
    then: List.unmodifiable(task.then),
    args: List.unmodifiable(task.args),
    env: Map.unmodifiable(task.env),
    envRequired: List.unmodifiable(task.envRequired),
    envUnset: List.unmodifiable(task.envUnset),
    envPaths: Map.unmodifiable(task.envPaths),
    exclusive: List.unmodifiable(task.exclusive),
    platforms: List.unmodifiable([for (final os in task.platforms) os.name]),
    alone: task.alone,
    interactive: task.interactive,
    serial: task.serial,
    interruptible: task.interruptible,
    each: task.each,
    all: task.all,
    workingDirectory: task.workingDirectory,
    unchanged: task.unchanged,
    timeout: task.timeout,
    verb: verb,
    run: run,
  );
}

/// Reads the repository's `xtask.yaml` in-process without running anything.
///
/// Uses the same lookup and parser as the CLI, throwing [XtaskFormatException]
/// if the file is missing, unreadable, or invalid.
TaskFileInfo readTaskFile({String? workingDirectory}) {
  final (:root, :path, :file) = readFrom(
    workingDirectory ?? Directory.current.path,
  );
  return TaskFileInfo(
    root: root,
    path: path,
    entry: file.entry,
    gates: List.unmodifiable(file.gates.keys),
    env: Map.unmodifiable(file.env),
    sets: List.unmodifiable(file.sets.keys),
    tasks: Map.unmodifiable({
      for (final entry in file.tasks.entries)
        entry.key: _taskInfoOf(entry.value),
    }),
  );
}

/// The resolved execution order of [name] (a task name or declared gate set),
/// including transitive `needs:` and `then:` continuations, without running
/// anything.
///
/// Throws [XtaskFormatException] under the same conditions as [gateMembers],
/// as well as when [name] is unknown, is an empty gate set, or reaches a cycle
/// or dangling dependency.
List<String> planMembers(String name, {String? workingDirectory}) {
  final (root: _, path: _, :file) = readFrom(
    workingDirectory ?? Directory.current.path,
  );
  return List.unmodifiable(planFor(file, name).names);
}

/// The tasks in gate set [gate], in the order a run of it starts them — the
/// lines `xtask --gate-members <gate>` prints, without starting a process to
/// print them.
///
/// The file is looked for from [workingDirectory] upwards, as a command run
/// there would look for it; left out, from the directory this process runs
/// in. It is read afresh on every call, so an answer is never older than the
/// file.
///
/// Throws [XtaskFormatException], with the message `--gate-members` prints
/// for the same case, when:
///
/// - there is no `xtask.yaml` in that directory or any directory above it;
/// - the one found cannot be read (a permission, a device);
/// - it does not parse, or says something the engine refuses on reading;
/// - it declares no gate set called [gate]. A typo answered with an empty
///   list would read as "that gate checks nothing", which is the failure this
///   tool is against; a declared gate set with no members is `--validate`'s
///   question, and answers `[]` here.
List<String> gateMembers(String gate, {String? workingDirectory}) {
  final (root: _, path: _, :file) = readFrom(
    workingDirectory ?? Directory.current.path,
  );
  return gateMembersOf(file, gate);
}

/// [gateMembers] of a file already read: what `--gate-members` prints, so that
/// the command and the function are one implementation, refusals included.
List<String> gateMembersOf(XtaskFile file, String gate) => List.unmodifiable([
  for (final task in tasksInGate(file, declaredGate(file, gate))) task.name,
]);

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
