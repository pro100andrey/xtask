import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const androidApp = AndroidApp(
  packageName: 'com.example.myapp',
  keystore: AndroidKeystoreConfig.env(),
);

const playTarget = GooglePlayTarget(
  packageName: 'com.example.myapp',
  auth: ServiceAccountPlayAuth.env(),
  // The internal track, unless `track:` names another.
  releaseNotes: ChangelogReleaseNotes(),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'build-aab': androidBuildBundle(androidApp),
      'ship-android': googlePlayUpload(
        target: playTarget,
        bundlePath: 'build/app/outputs/bundle/release/app-release.aab',
      ),
    },
  );
}
