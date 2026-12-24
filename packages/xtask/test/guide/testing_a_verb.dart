// The test of a verb in `doc/dart-verbs.md`. `docs_test.dart` holds the page to
// the lines between the markers.
// --- example
import 'package:test/test.dart';
import 'package:xtask/testing.dart';
import 'package:xtask/xtask.dart';

void main() {
  test('release refuses a dirty tree', () async {
    final verb = RecordingVerbContext(
      root: '.',
      args: ['1.2.0'],
      script: (call) => switch (call.argv) {
        ['git', 'status', ...] => answer(stdout: ' M pubspec.yaml\n'),
        _ => null,
      },
    );

    expect(await release(verb.context), ExitCode.taskFailed);
    expect(verb.calls, hasLength(1)); // nothing was tagged
  });
}
// --- end

/// The verb under test, standing for the project's own.
Future<int> release(VerbContext context) async {
  final status = await context.capture(['git', 'status', '--porcelain']);
  return status.stdout.isEmpty ? ExitCode.success : ExitCode.taskFailed;
}
