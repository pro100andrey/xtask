/// Bounded, interruption-aware polling loops for store processing, Apple
/// notarization, and release status checks.
library;

import 'dart:async';

import 'package:xtask/xtask.dart';

import 'common/cancel.dart';

/// Outcome of a single polling attempt.
enum PollOutcome {
  /// Still in progress; continue polling if budget remains.
  pending,

  /// Reached a successful terminal state.
  succeeded,

  /// Reached a failed terminal state; stop polling immediately.
  failed,
}

/// Result of a single polling check or of [pollUntil].
final class PollResult<T> {
  /// Creates a [PollOutcome.pending] result.
  const PollResult.pending({
    this.message,
    this.timedOut = false,
    this.interrupted = false,
  }) : outcome = PollOutcome.pending,
       value = null;

  /// Creates a [PollOutcome.succeeded] result carrying [value].
  const PollResult.succeeded(this.value, {this.message})
    : outcome = PollOutcome.succeeded,
      timedOut = false,
      interrupted = false;

  /// Creates a [PollOutcome.failed] result with an optional diagnostic
  /// [message].
  const PollResult.failed({this.message})
    : outcome = PollOutcome.failed,
      value = null,
      timedOut = false,
      interrupted = false;

  /// Terminal or in-progress status.
  final PollOutcome outcome;

  /// Value produced when [outcome] is [PollOutcome.succeeded].
  final T? value;

  /// Optional human-readable progress or failure detail.
  final String? message;

  /// Whether [pollUntil] exhausted its `waits` budget while still pending.
  final bool timedOut;

  /// Whether [pollUntil] stopped early due to [VerbContext.isInterrupted].
  final bool interrupted;

  /// Whether [outcome] is [PollOutcome.succeeded].
  bool get isSucceeded => outcome == PollOutcome.succeeded;

  /// Whether [outcome] is [PollOutcome.failed].
  bool get isFailed => outcome == PollOutcome.failed;

  /// Whether [outcome] is [PollOutcome.pending].
  bool get isPending => outcome == PollOutcome.pending;

  @override
  String toString() =>
      'PollResult.${outcome.name}'
      '${message == null ? '' : '($message)'}';
}

/// Sleeps for [delay] unless [context] is interrupted first.
///
/// Cancels the underlying [Timer] immediately when [VerbContext.interrupted]
/// completes. When [sleep] is provided, delegates to it and still races against
/// [VerbContext.interrupted] for positive delays.
Future<void> cancellableDelay(
  VerbContext context,
  Duration delay, {
  Future<void> Function(Duration delay)? sleep,
}) async {
  if (context.isInterrupted) {
    return;
  }
  if (sleep != null) {
    if (delay > Duration.zero) {
      final completer = Completer<void>();
      unawaited(
        sleep(delay).then(
          (_) {
            if (!completer.isCompleted) {
              completer.complete();
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!completer.isCompleted) {
              completer.completeError(error, stackTrace);
            }
          },
        ),
      );
      final slot = CancelSlot(() {
        if (!completer.isCompleted) {
          completer.complete();
        }
      });
      attachCancelListener(context.interrupted, slot);
      try {
        await completer.future;
      } finally {
        slot.clear();
      }
    } else {
      await sleep(delay);
    }
    return;
  }
  if (delay <= Duration.zero) {
    return;
  }
  final completer = Completer<void>();
  final timer = Timer(delay, () {
    if (!completer.isCompleted) {
      completer.complete();
    }
  });
  final slot = CancelSlot(() {
    timer.cancel();
    if (!completer.isCompleted) {
      completer.complete();
    }
  });
  attachCancelListener(context.interrupted, slot);
  try {
    await completer.future;
  } finally {
    timer.cancel();
    slot.clear();
  }
}

/// Polls [check] on a bounded schedule defined by [waits], stopping immediately
/// on success, terminal failure, or [VerbContext.isInterrupted].
///
/// Runs at most `waits.length` attempts (`attempt` starts at `1`), waiting
/// `waits[attempt - 1]` before each attempt (pass `Duration.zero` as the first
/// wait to probe immediately).
///
/// When [label] is given, logs the initial wait budget, deduplicated pending
/// messages, and terminal success/failure notices via [VerbContext.log].
Future<PollResult<T>> pollUntil<T>(
  VerbContext context, {
  required List<Duration> waits,
  required Future<PollResult<T>> Function(int attempt) check,
  Future<void> Function(Duration delay)? sleep,
  String? label,
}) async {
  for (final delay in waits) {
    if (delay < Duration.zero) {
      throw ArgumentError.value(
        delay,
        'waits',
        'poll wait durations must not be negative',
      );
    }
  }
  if (context.isInterrupted) {
    return PollResult<T>.pending(
      message: label == null
          ? 'polling interrupted'
          : 'interrupted while waiting for $label',
      interrupted: true,
    );
  }
  if (waits.isEmpty) {
    return PollResult<T>.pending(
      message: label == null
          ? 'polling timed out'
          : 'timed out waiting for $label',
      timedOut: true,
    );
  }

  if (label != null) {
    final total = waits.fold(Duration.zero, (sum, d) => sum + d);
    context.log('waiting for $label — up to ${_formatSpan(total)}');
  }

  String? lastLogged;
  String? lastPendingMessage;
  for (var i = 0; i < waits.length; i++) {
    final attempt = i + 1;
    if (context.isInterrupted) {
      return PollResult<T>.pending(
        message: label == null
            ? 'polling interrupted'
            : 'interrupted while waiting for $label',
        interrupted: true,
      );
    }
    await cancellableDelay(context, waits[i], sleep: sleep);
    if (context.isInterrupted) {
      return PollResult<T>.pending(
        message: label == null
            ? 'polling interrupted'
            : 'interrupted while waiting for $label',
        interrupted: true,
      );
    }

    final result = await check(attempt);
    if (context.isInterrupted) {
      return PollResult<T>.pending(
        message: label == null
            ? 'polling interrupted'
            : 'interrupted while waiting for $label',
        interrupted: true,
      );
    }
    switch (result.outcome) {
      case PollOutcome.succeeded:
        if (label != null) {
          final detail = result.message;
          context.log(
            detail == null || detail.isEmpty ? '✓ $label' : '✓ $label: $detail',
          );
        }
        return result;
      case PollOutcome.failed:
        if (label != null) {
          final detail = result.message;
          context.log(
            detail == null || detail.isEmpty ? '✗ $label' : '✗ $label: $detail',
          );
        }
        return result;
      case PollOutcome.pending:
        final message = result.message;
        if (message != null && message.isNotEmpty) {
          lastPendingMessage = message;
          if (label != null && message != lastLogged) {
            context.log('  $message');
            lastLogged = message;
          }
        }
    }
  }

  return PollResult<T>.pending(
    message:
        lastPendingMessage ??
        (label == null ? 'polling timed out' : 'timed out waiting for $label'),
    timedOut: true,
  );
}

String _formatSpan(Duration span) {
  final minutes = span.inMinutes;
  final seconds = span.inSeconds % 60;
  return [
    if (minutes > 0) '$minutes min',
    if (seconds > 0 || minutes == 0) '$seconds s',
  ].join(' ');
}
