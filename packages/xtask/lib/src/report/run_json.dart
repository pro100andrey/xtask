/// A run as `--report` writes it.
library;

import '../outcome.dart';

/// The shape `--report` writes, counted: a reader that knows version 1 knows
/// every field a version 1 report can have.
///
/// **Raised when a field changes meaning or goes away, not when one is
/// added.** A reader is told to pass over a field it does not know, so a new
/// one breaks nobody; a `result` that came to mean something else would
/// break every reader quietly, which is what the number is for.
const reportVersion = 1;

/// The report `--report` writes for a run of [task], as JSON values.
///
/// [code] is what the run answered, and null while it has not: a report
/// written during the run says it is not complete, so that one left behind
/// by a run that was cut off cannot be read as a run that ended. [refusal]
/// is what refused the run when it never began, which is when [run] is null.
/// [task] is null for a command line refused before it named one.
///
/// Fields are left out where they have nothing to say rather than written as
/// null, the way a reader in any language finds easiest to ask about them.
Map<String, Object?> runReport(
  String? task,
  RunSoFar? run, {
  int? code,
  String? refusal,
}) {
  Map<String, Object?> row(String key, Ended ended) => {
    key: ended.name,
    'result': ended.result.written,
    'seconds': ?_seconds(ended.took),
    'code': ?ended.code,
    'why': ?ended.why,
    if (ended.narrowed case (:final kept, :final of))
      'narrowed': {'kept': kept, 'of': of},
    if (ended.members.isNotEmpty)
      'members': [for (final member in ended.members) row('member', member)],
  };
  return {
    'version': reportVersion,
    'task': ?task,
    'complete': code != null,
    'code': ?code,
    'seconds': ?_seconds(run?.took),
    'why': ?refusal,
    'tasks': [
      for (final ended in run?.tasks ?? const <Ended>[]) row('task', ended),
    ],
  };
}

/// Seconds, to the millisecond: what a program compares, where `asTime` is
/// what a person reads.
double? _seconds(Duration? took) =>
    took == null ? null : took.inMilliseconds / 1000;
