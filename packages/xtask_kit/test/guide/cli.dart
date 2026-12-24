// The examples in `doc/cli.md`. The engine's `docs_test.dart` holds the page to
// the lines between the markers.
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

Future<void> installing(List<String> args) async {
  // --- example
  const cli = DartCli(
    name: 'mytool',
    bundles: ['build/cli/bundle', 'build/server/bundle'],
    commands: {'mytool': 'mytool', 'mytool-server': 'server'},
  );

  exitCode = await runXtask(
    args,
    verbs: {'install': cliInstall(cli), 'uninstall': cliUninstall(cli)},
  );
  // --- end
}

DartCli withForbiddenLibraries() {
  // --- example
  const cli = DartCli(
    // ...
    // --- hidden
    name: 'mytool',
    bundles: ['build/cli/bundle'],
    commands: {'mytool': 'mytool'},
    // --- shown
    forbiddenLibraries: {
      'build/cli/bundle': ['libmodel.so', 'libmodel.dylib', 'model.dll'],
    },
  );
  // --- end
  return cli;
}

// --- example
Future<int> stamp(VerbContext context, CliPlaces places) async {
  File(p.join(places.bin, 'BUILD')).writeAsStringSync('built from source\n');
  return 0;
}

const cli = DartCli(
  // ...
  // --- hidden
  name: 'mytool',
  bundles: ['build/cli/bundle'],
  commands: {'mytool': 'mytool'},
  // --- shown
  afterInstall: stamp,
);
// --- end

// --- example
Future<int> forget(
  VerbContext context,
  CliPlaces places,
  Uninstalled outcome,
) async {
  if (outcome == Uninstalled.removed) {
    // forget the key that names the tool
  }
  return 0;
}
