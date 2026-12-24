// The example in `doc/../README.md` under "Build options`. `docs_test.dart` holds the page to the lines
// below the marker.
// --- example
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

Verb buildProdApk(AndroidApp app) => androidBuildApk(
  app,
  options: const FlutterBuildOptions(
    flavor: 'prod',
    target: 'lib/main_prod.dart',
    dartDefines: {'API_URL': 'https://api.example.com'},
    obfuscate: true,
    splitDebugInfo: 'build/symbols',
  ),
);
