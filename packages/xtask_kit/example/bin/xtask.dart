import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'check-versions': checkVersions(
        packages: ['.'],
        extraFiles: [VersionFile.dartConst('lib/version.dart')],
      ),
    },
  );
}
