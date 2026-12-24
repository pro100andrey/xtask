// The entry point and the verb of `doc/dart-verbs.md`. `docs_test.dart` holds
// the page to the lines between the markers.
// --- example
import 'dart:io';

import 'package:xtask/xtask.dart';

Future<void> main(List<String> args) async {
  // Assigned, not discarded. `runXtask` answers with the run's exit code, and
  // `=> runXtask(args)` throws it away — the process then reports success for
  // every outcome, including the two that mean the file is wrong.
  exitCode = await runXtask(
    args,
    verbs: {
      'regen': regen,
    },
  );
}
// --- end

// --- example
Future<int> regen(VerbContext context) async {
  context.log('regenerating ${context.args.length} files');
  // context.member   which member of `each:` this run is for, or null
  // context.run(...)  a program, started the way a `run:` body is —
  //                   PATH, PATHEXT, the batch rule, the exit codes.
  //                   `workingDirectory:` is a path from the repository
  //                   root (or an active `withScratchDir`), and stays inside
  //                   it; left out, it is the task's.
  //                   Optional `env:`, `unsetEnv:`,
  //                   `includeParentEnvironment:`, `timeout:` (124 on
  //                   overrun), and `stdin:`.
  // context.capture(...)
  //                   the same start, run to the end with its output kept:
  //                   `(exitCode:, stdout:, stderr:)`, each stream whole.
  //                   For a verb that has to read what a program said —
  //                   not `Process.run`, which loses everything above.
  //                   Supports the same `env:`, `unsetEnv:`,
  //                   `includeParentEnvironment:`, `timeout:`, and `stdin:`.
  // context.tee(...)
  //                   `capture`, with the output shown as it arrives,
  //                   the way `run` shows it — for a program the verb
  //                   waits minutes on and then reads
  // context.cleanup(...)
  //                   `capture` that still runs after Ctrl-C, under a time
  //                   limit — for giving back what the verb took
  // context.withScratchDir((dir) async { ... })
  //                   a temporary directory outside the root, cleaned up on
  //                   exit and accepted as `workingDirectory:` while active
  // context.isInterrupted / context.interrupted
  //                   whether a Ctrl-C / SIGTERM was received (and a Future
  //                   completing when it arrives) so long wait loops stop
  // context.which('code')
  //                   the file a start would find, or null — to decide
  //                   before starting anything. Takes `workingDirectory:` and
  //                   the same per-call env options `run` does
  // context.out      `log` as a StringSink, for a library that writes to
  //                  one; a last line without a newline is flushed for you
  // context.args     `args:` with `$all` expanded, then anything
  //                  the command line passed after `--`
  // context.env      this machine's environment, with top-level `env:`,
  //                  without `env-unset:`, with task `env:` and `env-paths:`
  //                  winning a clash
  // context.root     the repository root, absolute — what a set's members
  //                  and `in:` are relative to
  // context.file('packages/a/x.dart'), context.directory(...)
  //                  a path from the root, written with `/` — a member as it
  //                  is — and a 2 for one that climbs or links out of it
  // context.workingDirectory
  //                  where the task runs: the root, or its `in:` under it —
  //                  what a `remove` argument is read from. A set's member
  //                  is `context.file(member)`, never joined onto this
  return 0;
}
