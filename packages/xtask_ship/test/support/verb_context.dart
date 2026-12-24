import 'dart:async';

import 'package:xtask/testing.dart';
import 'package:xtask/xtask.dart';

export 'package:xtask/testing.dart' show VerbCall, VerbCallKind, answer;

/// The [VerbContext] a test of this package hands to what it tests.
///
/// It has every callback a run's context has, so nothing under test can take a
/// path only a hand-built context would reach. The programs are answered by
/// [script]. What it does not answer succeeds if it was run for its exit code;
/// one whose output was asked for fails with a [StateError], as nobody expected
/// it. Only `git ls-files` says by itself that the file is not tracked.
///
/// [RecordingVerbContext] answers, and its callbacks are handed on to a context
/// of this function's own, because it keeps its own log and its own
/// interruption: here the log goes into the test's [logs], and the test decides
/// with [isInterrupted] and [interrupted] when Ctrl-C arrives.
///
/// [which] answers [VerbContext.which]; without it every program is found under
/// the name asked for.
VerbContext testContext({
  required String root,
  List<String> args = const [],
  Map<String, String> env = const {},
  List<String>? logs,
  FutureOr<Captured?> Function(VerbCall call)? script,
  String? Function(String name)? which,
  bool Function()? isInterrupted,
  Future<void>? interrupted,
}) {
  final programs = RecordingVerbContext(
    root: root,
    which: which ?? (name) => name,
    script: (call) async => await script?.call(call) ?? _unremarkable(call),
  ).context;

  return VerbContext(
    args: args,
    env: env,
    root: root,
    workingDirectory: root,
    log: (logs ?? <String>[]).add,
    isInterrupted: isInterrupted,
    interrupted: interrupted,
    startWith: programs.startWith,
    collect: programs.collect,
    collectWith: programs.collectWith,
    relay: programs.relay,
    relayWith: programs.relayWith,
    cleanupWith: programs.cleanupWith,
    locate: programs.locate,
    locateWith: programs.locateWith,
  );
}

Captured? _unremarkable(VerbCall call) => switch (call.argv) {
  ['git', ...final rest] when rest.contains('ls-files') => answer(exitCode: 1),
  _ when call.kind == VerbCallKind.run => answer(),
  _ => null,
};

/// A [testContext] script from callbacks shaped as a context's own: [startWith]
/// answers what is run for its exit code, and [collectWith] what is captured,
/// relayed or given back through `cleanup`. Either left out leaves those calls
/// unanswered.
FutureOr<Captured?> Function(VerbCall call) answerWith({
  StartProcess? startWith,
  CaptureProcess? collectWith,
}) => (call) async {
  final env = call.env.isEmpty ? null : call.env;
  final unsetEnv = call.unsetEnv.isEmpty ? null : call.unsetEnv;
  if (call.kind == VerbCallKind.run) {
    if (startWith == null) {
      return null;
    }
    return answer(
      exitCode: await startWith(
        call.argv,
        workingDirectory: call.workingDirectory,
        env: env,
        unsetEnv: unsetEnv,
        includeParentEnvironment: call.includeParentEnvironment,
        timeout: call.timeout,
        stdin: call.stdin,
      ),
    );
  }
  return collectWith?.call(
    call.argv,
    workingDirectory: call.workingDirectory,
    env: env,
    unsetEnv: unsetEnv,
    includeParentEnvironment: call.includeParentEnvironment,
    timeout: call.timeout,
    stdin: call.stdin,
  );
};
