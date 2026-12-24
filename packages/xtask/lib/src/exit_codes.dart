/// What the process answers with.
///
/// Five codes, and the last two exist because collapsing them into the first
/// three sends the wrong person to look. That is the whole design: an exit
/// code is not a success flag, it is the shortest possible bug report.
abstract final class ExitCode {
  /// Everything asked for ran and passed.
  static const success = 0;

  /// A task ran and failed. The report names the task, its command line and
  /// its exit code.
  static const taskFailed = 1;

  /// The request was refused: a bad document, an unknown key, a cycle, a
  /// dangling reference, a set that expands to nothing — and a command line
  /// the parser turns down, or a `--check-ci` that found something.
  ///
  /// **The file is the common case and not the whole of it**, which the name
  /// keeps saying and the table did too: `xtask --bogus` and a red
  /// `--check-ci` both answer 2, and a reader told "the file was refused"
  /// goes and looks at `xtask.yaml`. What the three share is that nothing ran
  /// and nothing was going to — the request was wrong before any task began.
  ///
  /// Distinguished because a `2` is never the code's fault.
  static const invalidFile = 2;

  /// A task's executable was not found on `PATH`, or at the path the task
  /// named.
  ///
  /// Distinguished because "Dart is not installed on this machine" and "the
  /// code is broken" are repaired by different people, and one exit code sends
  /// both to the same one.
  static const missingTool = 3;

  /// A task's body succeeded and one of its `then:` continuations failed.
  ///
  /// The outcome `then:` was invented for. A publish followed by a
  /// verification has three endings, not two: nothing was published,
  /// everything passed, or **the upload happened and the check after it is
  /// red**. Collapsing the third into [taskFailed] tells a pipeline the
  /// publish failed, which is false and unrecoverable in the wrong direction —
  /// the registry will not accept that version again.
  static const continuationFailed = 4;
}

/// What an [ExitCode.continuationFailed] run prints: that [body] finished,
/// and that [continuation], failing after it, does not undo that.
///
/// Exported for a project that wraps `runXtask` and reads what a run printed,
/// or says the same of a continuation of its own.
///
/// **Both names, and nothing about what they were.** This was one fixed
/// sentence — "the upload took place" — lifted from the Makefile of the
/// project that asked for `then:`, and it was printed after every `then:`
/// that failed. The first project to use `then:` for anything else, a build
/// followed by an install, was told about an upload that never happened.
/// The engine knows which task finished and which failed after it; whether
/// the first was an upload is the project's to say.
String continuationNotice({
  required String body,
  required String continuation,
}) =>
    '`$body` finished, and `$continuation` failing after it does not undo '
    'that';

/// What a run ended by signal [number] answers: 128 and the signal, the
/// number a shell gives a command it saw killed by one — `130` for a
/// Ctrl-C, `143` for a `SIGTERM`.
///
/// **Not a sixth reason, a convention every shell already reads.** A
/// pipeline that checks for `130` to tell "somebody stopped it" from "it
/// broke" has to get the number it would have got from the program the
/// engine wraps; the engine catching the signal, so that what it started is
/// stopped rather than orphaned, must not change what the run is seen to
/// have ended by.
int bySignal(int number) => 128 + number;
