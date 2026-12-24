// The example in `doc/vscode.md`. The engine's `docs_test.dart` holds the page
// to the lines between the markers.
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

Future<void> main(List<String> args) async {
  // --- example
  const extension = VsCodeExtension(directory: 'vscode');

  exitCode = await runXtask(
    args,
    verbs: {
      'ext-install': vsCodeInstall(extension),
      'ext-uninstall': vsCodeUninstall(extension),
      'profiles': vsCodeProfiles(extension),
    },
  );
  // --- end
}
