// The examples in `doc/package-tests.md`. The engine's `docs_test.dart` holds
// the page to the lines between the markers.
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

Future<void> oneRunner(List<String> args) async {
  // --- example
  exitCode = await runXtask(args, verbs: {'tests': packageTests()});
  // --- end
}

Future<void> withIntegration(List<String> args) async {
  // --- example
  exitCode = await runXtask(
    args,
    verbs: {
      'tests': packageTests(),
      'integration': packageTests(allowNoTests: true),
    },
  );
  // --- end
}
