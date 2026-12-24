// The example in `README.md`. `packages/xtask/test/docs_test.dart` holds the
// page to the lines below the marker.
// --- example
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

Verb uploadAndReport(GooglePlayTarget target, String bundlePath) =>
    (context) async {
      try {
        final result = await uploadToGooglePlay(
          context,
          target: target,
          bundlePath: bundlePath,
        );
        context.log('version code ${result.versionCode} is uploaded');
        return ExitCode.success;
      } on ShipException catch (error) {
        context.log(error.message);
        return error.exitCode;
      }
    };
