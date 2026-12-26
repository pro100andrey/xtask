/// `xtask` — a task runner whose tasks are data.
///
/// The README is the record of what this is and why it refuses what it
/// refuses — three rules and a list of anti-goals, each there because it
/// prevents a failure that has already happened somewhere. Read it before
/// changing anything here.
library;

import 'dart:async';
import 'dart:io';

import 'src/budget.dart';
import 'src/cli.dart';
import 'src/context.dart';
import 'src/executables.dart';
import 'src/process.dart';
import 'src/terminal_writer.dart';

// Re-exported rather than restated. A second declaration of `Verb` or of what
// a verb is handed would be two lists of the same thing, which is the defect
// this package exists to remove.
export 'src/context.dart'
    show
        CaptureProcess,
        Captured,
        LocateExecutable,
        LogSink,
        StartProcess,
        Verb,
        VerbContext;

// **Reading the model, never running it.** A project's own entry point
// sometimes has to ask the file a question before it hands the run over —
// one may choose which members of `check` to run from the paths a change
// touched — and the only way to ask used to be a second engine:
// `dart run :xtask --gate-members check`, half a second of JIT start on every
// handover, and lines of the project's own — a second root search, the start of
// that process and the reading of its lines — that had to agree with the
// engine's without anything holding them to it. These answer in-process, from
// the code the command line answers from. They only read: `planMembers` names
// the order a run would take and runs nothing, so the file format and the
// command line stay the whole of what a project's runs depend on.
//
// What they throw is the refusal the command line prints for the same case,
// so its type is public with them.
export 'src/errors.dart' show XtaskFormatException;

// A verb answers with a number, and doc/command.md tells its author to write
// that number against the table this class is. Not exporting it meant telling
// them to write `return 0;` — the very thing `boundaries_test.dart` refuses
// inside this package, for the reason that applies just as well outside it: the
// constant carries why the code is that code, and the digit does not.
export 'src/exit_codes.dart' show ExitCode, continuationNotice;

// The read itself; see `XtaskFormatException` above for why.
export 'src/reading.dart'
    show
        TaskFileInfo,
        TaskInfo,
        findRoot,
        gateMembers,
        planMembers,
        readTaskFile;

/// Runs `xtask` with the verbs this project supplies, and answers with the
/// process exit code — the exit code table in doc/command.md says what each
/// means.
///
/// This is the whole of what RUNS. A project depends on `xtask`, writes
/// `bin/xtask.dart` calling this, and `dart run :xtask <task>` reaches it by
/// file name; beside it are only the types a verb needs and `findRoot`,
/// `gateMembers`, `planMembers`, and `readTaskFile`, which read the file and
/// run nothing. **The answer is the
/// process's exit code and has to be used as one** — a caller that discards
/// it reports success whatever happened.
///
/// Everything ambient is supplied here and nowhere below: the directory the
/// command was run in, the environment, the two output streams, how a program
/// is found on this machine and how one is started. `runCli`, in
/// `src/cli.dart`, takes all of it as parameters, which is what lets the report and its GitHub grouping
/// markers be tested without a toolchain, from a machine that is not a runner.
Future<int> runXtask(
  List<String> args, {
  Map<String, Verb> verbs = const {},
  String? workingDirectory,
}) async {
  // **Signals are caught here, for the length of the call, and nowhere
  // else.** Uncaught, a `SIGTERM` or a Ctrl-C ended this process where it
  // stood and left every process it had started running — a `dart test`, and
  // the `flutter_tester` under it, orphaned. Caught, it is told to the run,
  // which stops them and answers 128 and the signal, as a shell would; and
  // the default is handed back once the call returns, so whoever embeds this
  // is not left with a process that ignores them afterwards.
  //
  // Watching replaces the default for as long as it lasts, so a signal that
  // arrives with no run in flight — `--list`, `--check-ci` — is let the
  // command finish, which takes a moment, and the command answers as it
  // would have. Windows has no `SIGTERM` to watch; it has Ctrl-C, which
  // arrives as `SIGINT` and is handled the same way.
  final interruption = Interruption();
  final watching = [
    for (final signal in [
      ProcessSignal.sigint,
      if (!Platform.isWindows) ProcessSignal.sigterm,
    ])
      signal.watch().listen(
        (signal) => interruption.receive(signal.signalNumber, signal.name),
      ),
  ];
  try {
    return await _run(
      args,
      verbs: verbs,
      workingDirectory: workingDirectory,
      interruption: interruption,
    );
  } finally {
    for (final watch in watching) {
      await watch.cancel();
    }
  }
}

Future<int> _run(
  List<String> args, {
  required Map<String, Verb> verbs,
  required String? workingDirectory,
  required Interruption interruption,
}) {
  // Made once and asked twice: the engine writes through it, and the starter
  // asks it whether there is still anybody to write for.
  final out = standardOutput(Platform.environment);
  return runCli(
    args,
    // **A default, not a reading.** The file is looked for from here upwards,
    // and for a command that is what the process was started in. It is a
    // parameter because `Directory.current` is one thing for a whole process:
    // anything wanting to point xtask at a directory — an embedding CLI, or a
    // test — otherwise has to assign to it and hand every other isolate in the
    // process a directory it did not ask for. That is not hypothetical. It cost
    // this suite a flaky failure that read `dartdev embedder initialization
    // failed: Error determining current directory`, from a temporary directory
    // deleted by one test while another was starting a process in it.
    workingDirectory: workingDirectory ?? Directory.current.path,
    environment: Platform.environment,
    // The engine's own reports go to standard output, with the bodies'
    // output rather than beside it: GitHub's grouping markers only fold what
    // is on the same stream, and on GitHub an `::error::` written to stderr is
    // not an annotation, it is a line of red text.
    out: out.write,
    err: standardError().write,
    resolver: ExecutableResolver.forHost(),
    // Given the same fact the writer has, so that a run behind a reader that
    // went away stops writing AND stops handing that descriptor to its
    // children. Two answers to "is anybody reading" is two things that can
    // disagree, and this is the one place that has the answer.
    starter: SystemProcessStarter(
      readerGone: () => out.gone,
      // **The ordering flush goes through the writer, not around it.** An
      // `IOSink` counts as bound to a stream for as long as a flush is in
      // flight, and a `writeln` inside that window throws `StateError`
      // instead of writing — ending the run at 255, a code the table does not
      // have, over a line that was only a diagnostic. Asked of the sink
      // directly, that window is one nothing else can see; asked here, it is
      // the same one fact `readerGone` already comes from.
      flushStdout: out.flush,
      externalOutput: out.noteExternalOutput,
    ),
    verbs: verbs,
    interruption: interruption,
    // **Asked here because the terminal is here**, once, of the stream the
    // engine's lines go to. Nothing below asks again: a renderer that looked
    // at stdout itself would be a second answer to whether it is a terminal,
    // and one no test could set.
    style: standardOutputStyle(Platform.environment),
  );
}
