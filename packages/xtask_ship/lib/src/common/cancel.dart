/// Cancelling work when a verb is interrupted.
library;

import 'dart:async';

import 'package:xtask/xtask.dart';

/// Detachable cancellation callback holder used to attach listeners to
/// long-lived futures (such as [VerbContext.interrupted]) without retaining
/// outer closure frames after an operation completes.
final class CancelSlot {
  /// Creates a [CancelSlot] wrapping the given cancellation callback.
  CancelSlot(this._callback);

  void Function()? _callback;

  /// Invokes and clears the registered callback, if still active.
  void trigger() {
    final callback = _callback;
    _callback = null;
    callback?.call();
  }

  /// Detaches the registered callback so referenced objects can be collected.
  void clear() {
    _callback = null;
  }
}

/// Attaches [slot] to [cancelFuture] from a top-level scope so the closure
/// registered on [cancelFuture] captures only [slot] and never retains caller
/// locals once [CancelSlot.clear] runs.
///
/// Errors completing [cancelFuture] are absorbed and treated as cancellation so
/// an errored cancel future never leaks as an unhandled zone error.
void attachCancelListener(Future<void> cancelFuture, CancelSlot slot) {
  unawaited(
    cancelFuture.then<void>(
      (_) => slot.trigger(),
      onError: (Object _, StackTrace _) => slot.trigger(),
    ),
  );
}
