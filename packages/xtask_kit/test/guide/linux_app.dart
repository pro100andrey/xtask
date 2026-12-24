// The examples in `doc/linux-app.md`. The engine's `docs_test.dart` holds the
// page to the lines between the markers.
import 'package:xtask_kit/xtask_kit.dart';

// --- example
const app = LinuxApp(
  binary: 'myapp',
  applicationId: 'dev.example.myapp',
  bundle: 'dist/myapp',
  desktopEntry: 'linux/packaging/dev.example.myapp.desktop',
  contents: ['myapp', 'lib', 'data'],
);
// --- end

LinuxApp adopting() {
  // --- example
  const app = LinuxApp(
    // ...
    // --- hidden
    binary: 'myapp',
    applicationId: 'dev.example.myapp',
    bundle: 'build/linux/x64/release/bundle',
    desktopEntry: 'linux/packaging/dev.example.myapp.desktop',
    // --- shown
    adopt: EarlierInstall(linked: true, files: ['BUILD']),
  );
  // --- end
  return app;
}
