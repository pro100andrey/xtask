// The example in `doc/versions.md`. The engine's `docs_test.dart` holds the
// page to the lines between the markers.
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

Future<void> main(List<String> args) async {
  // --- example
  const packages = ['packages/my_pkg'];

  exitCode = await runXtask(
    args,
    verbs: {
      'check-versions': checkVersions(packages: packages),
      'bump': bumpVersions(packages: packages, updateChangelog: true),
      'no-drift': (context) => assertFilesUnchanged(
        context,
        const ['packages/my_pkg/pubspec.yaml'],
        () => context.run(['dart', 'analyze', '--fatal-infos']),
      ),
    },
  );
  // --- end
}
