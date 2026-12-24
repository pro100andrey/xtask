/// A [VerbContext] for a verb's own test: it starts nothing, records what the
/// verb asked for and answers from a script.
///
/// Apart from `xtask.dart`, so an entry point does not import it by accident,
/// and free of any test framework, so a project uses it with its own.
library;

import 'dart:async';

import 'src/context.dart';
import 'src/exit_codes.dart';

/// Which of the context's methods a [VerbCall] came through.
enum VerbCallKind {
  /// [VerbContext.run] or [VerbContext.start].
  run,

  /// [VerbContext.capture].
  capture,

  /// [VerbContext.tee].
  tee,

  /// [VerbContext.cleanup].
  cleanup,
}

/// One program a verb asked for.
final class VerbCall {
  VerbCall._(
    this.kind,
    this.argv, {
    required this.workingDirectory,
    required this.env,
    required this.unsetEnv,
    required this.includeParentEnvironment,
    required this.timeout,
    required this.stdin,
  });

  final VerbCallKind kind;

  /// The program and its arguments.
  final List<String> argv;

  /// As the verb gave it: a path from the repository root, or null for the
  /// task's own.
  final String? workingDirectory;

  /// The variables given for this call alone, empty when there were none.
  final Map<String, String> env;

  /// The variables this call asked to go without.
  final List<String> unsetEnv;

  final bool includeParentEnvironment;
  final Duration? timeout;

  /// What would have been written to the program's standard input.
  final String? stdin;
}

/// What a script answers a call with. Of [VerbContext.run] only [exitCode]
/// reaches the verb.
Captured answer({
  int exitCode = ExitCode.success,
  String stdout = '',
  String stderr = '',
}) => (exitCode: exitCode, stdout: stdout, stderr: stderr);

/// A [context] to hand a verb, and what the verb did with it.
///
/// ```dart
/// final verb = RecordingVerbContext(
///   root: repo.path,
///   script: (call) => switch (call.argv) {
///     ['git', 'status', ...] => answer(stdout: ' M pubspec.yaml\n'),
///     ['git', 'push', ...] => answer(exitCode: ExitCode.taskFailed),
///     _ => null,
///   },
/// );
/// final code = await release(verb.context);
/// ```
///
/// [context] has every callback the engine's has, so a verb that asks whether
/// one is there is answered as it would be in a run.
final class RecordingVerbContext {
  /// `script` answers each call, and null from it means it has nothing for
  /// this one: `otherwise` answers then, and without an `otherwise` the call
  /// fails with a [StateError] — a command nobody expected must not look like
  /// one that succeeded. It may be asynchronous, to write the file the real
  /// program would have written.
  ///
  /// `which` answers [VerbContext.which]; without it, asking is a
  /// [StateError] too, since "not found" is an answer a verb acts on.
  RecordingVerbContext({
    required String root,
    String? workingDirectory,
    List<String> args = const [],
    Map<String, String> env = const {},
    String? member,
    this._script,
    this._otherwise,
    this._which,
  }) {
    context = VerbContext(
      args: args,
      env: env,
      root: root,
      workingDirectory: workingDirectory ?? root,
      member: member,
      log: logged.add,
      isInterrupted: () => _interrupted.isCompleted,
      interrupted: _interrupted.future,
      startWith: _start,
      collect: (argv, {workingDirectory, timeout}) => _record(
        VerbCallKind.capture,
        argv,
        workingDirectory: workingDirectory,
        timeout: timeout,
      ),
      collectWith: _keeping(VerbCallKind.capture),
      relay: (argv, {workingDirectory, timeout}) => _record(
        VerbCallKind.tee,
        argv,
        workingDirectory: workingDirectory,
        timeout: timeout,
      ),
      relayWith: _keeping(VerbCallKind.tee),
      cleanupWith: _keeping(VerbCallKind.cleanup),
      locate: (name, {workingDirectory}) => _locate(name),
      locateWith:
          (
            name, {
            workingDirectory,
            env,
            unsetEnv,
            includeParentEnvironment = true,
          }) => _locate(name),
    );
  }

  final FutureOr<Captured?> Function(VerbCall call)? _script;
  final Captured? _otherwise;
  final String? Function(String name)? _which;
  final _interrupted = Completer<void>();

  /// What the verb under test is handed.
  late final VerbContext context;

  /// Every program asked for through `run`, `capture` or `tee`, in order,
  /// whatever was answered.
  final List<VerbCall> calls = [];

  /// Every program asked for through [VerbContext.cleanup], in order, apart
  /// from [calls]: what a verb gives back is asserted apart from what it did.
  final List<VerbCall> cleanups = [];

  /// Every line logged. A line written to [VerbContext.out] without a newline
  /// arrives only when it is flushed, which the engine does and a test has to.
  final List<String> logged = [];

  /// Tells the verb to stop, as Ctrl-C does: [VerbContext.isInterrupted] turns
  /// true and [VerbContext.interrupted] completes. Calls are still answered by
  /// the script, [VerbContext.cleanup]'s among them.
  void interrupt() {
    if (!_interrupted.isCompleted) {
      _interrupted.complete();
    }
  }

  Future<int> _start(
    List<String> argv, {
    String? workingDirectory,
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
    Duration? timeout,
    String? stdin,
  }) async => (await _record(
    VerbCallKind.run,
    argv,
    workingDirectory: workingDirectory,
    env: env,
    unsetEnv: unsetEnv,
    includeParentEnvironment: includeParentEnvironment,
    timeout: timeout,
    stdin: stdin,
  )).exitCode;

  CaptureProcess _keeping(VerbCallKind kind) =>
      (
        argv, {
        workingDirectory,
        env,
        unsetEnv,
        includeParentEnvironment = true,
        timeout,
        stdin,
      }) => _record(
        kind,
        argv,
        workingDirectory: workingDirectory,
        env: env,
        unsetEnv: unsetEnv,
        includeParentEnvironment: includeParentEnvironment,
        timeout: timeout,
        stdin: stdin,
      );

  Future<Captured> _record(
    VerbCallKind kind,
    List<String> argv, {
    String? workingDirectory,
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
    Duration? timeout,
    String? stdin,
  }) async {
    // Copies: a verb may go on to change the list it passed.
    final call = VerbCall._(
      kind,
      List.unmodifiable(argv),
      workingDirectory: workingDirectory,
      env: Map.unmodifiable(env ?? const {}),
      unsetEnv: List.unmodifiable(unsetEnv ?? const []),
      includeParentEnvironment: includeParentEnvironment,
      timeout: timeout,
      stdin: stdin,
    );
    (kind == VerbCallKind.cleanup ? cleanups : calls).add(call);
    return await _script?.call(call) ??
        _otherwise ??
        (throw StateError(
          'nothing is scripted to answer `${argv.join(' ')}`; answer it in '
          '`script`, or give `otherwise`',
        ));
  }

  String? _locate(String name) {
    final which = _which;
    if (which == null) {
      throw StateError(
        'nothing is scripted to answer `which` for `$name`; give `which`',
      );
    }
    return which(name);
  }
}
