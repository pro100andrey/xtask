/// What a hand-built [VerbContext] holds and says.
///
/// A verb reads the callbacks — `context.collect != null` — to learn what it
/// was given, so which of them are null is part of the contract, and so are
/// the sentences a test that left one out is answered with.
library;

import 'package:test/test.dart';
import 'package:xtask/xtask.dart';

void main() {
  Future<int> narrowStart(
    List<String> argv, {
    String? workingDirectory,
  }) async => ExitCode.success;

  VerbContext bare() => VerbContext(
    args: const [],
    env: const {},
    root: '/r',
    workingDirectory: '/r',
    log: (_) {},
    start: narrowStart,
  );

  test('a callback that was not given is null, whatever else was', () {
    final narrow = bare();
    expect(narrow.start, narrowStart);
    expect(narrow.startWith, isNull);
    expect(narrow.locate, isNull);
    expect(narrow.locateWith, isNull);
    expect(narrow.collect, isNull);
    expect(narrow.collectWith, isNull);
    expect(narrow.relay, isNull);
    expect(narrow.relayWith, isNull);

    Future<Captured> kept(
      List<String> argv, {
      String? workingDirectory,
      Map<String, String>? env,
      Iterable<String>? unsetEnv,
      bool includeParentEnvironment = true,
      Duration? timeout,
      String? stdin,
    }) async => (exitCode: ExitCode.success, stdout: '', stderr: '');
    final wide = VerbContext(
      args: const [],
      env: const {},
      root: '/r',
      workingDirectory: '/r',
      log: (_) {},
      start: narrowStart,
      collectWith: kept,
      relayWith: kept,
    );
    expect(wide.collectWith, kept);
    expect(wide.relayWith, kept);
    expect(wide.collect, isNull);
    expect(wide.relay, isNull);
    expect(wide.startWith, isNull);
  });

  Matcher says(String message) =>
      throwsA(isA<StateError>().having((e) => e.message, 'message', message));

  test('and a call that needs one says which, in these words', () async {
    final context = bare();

    await expectLater(
      context.run(['a'], stdin: 'x'),
      says(
        'this VerbContext was built without `startWith`, so per-call '
        '`env`/`unsetEnv`/`includeParentEnvironment`/`timeout`/`stdin` '
        'cannot be applied; the engine always gives one, and a test using '
        'them has to as well',
      ),
    );
    expect(
      () => context.which('a', env: const {'A': '1'}),
      says(
        'this VerbContext was built without `locateWith`, so per-call '
        'environment overrides on `which` cannot be applied',
      ),
    );
    expect(
      () => context.which('a'),
      says(
        'this VerbContext was built without `locate`, so `which` cannot '
        'answer; the engine always gives one, and a test calling `which` has '
        'to as well',
      ),
    );
    for (final (call, verb, narrow) in [
      (context.capture, 'capture', 'collect'),
      (context.tee, 'tee', 'relay'),
    ]) {
      await expectLater(
        call(['a'], stdin: 'x'),
        says(
          'this VerbContext was built without `${narrow}With`, so per-call '
          '`env`/`unsetEnv`/`includeParentEnvironment`/`stdin` cannot be '
          'applied',
        ),
      );
      await expectLater(
        call(['a']),
        says(
          'this VerbContext was built without `$narrow`, so `$verb` cannot '
          'run anything; the engine always gives one, and a test calling '
          '`$verb` has to as well',
        ),
      );
    }
  });

  test(
    'empty overrides are no overrides, so the narrow one is enough',
    () async {
      final asked = <String?>[];
      final context = VerbContext(
        args: const [],
        env: const {},
        root: '/r',
        workingDirectory: '/r',
        log: (_) {},
        start: narrowStart,
        locate: (name, {workingDirectory}) {
          asked.add(workingDirectory);
          return name;
        },
      );
      expect(
        context.which('a', workingDirectory: 'd', env: {}, unsetEnv: []),
        'a',
      );
      expect(await context.run(['a'], env: {}, unsetEnv: []), ExitCode.success);
      expect(asked, ['d']);
    },
  );

  group('`cleanup` on a context built by hand', () {
    Future<Captured> done(String stdout) async =>
        (exitCode: ExitCode.success, stdout: stdout, stderr: '');

    VerbContext context({
      CaptureProcess? collectWith,
      CaptureProcess? cleanupWith,
      Future<Captured> Function(
        List<String> argv, {
        String? workingDirectory,
        Duration? timeout,
      })?
      collect,
    }) => VerbContext(
      args: const [],
      env: const {},
      root: '/r',
      workingDirectory: '/r',
      log: (_) {},
      start: narrowStart,
      collect: collect,
      collectWith: collectWith,
      cleanupWith: cleanupWith,
    );

    test('goes where `capture` goes, with a time limit', () async {
      final limits = <Duration?>[];
      final narrow = context(
        collect: (argv, {workingDirectory, timeout}) {
          limits.add(timeout);
          return done('collected');
        },
      );
      expect((await narrow.cleanup(['a'])).stdout, 'collected');
      expect(
        (await narrow.cleanup([
          'a',
        ], timeout: const Duration(seconds: 1))).stdout,
        'collected',
      );
      expect(limits, [
        VerbContext.defaultCleanupTimeout,
        const Duration(seconds: 1),
      ]);
    });

    test('goes to `cleanupWith` where there is one', () async {
      final given = context(
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) => done('captured'),
        cleanupWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) => done('cleaned'),
      );
      expect((await given.cleanup(['a'])).stdout, 'cleaned');
    });

    test('says what it lacks rather than doing nothing', () async {
      await expectLater(
        context().cleanup(['a']),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('`cleanup`'), contains('`collect`')),
          ),
        ),
      );
    });

    test('refuses a limit that is none', () {
      expect(
        () => context().cleanup(['a'], timeout: Duration.zero),
        throwsArgumentError,
      );
    });
  });
}
