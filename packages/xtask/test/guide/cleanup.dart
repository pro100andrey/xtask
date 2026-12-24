// The cleanup example in `doc/dart-verbs.md`. `docs_test.dart` holds the page
// to the lines below the marker.
import 'package:xtask/xtask.dart';

// --- example
Future<int> sign(VerbContext context) async {
  await context.capture([
    'security',
    'create-keychain',
    '-p',
    '',
    'ci.keychain',
  ]);
  try {
    return await context.run([
      'codesign',
      '--keychain',
      'ci.keychain',
      'App.app',
    ]);
  } finally {
    final given = await context.cleanup(
      ['security', 'delete-keychain', 'ci.keychain'],
    );
    if (given.exitCode != ExitCode.success) {
      context.log('warning: ci.keychain was not deleted: ${given.stderr}');
    }
  }
}
