/// What a verb does with what was given after `--`.
library;

import 'package:xtask/xtask.dart';

/// `2`, said, where a verb that takes nothing after `--` was given something;
/// null where it was not. Ignoring it would run the verb as if what was asked
/// had been done.
int? refusedArgs(VerbContext context) {
  if (context.args.isEmpty) {
    return null;
  }
  context.log(
    'this verb takes no arguments, and was given `${context.args.join(' ')}`; '
    'take them out of `args:` or from after `--`',
  );
  return ExitCode.invalidFile;
}
