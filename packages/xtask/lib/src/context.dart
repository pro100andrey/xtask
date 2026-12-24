/// What a verb is handed, and what starts a process — the two seams execution
/// is built on.
library;

import 'dart:async';
import 'dart:io' show Directory, File, FileSystemException;

import 'package:path/path.dart' as p;

import 'boundary.dart';
import 'errors.dart';
import 'exit_codes.dart';

/// A job the project implements in Dart, named by a task's `do:` key.
///
/// The file cannot branch, which pushes logic here deliberately: a task that
/// needs a condition becomes one of these instead. It is ordinary Dart —
/// testable, typed, debuggable — and free to do whatever it needs.
typedef Verb = Future<int> Function(VerbContext context);

/// What a program answered and what it wrote, each stream whole — for a verb
/// that has to read a program's output rather than pass it through.
typedef Captured = ({int exitCode, String stdout, String stderr});

/// Extended process-start callback used by [VerbContext.run].
typedef StartProcess =
    Future<int> Function(
      List<String> argv, {
      String? workingDirectory,
      Map<String, String>? env,
      Iterable<String>? unsetEnv,
      bool includeParentEnvironment,
      Duration? timeout,
      String? stdin,
    });

/// Extended process-capture callback used by [VerbContext.capture],
/// [VerbContext.tee] and [VerbContext.cleanup].
typedef CaptureProcess =
    Future<Captured> Function(
      List<String> argv, {
      String? workingDirectory,
      Map<String, String>? env,
      Iterable<String>? unsetEnv,
      bool includeParentEnvironment,
      Duration? timeout,
      String? stdin,
    });

/// Extended executable-lookup callback used by [VerbContext.which].
typedef LocateExecutable =
    String? Function(
      String name, {
      String? workingDirectory,
      Map<String, String>? env,
      Iterable<String>? unsetEnv,
      bool includeParentEnvironment,
    });

/// Active scratch directory paths authorized while
/// [VerbContext.withScratchDir] is running.
Set<String> activeScratchDirectories(VerbContext context) =>
    Set.unmodifiable(context._scratchDirectories);

/// Everything a verb is given.
final class VerbContext {
  /// [locate], [collect] and [relay] are the engine's; a context built by
  /// hand — a verb's own test — gives them only if the verb under test asks,
  /// and [which], [capture] or [tee] without one says so rather than
  /// answering "absent". Without [cleanupWith], [cleanup] goes where
  /// [capture] goes.
  /// [out] is a sink over [log] unless one is given.
  ///
  /// A verb's test usually takes one from `package:xtask/testing.dart`.
  VerbContext({
    required this.args,
    required this.env,
    required this.root,
    required this.workingDirectory,
    required this.log,
    Future<int> Function(List<String> argv, {String? workingDirectory})? start,
    this.member,
    this.locate,
    this.collect,
    this.relay,
    this.startWith,
    this.locateWith,
    this.collectWith,
    this.relayWith,
    this.cleanupWith,
    bool Function()? isInterrupted,
    Future<void>? interrupted,
    LogSink? out,
  }) : start =
           start ??
           startWith ??
           (throw ArgumentError(
             'VerbContext requires either `start` or `startWith`',
           )),
       _isInterrupted = isInterrupted ?? _notInterrupted,
       _interruptedOverride = interrupted,
       _run = startWith ?? _startNarrowly(start),
       _find = locateWith ?? _locateNarrowly(locate),
       _capture = collectWith ?? _keepNarrowly(collect, 'capture', 'collect'),
       _tee = relayWith ?? _keepNarrowly(relay, 'tee', 'relay'),
       _cleanup =
           cleanupWith ??
           collectWith ??
           _keepNarrowly(collect, 'cleanup', 'collect'),
       out = out ?? LogSink(log);

  static bool _notInterrupted() => false;

  // Each pair of callbacks, resolved once into the one [run], [which],
  // [capture], [tee] and [cleanup] call. The public fields stay as they were
  // given: a verb reads which of them are null.
  final StartProcess _run;
  final LocateExecutable _find;
  final CaptureProcess _capture;
  final CaptureProcess _tee;
  final CaptureProcess _cleanup;

  /// [start] behind the wide signature, refusing what it cannot pass on.
  /// Null only beside a `startWith`, which is then what is used.
  static StartProcess _startNarrowly(
    Future<int> Function(List<String> argv, {String? workingDirectory})? start,
  ) =>
      (
        argv, {
        workingDirectory,
        env,
        unsetEnv,
        includeParentEnvironment = true,
        timeout,
        stdin,
      }) {
        if (_overrides(env, unsetEnv, includeParentEnvironment) ||
            timeout != null ||
            stdin != null) {
          return Future.error(
            StateError(
              'this VerbContext was built without `startWith`, so per-call '
              '`env`/`unsetEnv`/`includeParentEnvironment`/`timeout`/`stdin` '
              'cannot be applied; the engine always gives one, and a test '
              'using them has to as well',
            ),
          );
        }
        return start!(argv, workingDirectory: workingDirectory);
      };

  static LocateExecutable _locateNarrowly(
    String? Function(String name, {String? workingDirectory})? locate,
  ) =>
      (
        name, {
        workingDirectory,
        env,
        unsetEnv,
        includeParentEnvironment = true,
      }) {
        if (_overrides(env, unsetEnv, includeParentEnvironment)) {
          throw StateError(
            'this VerbContext was built without `locateWith`, so per-call '
            'environment overrides on `which` cannot be applied',
          );
        }
        if (locate == null) {
          throw StateError(
            'this VerbContext was built without `locate`, so `which` cannot '
            'answer; the engine always gives one, and a test calling `which` '
            'has to as well',
          );
        }
        return locate(name, workingDirectory: workingDirectory);
      };

  /// [keep] — `collect` or `relay`, named by [given] and reached through
  /// [method] — behind the wide signature.
  static CaptureProcess _keepNarrowly(
    Future<Captured> Function(
      List<String> argv, {
      String? workingDirectory,
      Duration? timeout,
    })?
    keep,
    String method,
    String given,
  ) =>
      (
        argv, {
        workingDirectory,
        env,
        unsetEnv,
        includeParentEnvironment = true,
        timeout,
        stdin,
      }) {
        if (_overrides(env, unsetEnv, includeParentEnvironment) ||
            stdin != null) {
          return Future.error(
            StateError(
              'this VerbContext was built without `${given}With`, so per-call '
              '`env`/`unsetEnv`/`includeParentEnvironment`/`stdin` cannot be '
              'applied',
            ),
          );
        }
        if (keep == null) {
          return Future.error(
            StateError(
              'this VerbContext was built without `$given`, so `$method` '
              'cannot run anything; the engine always gives one, and a test '
              'calling `$method` has to as well',
            ),
          );
        }
        return keep(
          argv,
          workingDirectory: workingDirectory,
          timeout: timeout,
        );
      };

  static bool _overrides(
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment,
  ) =>
      (env != null && env.isNotEmpty) ||
      (unsetEnv != null && unsetEnv.isNotEmpty) ||
      !includeParentEnvironment;

  final bool Function() _isInterrupted;
  final Future<void>? _interruptedOverride;
  Future<void>? _defaultInterrupted;
  final _scratchDirectories = <String>{};

  /// Whether the run has received a stop signal (such as Ctrl-C / `SIGTERM`).
  ///
  /// Long-running verbs performing HTTP polls or wait loops check this to abort
  /// promptly instead of waiting out multi-minute delays after interruption.
  /// After aborting on interruption, the verb should return a non-zero exit
  /// code (such as `ExitCode.taskFailed`; the engine overrides the run's exit
  /// code with `128 + signal` once interrupted).
  bool get isInterrupted => _isInterrupted();

  /// Completes once the run receives a stop signal, or never completes when
  /// created in a test context without interruption wiring.
  ///
  /// When this completes, an interrupted verb should still return a non-zero
  /// exit code rather than treating cancellation as success.
  Future<void> get interrupted =>
      _interruptedOverride ??
      (_defaultInterrupted ??= Completer<void>().future);

  /// Everything the body was given, in one list: the task's `args:` with any
  /// `\$all` and `\$each` already standing for what they name, then whatever
  /// the command line passed after `--`.
  ///
  /// **In place, not appended.** `\$all` is written where its members belong,
  /// so the order here is the order the file wrote.
  ///
  /// Already expanded, so a verb never touches the filesystem to find out what
  /// it was asked about — and **a verb is reached by `--` exactly as a process
  /// is**, which the three sources being one list is the whole statement of. A
  /// verb that wants to tell them apart cannot, and has not needed to.
  final List<String> args;

  /// The environment the body would see: this machine's, with top-level `env:`
  /// applied, without what the task's `env-unset:` names, and with its own
  /// `env:` and `env-paths:` applied over it — winning where they name the
  /// same variable.
  ///
  /// **Not the task's `env:` on its own**, which is what the name suggests and
  /// what this doc comment said until somebody read it beside the code. A verb
  /// that wants `PATH` finds it here; a verb that wants to know what the file
  /// declared cannot ask, and has not needed to.
  final Map<String, String> env;

  /// The repository root, absolute: the directory holding `xtask.yaml`.
  ///
  /// **Not [workingDirectory]**, which is where the task runs — `in:` moves
  /// that and leaves this alone. A set's member and an `in:` are relative to
  /// here; what a body is handed to act on where it runs — a `remove`
  /// argument, a program written with a separator — is read from
  /// [workingDirectory] instead. A verb that joins a member onto
  /// [workingDirectory] builds a path that is right only for a task without
  /// `in:`, and the example taught exactly that until the first project with
  /// a dozen such joins was read beside the code.
  final String root;

  /// Where the task runs, absolute: [root], or the `in:` under it — under
  /// `each:` with `in: \$each`, the member's own directory.
  final String workingDirectory;

  /// The file at [path] under [root], refused if the repository does not own
  /// it.
  ///
  /// **What every verb that touched a set's members wrote for itself**, and
  /// mostly wrote half of: joined onto [root] with the host's separator and
  /// nothing asked. [path] is read the way the file writes one — relative to
  /// the root, with `/` on every platform, so a member passes as it is — and
  /// an absolute path is allowed where it lands inside the root. A path that
  /// climbs out, or leads out through a link, ends the task with `2`, as
  /// `remove` answers on the same question.
  File file(String path) => File(_owned(path));

  /// The directory at [path] under [root], under [file]'s rules.
  Directory directory(String path) => Directory(_owned(path));

  String _owned(String path) =>
      verbPathUnderRoot(root, path) ??
      (throw RunFailure(ExitCode.invalidFile, verbPathLeavesRoot(path)));

  /// Where to write. A verb writing to `stdout` directly would bypass the
  /// grouping markers a folded CI log needs, so it is given a sink instead
  /// of finding one.
  final void Function(String line) log;

  /// [log] as a `StringSink`, for a library that writes to one — a logger, a
  /// formatter, anything taking a sink rather than a callback.
  ///
  /// **A verb handing such a library `stdout` writes past the engine**: under
  /// `-j` a task's output is collected and printed whole when it ends, and on
  /// a folding host each task is a section, and a line on `stdout` lands
  /// outside both. The first project to migrate wrote this adapter itself;
  /// the engine flushes it before each [log] line and each program [run]
  /// starts, so a partial line keeps its place, and when the verb returns,
  /// so a last one is not lost. [capture] shows nothing and flushes nothing;
  /// [tee] shows, and flushes as [run] does.
  final LogSink out;

  /// The member of `each:` this invocation is for, or null when there is none.
  ///
  /// **A verb under `each:` could not tell which member it was.** It ran once
  /// per member with the same arguments and a different working directory, and
  /// that was all it had; anything else it wanted to say about the member —
  /// name it in a message, derive a path from it — it could not, because it
  /// did not know one.
  final String? member;

  /// How a program is started on this verb's behalf. Use [run].
  final Future<int> Function(List<String> argv, {String? workingDirectory})
  start;

  /// Extended process-start callback supporting `env`, `unsetEnv`,
  /// `includeParentEnvironment`, `timeout`, and `stdin`.
  final StartProcess? startWith;

  /// How a program is found on this verb's behalf. Use [which].
  final String? Function(String name, {String? workingDirectory})? locate;

  /// Extended lookup callback supporting per-call environment overrides.
  final LocateExecutable? locateWith;

  /// How a program is run to the end with its output kept. Use [capture].
  final Future<Captured> Function(
    List<String> argv, {
    String? workingDirectory,
    Duration? timeout,
  })?
  collect;

  /// Extended capture callback supporting per-call env and stdin overrides.
  final CaptureProcess? collectWith;

  /// How a program is run to the end with its output kept and shown. Use
  /// [tee].
  final Future<Captured> Function(
    List<String> argv, {
    String? workingDirectory,
    Duration? timeout,
  })?
  relay;

  /// Extended tee callback supporting per-call env and stdin overrides.
  final CaptureProcess? relayWith;

  /// How a program is run for [cleanup]. The engine's starts it whether or not
  /// the run has been told to stop; a context built by hand without one sends
  /// [cleanup] where [capture] goes, with the same time limit.
  final CaptureProcess? cleanupWith;

  /// How long [cleanup] gives a program unless the verb says otherwise.
  static const defaultCleanupTimeout = Duration(seconds: 10);

  /// Runs [body] with a temporary scratch directory cleaned up on completion.
  ///
  /// For the duration of [body], paths inside that scratch directory are
  /// permitted as `workingDirectory:` in [run], [capture], [tee], and [which]
  /// even though it sits outside [root].
  ///
  /// [prefix] must be a flat name without path separators or `..`.
  Future<T> withScratchDir<T>(
    Future<T> Function(Directory dir) body, {
    String prefix = 'xtask_scratch_',
  }) async {
    if (prefix.contains('/') ||
        prefix.contains(r'\') ||
        prefix.contains('..')) {
      throw ArgumentError.value(
        prefix,
        'prefix',
        'must be a flat name without path separators or `..`',
      );
    }
    final directory = Directory.systemTemp.createTempSync(prefix);
    final raw = p.normalize(directory.path);
    String? real;
    try {
      real = directory.resolveSymbolicLinksSync();
    } on FileSystemException {
      real = null;
    }
    _scratchDirectories.add(raw);
    if (real != null) {
      _scratchDirectories.add(real);
    }
    try {
      return await body(directory);
    } finally {
      _scratchDirectories.remove(raw);
      if (real != null) {
        _scratchDirectories.remove(real);
      }
      if (directory.existsSync()) {
        try {
          directory.deleteSync(recursive: true);
        } on FileSystemException {
          // Best-effort cleanup of scratch files.
        }
      }
    }
  }

  /// Runs [argv] the way a `run:` body is run, and answers with its code.
  ///
  /// Logic goes in Dart, so a verb has to be able to run a program without
  /// losing what a `run:` body gets: the `PATH` walk, the `PATHEXT` rules, the
  /// refusal to hand `cmd.exe` a metacharacter through a batch shim, and the
  /// exit code that says a tool is missing rather than broken.
  ///
  /// [workingDirectory] is a path from the repository root (or inside an active
  /// [withScratchDir]), written the way the file writes one; left null it is
  /// the task's own, which under `each:` is already the member's.
  ///
  /// Per-call [env], [unsetEnv], and [includeParentEnvironment] customize the
  /// child's environment without dropping batch-shim checks or masking of
  /// startup `secret-env:` values (`secret-env:` stays startup-only);
  /// [timeout] kills an overrun child (answering 124); [stdin] supplies initial
  /// standard input text and closes the stream.
  Future<int> run(
    List<String> argv, {
    String? workingDirectory,
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
    Duration? timeout,
    String? stdin,
  }) => _run(
    argv,
    workingDirectory: workingDirectory,
    env: env,
    unsetEnv: unsetEnv,
    includeParentEnvironment: includeParentEnvironment,
    timeout: timeout,
    stdin: stdin,
  );

  /// The file [name] would start as, absolute, or `null` when nothing would.
  ///
  /// The lookup a `run:` body gets — `PATH`, `PATHEXT` on Windows, a name with
  /// a separator taken as a path from [workingDirectory], under [run]'s rules
  /// for it. A [workingDirectory] outside the repository (unless inside an
  /// active [withScratchDir]) is refused, as [run] refuses it.
  String? which(
    String name, {
    String? workingDirectory,
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
  }) => _find(
    name,
    workingDirectory: workingDirectory,
    env: env,
    unsetEnv: unsetEnv,
    includeParentEnvironment: includeParentEnvironment,
  );

  /// Gives back what the verb took — a keychain, an imported certificate, a
  /// tool's temporary directory — by running [argv] to the end, **after
  /// Ctrl-C too**, and answers with its exit code and output.
  ///
  /// [run], [capture] and [tee] start nothing once [isInterrupted] is true.
  /// This does, so it is for undoing and for nothing else: a program that
  /// does new work here is one Ctrl-C does not stop.
  ///
  /// Started as [capture] starts it: the same lookup, batch-file rule,
  /// environment options and directory rules. Nothing is shown; the verb
  /// reads the answer. **A program that cannot be started is an answer too**,
  /// not an exception, so that the cleanup steps after it still run: the code
  /// the table gives the refusal (`ExitCode.missingTool` for a name nothing
  /// answers to), with the reason in `stderr`.
  ///
  /// [timeout] always applies. A program still running at its end is stopped
  /// as any other is — asked, then made to — and the code is 124.
  ///
  /// The run waits for the verb, and so for this, before it answers. A second
  /// Ctrl-C does not make the engine stop the program or hurry it. At a
  /// terminal, though, Ctrl-C is sent to every program in the foreground,
  /// this one included: one that ends on it answers with a code that is not
  /// success, which the verb should report.
  Future<Captured> cleanup(
    List<String> argv, {
    String? workingDirectory,
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
    Duration timeout = defaultCleanupTimeout,
    String? stdin,
  }) {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
    return _cleanup(
      argv,
      workingDirectory: workingDirectory,
      env: env,
      unsetEnv: unsetEnv,
      includeParentEnvironment: includeParentEnvironment,
      timeout: timeout,
      stdin: stdin,
    );
  }

  /// Runs [argv] to the end and answers with its exit code and its output,
  /// [Captured] whole rather than streamed.
  ///
  /// Started as [run] starts it, with optional [env], [unsetEnv],
  /// [includeParentEnvironment], [timeout], and [stdin]. Standard input is
  /// closed once [stdin] (if any) is written.
  Future<Captured> capture(
    List<String> argv, {
    String? workingDirectory,
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
    Duration? timeout,
    String? stdin,
  }) => _capture(
    argv,
    workingDirectory: workingDirectory,
    env: env,
    unsetEnv: unsetEnv,
    includeParentEnvironment: includeParentEnvironment,
    timeout: timeout,
    stdin: stdin,
  );

  /// [capture], with stdout and stderr streamed line-by-line to [log] as they
  /// arrive — as [run] shows them, with [out] flushed first — while keeping
  /// both streams separate in [Captured].
  Future<Captured> tee(
    List<String> argv, {
    String? workingDirectory,
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
    Duration? timeout,
    String? stdin,
  }) => _tee(
    argv,
    workingDirectory: workingDirectory,
    env: env,
    unsetEnv: unsetEnv,
    includeParentEnvironment: includeParentEnvironment,
    timeout: timeout,
    stdin: stdin,
  );
}

/// A `StringSink` that hands each complete line to [log].
///
/// What is written without a trailing newline is held until the next newline
/// or [flush]. The engine flushes [VerbContext.out] before anything else
/// reaches the log and when the verb returns; a sink made by hand is flushed
/// by whoever made it.
final class LogSink implements StringSink {
  LogSink(this.log);

  /// Where each complete line goes.
  final void Function(String line) log;
  final _pending = StringBuffer();

  @override
  void write(Object? object) {
    final text = '$object';
    var start = 0;
    while (true) {
      final newline = text.indexOf('\n', start);
      if (newline < 0) {
        _pending.write(text.substring(start));
        return;
      }
      _pending.write(text.substring(start, newline));
      _emit();
      start = newline + 1;
    }
  }

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  /// Hands on what a last write left without a newline, if anything.
  void flush() {
    if (_pending.isEmpty) {
      return;
    }
    _emit();
  }

  /// The pending line, handed on and cleared.
  ///
  /// A `\r\n` ends a line as a `\n` does, as it does in what [VerbContext.tee]
  /// shows: a library that writes CRLF otherwise handed every line on with a
  /// `\r` on the end, which a terminal reads as "go back to the start".
  void _emit() {
    final line = '$_pending';
    _pending.clear();
    log(line.endsWith('\r') ? line.substring(0, line.length - 1) : line);
  }
}

/// Starting a process, as a seam.
///
/// **Injected, so a test never starts a toolchain.** Almost everything worth
/// asserting about execution — the order, the working directory, the
/// environment, what happens after a failure, which member of an `each:` was
/// reached — is about WHICH processes would start and with what, none of which
/// needs a real one. The one thing the fake cannot answer is whether a real
/// process streams, and that has its own test against a real one.
abstract interface class ProcessStarter {
  /// What a killed process answers with — `timeout(1)`'s number, so a shell
  /// wrapping xtask need not learn a new one. The engine still answers 1: a
  /// task that hung is a task that failed.
  static const timedOut = 124;

  /// What a process stopped because the run gave up, or because this process
  /// received a signal, answers with — a shell's number for SIGINT. Distinct
  /// from [timedOut] so a report can say which happened, and never a task
  /// failure: it was not allowed to finish.
  static const interrupted = 130;

  /// Runs [executable] with [arguments] and answers with its exit code.
  ///
  /// [environment] is **everything the child sees**, not an addition to this
  /// process's own: the engine has already built it from this machine's, and
  /// a variable missing from it is one `env-unset:` asked to be gone.
  ///
  /// Output goes straight through as it arrives, and is never buffered to
  /// the end, because a long test run has to be watchable.
  /// [timeout], where a task set one, is the starter's to enforce — not the
  /// caller's. Only whoever holds the process can kill it, and a deadline
  /// applied by waiting less would report a timeout while the process ran on.
  ///
  /// [until], where given, stops the process when it completes — the run
  /// having given up on an `interruptible:` task, or this process having
  /// received a signal — and the answer is then [interrupted]. The starter's
  /// for [timeout]'s reason.
  ///
  /// [output], when given, is where the body's own stdout and stderr go
  /// instead of straight through — **the one place that promise is
  /// deliberately not kept**, and only a run that asked to be parallel gives
  /// it. Two tasks writing to one terminal at once produce a transcript
  /// belonging to neither, and a section that folds lines from two tasks folds
  /// nothing; collecting each task's output and printing it whole is the price
  /// of running them together, and it is why parallelism is opt-in.
  ///
  /// When [interactive] is true and [stdin] / [output] are omitted, the child
  /// always inherits stdio directly for unbuffered terminal interaction.
  ///
  /// A child given [stdin] reads it from a pipe and cannot inherit, so what it
  /// writes is kept only where [output] is given, and is otherwise drained.
  Future<int> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
    required Map<String, String> environment,
    required bool runInShell,
    Duration? timeout,
    Future<void>? until,
    void Function(String line)? output,
    String? stdin,
    bool interactive = false,
  });

  /// Runs [executable] with [arguments] to the end, with its standard input
  /// closed after writing [stdin] if supplied, and answers with its code and
  /// each output stream whole.
  ///
  /// The one way a body's output is kept rather than shown: only a verb asks
  /// for it, through [VerbContext.capture], and only because it has to read
  /// what the program said. [timeout], where given, is enforced here, for
  /// [start]'s reason: only whoever holds the process can stop it.
  ///
  /// [echo], when given, is handed each line as it arrives as well — what
  /// [VerbContext.tee] is. The streams are kept whole either way.
  ///
  /// [until] is [start]'s: when it completes the program is stopped, and the
  /// code is the one [start] answers for a stop.
  Future<Captured> capture(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
    required Map<String, String> environment,
    required bool runInShell,
    Duration? timeout,
    Future<void>? until,
    void Function(String line)? echo,
    String? stdin,
  });
}
