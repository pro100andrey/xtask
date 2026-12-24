/// The one way a function of this package becomes a verb.
library;

import 'package:xtask/xtask.dart';

import 'common/errors.dart';

/// The `do:` form of [body], a verb named [name].
///
/// [name] takes [maxArguments] positional command-line arguments at most, none
/// unless given. More are refused with [ExitCode.invalidFile] before [body]
/// runs; [body] reads the ones there are from [VerbContext.args], and says
/// itself what it needs of them.
///
/// A [ShipException] thrown by [body] is logged and its exit code is the
/// verb's answer, and [body] returning is [ExitCode.success].
///
/// Nothing else is caught. Any other error is a bug or a failure nobody
/// foresaw: it leaves the verb, and the engine fails the task with the error
/// and its stack trace.
Verb shipVerb(
  String name,
  Future<void> Function(VerbContext context) body, {
  int maxArguments = 0,
}) => (context) async {
  if (context.args.length > maxArguments) {
    context.log(
      maxArguments == 0
          ? '$name takes no positional CLI arguments; configure options in '
                'xtask.dart'
          : '$name takes at most $maxArguments positional CLI '
                '${maxArguments == 1 ? 'argument' : 'arguments'}, got '
                '${context.args.length}',
    );
    return ExitCode.invalidFile;
  }
  try {
    await body(context);
    return ExitCode.success;
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }
};
