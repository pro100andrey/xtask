/// `package:xtask/testing.dart`: what a project's verb tests are built on.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:xtask/testing.dart';
import 'package:xtask/xtask.dart';

void main() {
  final root = Directory.current.path;

  test('records what each call asked for', () async {
    final verb = RecordingVerbContext(root: root, otherwise: answer());
    final argv = ['tool', 'a'];
    await verb.context.run(
      argv,
      workingDirectory: 'sub',
      env: {'A': '1'},
      unsetEnv: ['B'],
      includeParentEnvironment: false,
      timeout: const Duration(seconds: 3),
      stdin: 'in',
    );
    argv.add('later');
    await verb.context.capture(['read']);
    await verb.context.tee(['show'], stdin: 'x');
    await verb.context.start(['narrow']);

    expect(
      [for (final call in verb.calls) (call.kind, call.argv.join(' '))],
      [
        (VerbCallKind.run, 'tool a'),
        (VerbCallKind.capture, 'read'),
        (VerbCallKind.tee, 'show'),
        (VerbCallKind.run, 'narrow'),
      ],
    );
    final first = verb.calls.first;
    expect(first.workingDirectory, 'sub');
    expect(first.env, {'A': '1'});
    expect(first.unsetEnv, ['B']);
    expect(first.includeParentEnvironment, isFalse);
    expect(first.timeout, const Duration(seconds: 3));
    expect(first.stdin, 'in');
    final second = verb.calls[1];
    expect(second.workingDirectory, isNull);
    expect(second.env, isEmpty);
    expect(second.includeParentEnvironment, isTrue);
  });

  test(
    'answers from the script, and from `otherwise` where it has nothing',
    () async {
      final verb = RecordingVerbContext(
        root: root,
        script: (call) => switch (call.argv) {
          ['git', ...] => answer(stdout: 'out', stderr: 'err'),
          ['fail'] => answer(exitCode: ExitCode.taskFailed),
          _ => null,
        },
        otherwise: answer(stdout: 'other'),
      );
      expect(await verb.context.capture(['git', 'status']), (
        exitCode: ExitCode.success,
        stdout: 'out',
        stderr: 'err',
      ));
      expect(await verb.context.run(['fail']), ExitCode.taskFailed);
      expect((await verb.context.tee(['x'])).stdout, 'other');
    },
  );

  test('a command nobody scripted fails, and is still recorded', () async {
    final verb = RecordingVerbContext(root: root, script: (_) => null);
    final names = throwsA(
      isA<StateError>().having((e) => e.message, 'message', contains('`rm x`')),
    );
    await expectLater(verb.context.run(['rm', 'x']), names);
    await expectLater(verb.context.capture(['rm', 'x']), names);
    await expectLater(verb.context.tee(['rm', 'x']), names);
    expect(verb.calls, hasLength(3));
  });

  test('`which` answers from its own script, and fails without one', () {
    final verb = RecordingVerbContext(
      root: root,
      which: (name) => name == 'git' ? '/bin/git' : null,
    );
    expect(verb.context.which('git'), '/bin/git');
    expect(verb.context.which('gh', env: {'A': '1'}), isNull);
    expect(
      () => RecordingVerbContext(root: root).context.which('git'),
      throwsStateError,
    );
  });

  test('has every callback a run gives, which a verb may ask about', () {
    final context = RecordingVerbContext(root: root).context;
    expect(
      [
        context.startWith,
        context.locate,
        context.locateWith,
        context.collect,
        context.collectWith,
        context.relay,
        context.relayWith,
      ],
      everyElement(isNotNull),
    );
  });

  test('is interrupted when told to be', () async {
    final verb = RecordingVerbContext(root: root);
    expect(verb.context.isInterrupted, isFalse);
    final stopped = verb.context.interrupted;
    verb
      ..interrupt()
      ..interrupt();
    expect(verb.context.isInterrupted, isTrue);
    await stopped;
  });

  test('passes on the rest of what a verb is given', () {
    final verb = RecordingVerbContext(
      root: root,
      args: ['one'],
      env: {'K': 'v'},
      member: 'm',
    );
    verb.context.log('line');
    expect(verb.context.args, ['one']);
    expect(verb.context.env, {'K': 'v'});
    expect(verb.context.member, 'm');
    expect(verb.context.workingDirectory, root);
    expect(verb.logged, ['line']);
  });

  test('records `cleanup` apart, and answers it from the script after '
      '`interrupt` too', () async {
    final verb = RecordingVerbContext(
      root: root,
      script: (call) => answer(stdout: call.argv.first),
    );
    await verb.context.capture(['take']);
    verb.interrupt();
    final given = await verb.context.cleanup(['give', 'back'], env: {'A': '1'});

    expect(given.stdout, 'give');
    expect([for (final call in verb.calls) call.argv.first], ['take']);
    final cleanup = verb.cleanups.single;
    expect(cleanup.kind, VerbCallKind.cleanup);
    expect(cleanup.argv, ['give', 'back']);
    expect(cleanup.env, {'A': '1'});
    expect(cleanup.timeout, VerbContext.defaultCleanupTimeout);
  });
}
