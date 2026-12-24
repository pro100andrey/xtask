/// Printing what a run would do, without doing it — `--dry-run`.
library;

import 'bodies.dart';
import 'boundary.dart';
import 'errors.dart';
import 'exit_codes.dart';
import 'graph.dart';
import 'outcome.dart';
import 'primitives.dart';
import 'report/describe.dart';
import 'sets.dart';
import 'unchanged.dart';

/// Prints [plan] and everything in it, and runs nothing.
///
/// A plan and a resolution — the same resolution a run uses, which is why what
/// it prints is what will happen rather than a second reading of the file.
///
/// The answer is the exit code the run would give, not a separate vocabulary:
/// a program nothing answers to is still 3, an unknown verb still 2, a missing
/// `env-required` still 1, and a failure inside a `then:` still a continuation
/// failure.
///
/// [bodies] is handed in rather than built, so there is one construction of
/// "what will happen" and a parameter cannot be added to only one of them.
Future<int> dryRun({
  required Plan plan,
  required BodyResolver bodies,
  required void Function(String line) log,
}) async {
  // The order, before anything that can fail to resolve. A plan whose second
  // task names a program this machine has not got is exactly when somebody
  // wants to see the order, and printing it afterwards would print nothing.
  log('plan: ${plan.names.join(', ')}');

  // Where the run refuses it: before any step, by the same call and in the
  // same words. Not a continuation's 4 even for a task in a `then:`, because
  // the run that refuses it has run no body yet.
  final expander = SetExpander(root: bodies.root);
  for (final step in plan.steps) {
    if (step.task.unchanged == null || !step.task.isFor(bodies.resolver.os)) {
      continue;
    }
    try {
      unchangedReach(expander, step.task, bodies.sets);
    } on RunFailure catch (failure) {
      log('error: ${failure.message}');
      return failure.code;
    }
  }

  for (final step in plan.steps) {
    // Not resolved: the run would not look for its program or its variables
    // on this machine, so a dry run that refused for their absence would be
    // describing a run that does not happen.
    if (!step.task.isFor(bodies.resolver.os)) {
      log(
        '${step.task.name}: skipped — '
        '${OffPlatform(step.task.platforms).sentence}',
      );
      continue;
    }
    final List<Resolved> resolved;
    try {
      resolved = bodies.resolveTask(step.task);
    } on RunFailure catch (failure) {
      // **Not yet is not the same as wrong.** A task whose set another task
      // produces cannot be resolved before that task has run, and a dry run
      // that answered 2 about it would call a working file broken.
      //
      // Asked of the type rather than of the exit code: a boundary violation
      // and an unknown verb share the code and are not premature. The
      // original reason is still printed, so nothing is hidden.
      if (failure is NotYetFailure) {
        log('${step.task.name}: cannot be resolved yet — ${failure.message}');
        continue;
      }
      log('error: ${failure.message}');
      // The same code the run would answer with, including the third outcome:
      // a body that would have succeeded and a continuation that would not.
      return step.isContinuation ? ExitCode.continuationFailed : failure.code;
    }

    if (resolved.isEmpty) {
      log(nothingToRun(step.task.name));
    }
    for (final body in resolved) {
      describe(body).forEach(log);
      final deletion = _wouldDelete(body, root: bodies.root);
      deletion.lines.forEach(log);
      // **Where the run would stop.** A `do: remove` the run refuses is not a
      // block to print and walk past: the plan below it is a plan that will
      // never be reached, and printing it as though it would be is the thing
      // this mode exists not to do.
      if (deletion.refused) {
        // The code the run would give, including the third outcome — the same
        // question the resolution failure above asks. A `remove` refused
        // inside a `then:` fails as a continuation, and answering 2 here
        // would be this mode disagreeing with the run it describes.
        return step.isContinuation
            ? ExitCode.continuationFailed
            : ExitCode.invalidFile;
      }
    }
    if (step.task.unchanged case final set?) {
      // Under the task rather than under a body: the comparison is made once,
      // when the task has ended, whatever its members were.
      log(keepsUnchanged(step.task.name, set));
    }
  }

  return ExitCode.success;
}

/// What a `do: remove` block would actually delete, under the block itself.
///
/// **The engine ships one verb and it deletes recursively.** `describe` shows
/// what a body was given, which for every other body is the whole of what will
/// happen — a `run:` prints the argv the child gets. For this one the argument
/// is a pattern, so the block said `do remove build/**` and left the reader to
/// guess what that is on their tree. Naming the verb here rather than in
/// `describe` is deliberate: a failure prints `describe` too, and reading the
/// filesystem while reporting a failure is not something a report may do.
///
/// Capped, because a clean tree can hold thousands and a plan is meant to be
/// read.
({List<String> lines, bool refused}) _wouldDelete(
  Resolved body, {
  required String root,
}) {
  if (body is! ResolvedVerb || body.verb != removeVerbName) {
    return (lines: const [], refused: false);
  }
  // Read from where the body runs, which is the directory printed on the
  // `in` line just above these: a plan whose two lines disagree is worse than
  // no plan, and this is the operation a reader checks line by line.
  final would = removeWouldDelete(
    body.arguments,
    root: root,
    base: body.workingDirectory,
  );
  if (would.refused case final refusal?) {
    // In the run's own words, and in the run's own place: a `remove` aimed
    // outside the repository is not harmless, and "nothing of these is on
    // disk" would say it is.
    return (lines: ['error: $refusal'], refused: true);
  }
  final paths = would.paths;
  if (paths.isEmpty) {
    // Said out loud. Silence here reads as "nothing was worked out", and the
    // answer — there is nothing there, which `remove` makes fine — is the one a
    // person running `clean` twice needs.
    return (
      lines: const [
        '  del  nothing of these is on disk, which is not an error',
      ],
      refused: false,
    );
  }
  const shown = 10;
  return (
    refused: false,
    lines: [
      for (final path in paths.take(shown)) '  del  $path',
      if (paths.length > shown) '  del  … and ${paths.length - shown} more',
    ],
  );
}
