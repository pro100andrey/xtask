import 'dart:async';

import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/common/polling.dart';

import 'support/verb_context.dart';

void main() {
  VerbContext makeContext({
    required List<String> logs,
    bool Function()? isInterrupted,
    Future<void>? interrupted,
  }) => testContext(
    root: '/tmp',
    logs: logs,
    isInterrupted: isInterrupted,
    interrupted: interrupted,
  );

  group('pollUntil', () {
    test(
      'returns succeeded result and deduplicates pending progress logs',
      () async {
        final logs = <String>[];
        final sleeps = <Duration>[];
        final attempts = <int>[];

        final result = await pollUntil<String>(
          makeContext(logs: logs),
          waits: const [
            Duration.zero,
            Duration(seconds: 5),
            Duration(seconds: 10),
          ],
          sleep: (delay) async => sleeps.add(delay),
          label: 'notarization',
          check: (attempt) async {
            attempts.add(attempt);
            return switch (attempt) {
              1 ||
              2 => const PollResult<String>.pending(message: 'in progress'),
              _ => const PollResult<String>.succeeded(
                'submission-123',
                message: 'accepted',
              ),
            };
          },
        );

        expect(result.outcome, PollOutcome.succeeded);
        expect(result.isSucceeded, isTrue);
        expect(result.value, 'submission-123');
        expect(result.timedOut, isFalse);
        expect(result.interrupted, isFalse);
        expect(attempts, [1, 2, 3]);
        expect(sleeps, const [
          Duration.zero,
          Duration(seconds: 5),
          Duration(seconds: 10),
        ]);
        expect(logs, [
          'waiting for notarization — up to 15 s',
          '  in progress',
          '✓ notarization: accepted',
        ]);
      },
    );

    test('stops immediately on PollOutcome.failed', () async {
      final logs = <String>[];
      var calls = 0;

      final result = await pollUntil<String>(
        makeContext(logs: logs),
        waits: const [
          Duration.zero,
          Duration(seconds: 5),
          Duration(seconds: 10),
        ],
        sleep: (_) async {},
        label: 'App Store build',
        check: (attempt) async {
          calls++;
          if (attempt == 1) {
            return const PollResult<String>.failed(message: 'invalid binary');
          }
          return const PollResult<String>.succeeded('unreachable');
        },
      );

      expect(calls, 1);
      expect(result.isFailed, isTrue);
      expect(result.message, 'invalid binary');
      expect(logs.last, '✗ App Store build: invalid binary');
    });

    test('returns timedOut pending result after exhausting waits', () async {
      final logs = <String>[];
      var calls = 0;

      final result = await pollUntil<int>(
        makeContext(logs: logs),
        waits: const [Duration(seconds: 1), Duration(seconds: 2)],
        sleep: (_) async {},
        check: (_) async {
          calls++;
          return const PollResult<int>.pending(message: 'still processing');
        },
      );

      expect(calls, 2);
      expect(result.outcome, PollOutcome.pending);
      expect(result.timedOut, isTrue);
      expect(result.interrupted, isFalse);
      expect(result.message, 'still processing');
      expect(
        logs,
        isEmpty,
        reason: 'pending progress is only logged when label is set',
      );
    });

    test('handles empty waits and rejects negative waits', () async {
      final logs = <String>[];
      var calls = 0;
      final empty = await pollUntil<int>(
        makeContext(logs: logs),
        waits: const [],
        check: (_) async {
          calls++;
          return const PollResult<int>.succeeded(1);
        },
      );
      expect(calls, 0);
      expect(empty.outcome, PollOutcome.pending);
      expect(empty.timedOut, isTrue);

      await expectLater(
        pollUntil<int>(
          makeContext(logs: logs),
          waits: const [Duration(seconds: -1)],
          check: (_) async => const PollResult<int>.succeeded(1),
        ),
        throwsArgumentError,
      );
    });

    test(
      'cancels real Timer sleep immediately when context is interrupted',
      () async {
        final logs = <String>[];
        var stopped = false;
        final interrupt = Completer<void>();

        final stopwatch = Stopwatch()..start();
        Timer(const Duration(milliseconds: 25), () {
          stopped = true;
          interrupt.complete();
        });

        var calls = 0;
        final result = await pollUntil<String>(
          makeContext(
            logs: logs,
            isInterrupted: () => stopped,
            interrupted: interrupt.future,
          ),
          waits: const [Duration(hours: 1)],
          label: 'long poll',
          check: (_) async {
            calls++;
            return const PollResult<String>.succeeded('should not run');
          },
        );
        stopwatch.stop();

        expect(calls, 0);
        expect(result.outcome, PollOutcome.pending);
        expect(result.interrupted, isTrue);
        expect(result.timedOut, isFalse);
        expect(
          stopwatch.elapsed,
          lessThan(const Duration(seconds: 2)),
          reason: 'interrupt must cancel sleep immediately',
        );
      },
    );

    test('stops when interrupted during check or injected sleep', () async {
      final logs = <String>[];
      var stopped = false;
      final interrupt = Completer<void>();

      // Interruption during injected never-ending sleep.
      Timer(const Duration(milliseconds: 20), () {
        stopped = true;
        interrupt.complete();
      });
      final sleptResult = await pollUntil<String>(
        makeContext(
          logs: logs,
          isInterrupted: () => stopped,
          interrupted: interrupt.future,
        ),
        waits: const [Duration(seconds: 30)],
        sleep: (_) => Completer<void>().future,
        check: (_) async => const PollResult<String>.succeeded('no'),
      );
      expect(sleptResult.interrupted, isTrue);

      // Interruption triggered inside check().
      stopped = false;
      final result2 = await pollUntil<String>(
        makeContext(logs: logs, isInterrupted: () => stopped),
        waits: const [Duration.zero, Duration.zero],
        sleep: (_) async {},
        check: (_) async {
          stopped = true;
          return const PollResult<String>.succeeded('late');
        },
      );
      expect(result2.interrupted, isTrue);
      expect(result2.isSucceeded, isFalse);
    });

    test(
      'detaches interrupt listener in finally and tolerates errored interrupt '
      'futures without leaking zone errors',
      () async {
        final logs = <String>[];
        final sharedInterrupt = Completer<void>();
        final ctx = makeContext(
          logs: logs,
          interrupted: sharedInterrupt.future,
        );

        // Multiple short delays share one long-lived interrupted future.
        for (var i = 0; i < 5; i++) {
          await cancellableDelay(ctx, const Duration(milliseconds: 1));
          await cancellableDelay(
            ctx,
            const Duration(milliseconds: 1),
            sleep: (_) async {},
          );
        }

        // Completing the shared future with an error later must not crash the
        // zone or trigger stale callbacks.
        sharedInterrupt.completeError(StateError('late interrupt error'));
        await Future<void>.delayed(const Duration(milliseconds: 10));
      },
    );

    test('interrupted before it starts, announces no wait and reports the '
        'interruption even with no attempt to make', () async {
      final logs = <String>[];
      final context = makeContext(logs: logs, isInterrupted: () => true);

      for (final waits in const [
        [Duration.zero],
        <Duration>[],
      ]) {
        final result = await pollUntil<String>(
          context,
          waits: waits,
          label: 'processing',
          check: (_) async => fail('nothing is left to check'),
        );
        expect(result.interrupted, isTrue);
        expect(result.timedOut, isFalse);
      }
      expect(logs, isEmpty);
    });
  });
}
