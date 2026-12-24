// The quick start in `README.md`. `docs_test.dart` of the engine holds the page
// to the lines below the marker.
// --- example
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

const app = LinuxApp(
  binary: 'myapp',
  applicationId: 'dev.example.myapp',
  bundle: 'build/linux/x64/release/bundle',
  desktopEntry: 'linux/packaging/dev.example.myapp.desktop',
  requires: ['lib/libapp.so'],
  icons: IconTree('linux/packaging/icons/hicolor'),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'install': linuxAppInstall(app),
      'uninstall': linuxAppUninstall(app),
    },
  );
}
