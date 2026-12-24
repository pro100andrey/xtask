// The loop in `README.md`. `docs_test.dart` holds the page to the lines below
// the marker.
// The body of the loop stays on one line, as short as the page can be.
// ignore_for_file: always_put_control_body_on_new_line
import 'dart:io';

import 'package:xtask/xtask.dart';

// --- example
Future<void> main(List<String> args) async {
  exitCode = await runXtask(args, verbs: {'regen': regen});
}

Future<int> regen(VerbContext context) async {
  for (final proto in context.args) {
    final code = await context.run(['protoc', '--dart_out=lib', proto]);
    if (code != 0) return code;
  }
  return 0;
}
