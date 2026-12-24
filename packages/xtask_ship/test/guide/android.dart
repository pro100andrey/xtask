// The example in `doc/android.md`. `packages/xtask/test/docs_test.dart` holds
// the page to the lines below the marker.
// --- example
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const androidApp = AndroidApp(
  packageName: 'com.example.myapp',
  keystore: AndroidKeystoreConfig.env(),
);

/// Every CI run gets a version code of its own.
const buildNumber = EnvBuildNumber('GITHUB_RUN_NUMBER');

const playTarget = GooglePlayTarget(
  packageName: 'com.example.myapp',
  auth: ServiceAccountPlayAuth.env(),
  track: PlayTrack.beta,
  status: PlayReleaseStatus.inProgress,
  userFraction: 0.1,
  releaseNotes: ChangelogReleaseNotes(),
  mappingFile: 'build/app/outputs/mapping/release/mapping.txt',
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'build-aab': androidBuildBundle(
        androidApp,
        buildNumber: buildNumber,
        options: const FlutterBuildOptions(
          obfuscate: true,
          splitDebugInfo: 'build/symbols',
        ),
      ),
      'build-apk': androidBuildApk(androidApp, buildNumber: buildNumber),
      'ship-android': googlePlayUpload(
        target: playTarget,
        bundlePath: 'build/app/outputs/bundle/release/app-release.aab',
      ),
    },
  );
}
