@TestOn('!windows')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/src/replace.dart' show deleteMarkLast;
import 'package:xtask_kit/xtask_kit.dart';

void main() {
  late Directory root;
  late List<String> said;

  VerbContext context() => VerbContext(
    args: const [],
    env: const {},
    root: root.path,
    workingDirectory: root.path,
    log: said.add,
    start: (argv, {workingDirectory}) async => (await Process.run(
      argv.first,
      argv.skip(1).toList(),
      workingDirectory: workingDirectory,
    )).exitCode,
  );

  String source(String name) {
    final file = File(p.join(root.path, 'build', name))
      ..createSync(recursive: true)
      ..writeAsStringSync(name);
    return file.path;
  }

  /// A directory under [path] whose contents cannot be removed — what an
  /// earlier install leaves where a person made part of it read-only.
  void lockedInside(String path) {
    final directory = Directory(p.join(path, 'locked'))
      ..createSync(recursive: true);
    File(p.join(directory.path, 'kept')).writeAsStringSync('kept');
    Process.runSync('chmod', ['555', directory.path]);
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_kit_replace_');
    said = [];
  });

  // Recursive, because the swap moves a locked directory to `.old`, where the
  // path [lockedInside] made no longer is.
  tearDown(() {
    Process.runSync('chmod', ['-R', 'u+w', root.path]);
    root.deleteSync(recursive: true);
  });

  String into() => p.join(root.path, 'installed');

  test(
    'a swap that succeeded is a success, though the earlier copy stays',
    () async {
      expect(
        await replaceDirectory(
          context(),
          sources: [source('v1')],
          into: into(),
          owner: 'test',
        ),
        ExitCode.success,
      );
      lockedInside(into());

      expect(
        await replaceDirectory(
          context(),
          sources: [source('v2')],
          into: into(),
          owner: 'test',
        ),
        ExitCode.success,
      );
      expect(File(p.join(into(), 'v2')).existsSync(), isTrue);
      expect(said.last, contains('${into()}.old'));
    },
  );

  test(
    'a leftover it cannot clear is a refusal before anything is copied',
    () async {
      lockedInside('${into()}.old');

      expect(
        await replaceDirectory(
          context(),
          sources: [source('v1')],
          into: into(),
          owner: 'test',
        ),
        ExitCode.taskFailed,
      );
      expect(said.single, contains('${into()}.old'));
      expect(Directory(into()).existsSync(), isFalse);
    },
  );

  test(
    'notOurDirectory returns a message when ownerMark is unreadable',
    testOn: '!windows',
    () {
      final dir = Directory(into())..createSync(recursive: true);
      final mark = File(p.join(dir.path, ownerMark))..writeAsStringSync('test');
      Process.runSync('chmod', ['000', mark.path]);
      addTearDown(() => Process.runSync('chmod', ['644', mark.path]));
      try {
        mark.readAsStringSync();
        markTestSkipped('file permissions are ignored for the current user');
        return;
      } on FileSystemException {
        // Expected when non-root.
      }
      expect(notOurDirectory(dir.path, owner: 'test'), contains('cannot read'));
    },
  );

  test('removes a stray non-directory file at .new and preserves ownerMark on '
      'partial delete', () async {
    final target = into();
    File('$target.new').writeAsStringSync('stray file');
    expect(
      await replaceDirectory(
        context(),
        sources: [source('v1')],
        into: target,
        owner: 'test',
      ),
      ExitCode.success,
    );
    expect(File(p.join(target, 'v1')).existsSync(), isTrue);

    lockedInside(target);
    addTearDown(
      () => Process.runSync('chmod', ['755', p.join(target, 'locked')]),
    );
    final probe = File(p.join(target, 'locked', '.perm_probe'));
    var canWrite = false;
    try {
      probe
        ..writeAsStringSync('x')
        ..deleteSync();
      canWrite = true;
    } on FileSystemException {
      canWrite = false;
    }
    if (!canWrite) {
      expect(
        () => deleteMarkLast(Directory(target)),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(p.join(target, ownerMark)).existsSync(), isTrue);
    }
    Process.runSync('chmod', ['755', p.join(target, 'locked')]);
  });
}
