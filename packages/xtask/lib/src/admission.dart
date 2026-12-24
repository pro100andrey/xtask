/// Whether a step of a plan may start: the walk's ordering rule, apart from the
/// walk so that it can be read and tested as a table.
library;

import 'graph.dart';
import 'model.dart';
import 'outcome.dart';

/// What the walk should do with one step of the plan, right now.
sealed class Admission {
  const Admission();
}

/// It may start, if the run has a place and its tokens are free.
final class Ready extends Admission {
  const Ready();
}

/// Nothing it waits on has failed, but not all of it has finished either.
final class NotYet extends Admission {
  const NotYet();
}

/// It will never run, and [why] is what the summary says about it.
final class SkipIt extends Admission {
  const SkipIt(this.why);

  final Skipped why;
}

/// It is not for this machine, and is passed over as though it had run.
///
/// Apart from [SkipIt] because the walk does the opposite with it: a task
/// skipped stops what needs it, and one passed over lets it go on.
final class PassOver extends Admission {
  const PassOver(this.why);

  final OffPlatform why;
}

/// Whether [step] may start, must be skipped, or is simply not ready.
///
/// The whole of the walk's ordering rule, and pure: it reads what has already
/// happened and touches neither the budget nor the tokens, so it can be
/// checked as a table rather than by running a plan.
///
/// A step may begin when everything it waits on has FINISHED, which is why the
/// plan's order decides only which of the ready ones begins first: the file's
/// cheap-before-slow is a preference here rather than a guarantee.
///
/// [givenUp] is the run having decided its answer: what has not started must
/// not start. What is running is left alone.
///
/// A task whose `platforms:` leave out [host] is passed over **where it would
/// have begun, and not before**: what it needs is waited for, and a failure
/// there is still the reason given. Passed over sooner, a dependent would go
/// on past a failure two steps back, because a task that is for another
/// platform says nothing about the ones it needs.
Admission admits(
  PlanStep step, {
  required Set<String> finished,
  required Set<String> stopped,
  required bool givenUp,
  required OperatingSystem host,
}) {
  // Named rather than dropped: a task that silently did not happen is
  // indistinguishable from one that passed.
  for (final need in step.task.needs) {
    if (stopped.contains(need)) {
      return SkipIt(NeedsStopped(need));
    }
  }
  final origin = step.continuationOf;
  // A publish that failed must not be announced anyway.
  if (origin != null && stopped.contains(origin)) {
    return SkipIt(FollowsStopped(origin));
  }
  if (givenUp) {
    return const SkipIt(RunStopped());
  }
  if (!step.task.needs.every(finished.contains) ||
      (origin != null && !finished.contains(origin))) {
    return const NotYet();
  }
  if (!step.task.isFor(host)) {
    return PassOver(OffPlatform(step.task.platforms));
  }
  return const Ready();
}
