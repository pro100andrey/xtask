/// What a verb is handed by the engine: the `VerbContext` of one body, and how
/// each program the verb asks for is looked up, refused and started.
///
/// Apart from the walk, which it takes nothing from: what a verb starts holds
/// no place of its own, takes no token and records no outcome.
library;

import 'dart:io' show ProcessException;

import 'package:path/path.dart' as p;

import 'bodies.dart';
import 'boundary.dart';
import 'budget.dart';
import 'context.dart';
import 'errors.dart';
import 'executables.dart';
import 'exit_codes.dart';

/// Runs the verbs of one run.
final class VerbHost {
  VerbHost({required this.bodies, required this.starter, this.interruption});

  /// What the run's tasks come to on this machine: the root and the resolver
  /// a verb's programs are held to.
  final BodyResolver bodies;

  final ProcessStarter starter;

  /// Where a signal this process receives is told to the run, if anywhere.
  final Interruption? interruption;

  /// The signal this process received, or null while there has been none.
  ({int number, String name})? get _signal => interruption?.signal;

  /// A verb, handed the context the engine owes it, with its [VerbContext.out]
  /// flushed however it ends — and before anything else reaches the log.
  ///
  /// **Before, as well as after.** A partial line held in `out` belongs ahead
  /// of whatever is written next: a `log` line, or the output of a program
  /// the verb starts. Flushed only at the end, `out.write('building… ')`
  /// followed by `run(...)` printed the program's output first and the
  /// sentence introducing it last.
  Future<int> run(
    ResolvedVerb body,
    Verb implementation, {
    required void Function(String line) relay,
    required bool live,
  }) {
    final out = LogSink(relay);
    void log(String line) {
      out.flush();
      relay(line);
    }

    late final VerbContext context;

    Future<int> runProcess(
      List<String> argv, {
      String? workingDirectory,
      Map<String, String>? env,
      Iterable<String>? unsetEnv,
      bool includeParentEnvironment = true,
      Duration? timeout,
      String? stdin,
    }) async {
      final (
        :executable,
        :arguments,
        :directory,
        :environment,
        :runInShell,
      ) = _prepareForVerb(
        body,
        argv,
        workingDirectory,
        env: env,
        unsetEnv: unsetEnv,
        includeParentEnvironment: includeParentEnvironment,
        scratchDirectories: activeScratchDirectories(context),
      );
      out.flush();
      // Not started at all once the run has been told to stop: a verb that
      // runs a program per file would otherwise start each one only to have it
      // stopped at once.
      if (_signal != null) {
        return ProcessStarter.interrupted;
      }
      return starter.start(
        executable,
        arguments,
        workingDirectory: directory,
        environment: environment,
        runInShell: runInShell,
        timeout: timeout,
        until: interruption?.reached,
        output: (live && stdin == null) ? null : relay,
        stdin: stdin,
      );
    }

    Future<Captured> captureProcess(
      List<String> argv, {
      required bool echo,
      String? workingDirectory,
      Map<String, String>? env,
      Iterable<String>? unsetEnv,
      bool includeParentEnvironment = true,
      Duration? timeout,
      String? stdin,
    }) async {
      final (
        :executable,
        :arguments,
        :directory,
        :environment,
        :runInShell,
      ) = _prepareForVerb(
        body,
        argv,
        workingDirectory,
        env: env,
        unsetEnv: unsetEnv,
        includeParentEnvironment: includeParentEnvironment,
        scratchDirectories: activeScratchDirectories(context),
      );
      if (echo) {
        out.flush();
      }
      if (_signal != null) {
        return _capturedNothing;
      }
      return starter.capture(
        executable,
        arguments,
        workingDirectory: directory,
        environment: environment,
        runInShell: runInShell,
        timeout: timeout,
        until: interruption?.reached,
        echo: echo ? relay : null,
        stdin: stdin,
      );
    }

    String? locateExecutable(
      String name, {
      String? workingDirectory,
      Map<String, String>? env,
      Iterable<String>? unsetEnv,
      bool includeParentEnvironment = true,
    }) {
      final resolver = _verbResolver(
        body,
        env: env,
        unsetEnv: unsetEnv,
        includeParentEnvironment: includeParentEnvironment,
      ).resolver;
      final directory = _verbDirectory(
        body,
        workingDirectory,
        scratchDirectories: activeScratchDirectories(context),
      );
      return resolver.resolve(name, from: directory);
    }

    // Apart from `captureProcess` in the two things it must not do: give up
    // once the run has been told to stop, and be stopped by that.
    Future<Captured> cleanupProcess(
      List<String> argv, {
      String? workingDirectory,
      Map<String, String>? env,
      Iterable<String>? unsetEnv,
      bool includeParentEnvironment = true,
      Duration? timeout,
      String? stdin,
    }) async {
      try {
        final (
          :executable,
          :arguments,
          :directory,
          :environment,
          :runInShell,
        ) = _prepareForVerb(
          body,
          argv,
          workingDirectory,
          env: env,
          unsetEnv: unsetEnv,
          includeParentEnvironment: includeParentEnvironment,
          scratchDirectories: activeScratchDirectories(context),
        );
        return await starter.capture(
          executable,
          arguments,
          workingDirectory: directory,
          environment: environment,
          runInShell: runInShell,
          timeout: timeout,
          stdin: stdin,
        );
      } on RunFailure catch (refusal) {
        return (exitCode: refusal.code, stdout: '', stderr: refusal.message);
      } on ProcessException catch (failure) {
        // Its message alone: the arguments, which the whole text repeats, are
        // where a password is.
        return (
          exitCode: ExitCode.taskFailed,
          stdout: '',
          stderr:
              'task `${body.task.name}`: `${argv.first}` could not be '
              'started: ${failure.message}',
        );
      }
    }

    context = VerbContext(
      args: body.arguments,
      env: body.environment,
      root: bodies.root,
      workingDirectory: body.workingDirectory,
      log: log,
      out: out,
      member: body.member,
      isInterrupted: () => _signal != null,
      interrupted: interruption?.reached,
      start: runProcess,
      startWith: runProcess,
      collect: (argv, {workingDirectory, timeout}) => captureProcess(
        argv,
        workingDirectory: workingDirectory,
        timeout: timeout,
        echo: false,
      ),
      collectWith:
          (
            argv, {
            workingDirectory,
            env,
            unsetEnv,
            includeParentEnvironment = true,
            timeout,
            stdin,
          }) => captureProcess(
            argv,
            workingDirectory: workingDirectory,
            env: env,
            unsetEnv: unsetEnv,
            includeParentEnvironment: includeParentEnvironment,
            timeout: timeout,
            stdin: stdin,
            echo: false,
          ),
      relay: (argv, {workingDirectory, timeout}) => captureProcess(
        argv,
        workingDirectory: workingDirectory,
        timeout: timeout,
        echo: true,
      ),
      relayWith:
          (
            argv, {
            workingDirectory,
            env,
            unsetEnv,
            includeParentEnvironment = true,
            timeout,
            stdin,
          }) => captureProcess(
            argv,
            workingDirectory: workingDirectory,
            env: env,
            unsetEnv: unsetEnv,
            includeParentEnvironment: includeParentEnvironment,
            timeout: timeout,
            stdin: stdin,
            echo: true,
          ),
      cleanupWith: cleanupProcess,
      locate: locateExecutable,
      locateWith: locateExecutable,
    );

    // `Future.sync`, so a verb that throws before it returns a future is
    // flushed too.
    return Future.sync(() => implementation(context)).whenComplete(out.flush);
  }

  ({ExecutableResolver resolver, Map<String, String> environment})
  _verbResolver(
    Resolved body, {
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
  }) {
    final customEnv = env != null && env.isNotEmpty;
    final customUnset = unsetEnv != null && unsetEnv.isNotEmpty;
    final customized = customEnv || customUnset || !includeParentEnvironment;
    if (!customized) {
      return (resolver: bodies.resolver, environment: body.environment);
    }
    final windows = bodies.resolver.windows;
    final environment = mergeEnvironment(
      includeParentEnvironment ? body.environment : const {},
      unset: unsetEnv ?? const [],
      set: env ?? const {},
      windows: windows,
    );
    bool touchesSearchEnv(String name) {
      final folded = windows ? name.toUpperCase() : name;
      return folded == 'PATH' || (windows && folded == 'PATHEXT');
    }

    final changesSearchEnv =
        !includeParentEnvironment ||
        (customEnv && env.keys.any(touchesSearchEnv)) ||
        (customUnset && unsetEnv.any(touchesSearchEnv));
    if (!changesSearchEnv) {
      return (resolver: bodies.resolver, environment: environment);
    }
    final lookupEnv = mergeEnvironment(
      includeParentEnvironment ? bodies.resolver.environment : const {},
      unset: unsetEnv ?? const [],
      set: env ?? const {},
      windows: windows,
    );
    return (
      resolver: bodies.resolver.withEnvironment(lookupEnv),
      environment: environment,
    );
  }

  /// A program a verb asked for, resolved the way a `run:` body is.
  ///
  /// Refused in the same words a `run:` body is refused with — a name nothing
  /// on `PATH` answers to is still code 3, because "the toolchain is not
  /// installed" and "the code is broken" still reach different people. One
  /// place for [VerbContext.run], [VerbContext.capture] and [VerbContext.tee],
  /// so they cannot come to disagree about what may start.
  ({
    String executable,
    List<String> arguments,
    String directory,
    Map<String, String> environment,
    bool runInShell,
  })
  _prepareForVerb(
    Resolved body,
    List<String> argv,
    String? written, {
    Map<String, String>? env,
    Iterable<String>? unsetEnv,
    bool includeParentEnvironment = true,
    Set<String> scratchDirectories = const {},
  }) {
    if (argv.isEmpty) {
      throw RunFailure(
        ExitCode.invalidFile,
        'verb of task `${body.task.name}` asked to run nothing',
      );
    }
    final directory = _verbDirectory(
      body,
      written,
      scratchDirectories: scratchDirectories,
    );
    final (:resolver, :environment) = _verbResolver(
      body,
      env: env,
      unsetEnv: unsetEnv,
      includeParentEnvironment: includeParentEnvironment,
    );
    final executable = resolver.resolve(argv.first, from: directory);
    if (executable == null) {
      throw RunFailure(
        ExitCode.missingTool,
        'task `${body.task.name}`: '
        '${resolver.missingToolMessage(argv.first, from: directory)}',
      );
    }
    final arguments = argv.skip(1).toList();
    final runInShell = resolver.needsShell(executable);
    if (runInShell) {
      refuseShellMetacharacters(body.task.name, executable, arguments);
    }
    return (
      executable: executable,
      arguments: arguments,
      directory: directory,
      environment: environment,
      runInShell: runInShell,
    );
  }

  /// Where a verb's own process starts, refusing what the root does not own.
  ///
  /// Relative to the repository root, as every other path in the file is, and
  /// asked the boundary: `p.join` walks straight up a `..`. Paths inside an
  /// active [VerbContext.withScratchDir] are permitted for its duration. Code 2
  /// rather than 1, for the reason `remove` answers 2 on the same question — a
  /// path outside the repository is the project being wrong about what it owns.
  String _verbDirectory(
    Resolved body,
    String? written, {
    Set<String> scratchDirectories = const {},
  }) {
    if (written == null) {
      return body.workingDirectory;
    }
    final where = verbDirectoryUnderRoot(bodies.root, written);
    if (where != null) {
      return where;
    }
    if (p.isAbsolute(written)) {
      for (final scratch in scratchDirectories) {
        if (verbDirectoryUnderRoot(scratch, written) case final allowed?) {
          return allowed;
        }
      }
    }
    throw RunFailure(
      ExitCode.invalidFile,
      verbDirectoryLeavesRoot(task: body.task.name, written: written),
    );
  }
}

/// What a verb's capture answers once the run has been told to stop: what a
/// capture stopped part-way answers, with nothing captured.
const Captured _capturedNothing = (
  exitCode: ProcessStarter.interrupted,
  stdout: '',
  stderr: '',
);
