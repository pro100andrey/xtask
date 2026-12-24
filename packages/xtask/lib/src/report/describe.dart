/// How a task's body is written down, for a dry run and for a failure.
library;

import '../bodies.dart';

/// What a task with no body of its own says.
///
/// A pure composite: its `needs:` have already run and there is nothing left
/// to do, which is more useful said than left as silence. Written out in the
/// executor and in the dry run, two modules, while this one is the declared
/// home of what the tool says to a person.
String nothingToRun(String task) => '$task: nothing of its own to run';

/// What `--dry-run` says about a task's `unchanged:`.
///
/// When the set is read is the part a reader cannot guess, and the part that
/// decides whether a change made by another task counts — so it is said.
String keepsUnchanged(String task, String set) =>
    '$task: same set `$set` at its end as when the run began, byte for byte';

/// How a [Resolved] body is written down: what runs, where, and with what.
///
/// Two callers need it: `--dry-run` prints it, and a failure prints it so that
/// the line saying a task failed is also the line that reproduces it. Two
/// renderings of one value would drift, and the drift would show up as a dry
/// run promising a command a failure then reports differently.
///
/// [header] is the task's name over the block; a failure has already said
/// which task this is and asks for the block without one.
///
/// Output formats are out of scope for now, so this is the one
/// human-readable form. What it has to get right is that a person can check it
/// against what they meant.
List<String> describe(Resolved body, {bool header = true}) {
  final member = body.member;
  return [
    if (header)
      if (member == null) body.task.name else '${body.task.name}  [$member]',
    switch (body) {
      ResolvedProcess(:final executable, :final arguments) =>
        '  run  ${commandLine(executable, arguments)}',
      // The name written in the file, not the Dart function it found: a verb
      // is the project's, and `Closure: (VerbContext) => Future<int>` tells
      // the reader nothing they can check.
      ResolvedVerb(:final verb, :final arguments) =>
        '  do   ${commandLine(verb, arguments)}',
    },
    '  in   ${body.workingDirectory}',
    // **The task's own `env:`, not the environment the body will see.** The
    // second is this machine's environment with two entries changed, and
    // printing it would bury the two lines that are part of the plan under a
    // hundred that are part of the terminal. What `env-required` asked for is
    // not printed either: by the time a body resolves, it is set.
    //
    // What `env-unset:` takes away is printed beside it, as the shell would
    // write it: the body not having `CI` is as much a part of the plan as it
    // having `COVERAGE`, and it is the one change a reader cannot see by
    // looking for it.
    for (final name in body.unsetEnvironment) '  env  unset ${_quoted(name)}',
    for (final variable in body.declaredEnvironment.entries)
      '  env  ${variable.key}=${_quoted(variable.value)}',
    if (body case ResolvedProcess(timeout: final limit?))
      '  for  at most ${limit.inSeconds}s, then it is killed',
    if (body case ResolvedProcess(runInShell: true))
      '  via  cmd.exe, which is the only way to start a batch file',
  ];
}

/// [head] and [arguments], written so a person can check them.
///
/// **Public, because a run echoes the same line it later reports.** The echo
/// built its own — a bare `join(' ')` — so one run said `ls no such dir` while
/// the failure under it said `ls 'no such dir' ''`: the same three arguments,
/// rendered as four and as three, two lines apart. `--dry-run` agrees with the
/// second, so the plan and the transcript of one task contradicted each other.
String commandLine(String head, List<String> arguments) =>
    [head, ...arguments].map(_quoted).join(' ');

/// [word] written so that its edges are visible.
///
/// A plan that cannot tell one argument from two is not one anybody can check
/// against what they meant: `dart test a b` and `dart test 'a b'` are
/// different commands, and an argument that is the empty string disappears
/// entirely. This is for **reading** — xtask starts no shell, so there
/// is no shell for it to be correct for, and it does not claim to be.
String _quoted(String word) => word.isEmpty || _needsQuotes.hasMatch(word)
    ? "'${quotedInside(word)}'"
    : word;

/// What [word] becomes between the quotes [commandLine] puts around it.
///
/// Public for the reason `workflowEscaped` is: `secrets.dart` masks a value
/// in every form the engine prints it in, and `it's` is printed `it\'s`.
String quotedInside(String word) => word.replaceAll("'", r"\'");

final _needsQuotes = RegExp(r'''[\s'"]''');
