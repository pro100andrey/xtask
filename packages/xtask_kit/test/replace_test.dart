@TestOn('!windows')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/src/ownership.dart' show deleteMarkLast, ownerMark;
import 'package:xtask_kit/xtask_kit.dart' hide ownerMark;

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

  Future<int> install(String version, {EarlierInstall? adopt}) =>
      replaceDirectory(
        context(),
        sources: [source(version)],
        into: into(),
        owner: 'test',
        adopt: adopt,
      );

  /// What stands beside the installed directory, by name.
  List<String> beside() => [
    for (final entry in root.listSync(followLinks: false))
      if (p.basename(entry.path).startsWith('installed.'))
        p.basename(entry.path),
  ]..sort();

  /// A directory at [path] holding [files], by name and content.
  void directory(String path, [Map<String, String> files = const {}]) {
    Directory(path).createSync(recursive: true);
    for (final MapEntry(key: name, value: content) in files.entries) {
      File(p.join(path, name)).writeAsStringSync(content);
    }
  }

  /// An install stopped while its copy was running: what the process had
  /// made by then is left as it is.
  Future<void> interrupted() => expectLater(
    replaceDirectory(
      VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: said.add,
        start: (argv, {workingDirectory}) {
          File(p.join(argv.last, 'half')).writeAsStringSync('half');
          throw StateError('killed');
        },
      ),
      sources: [source('v0')],
      into: into(),
      owner: 'test',
    ),
    throwsStateError,
  );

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
      expect(said.last, contains('${into()}.xtask_kit-old-'));
    },
  );

  test('directories of the same names without the mark stay', () async {
    for (final suffix in ['old', 'new', 'xtask_kit-new-1', 'xtask_kit-old-1']) {
      directory('${into()}.$suffix', {'mine': suffix});
    }

    expect(await install('v1'), ExitCode.success);
    expect(await install('v2'), ExitCode.success);

    for (final suffix in ['old', 'new', 'xtask_kit-new-1', 'xtask_kit-old-1']) {
      expect(
        File('${into()}.$suffix/mine').readAsStringSync(),
        suffix,
        reason: suffix,
      );
    }
    expect(beside(), hasLength(4));
  });

  test("and so do another owner's", () async {
    for (final suffix in ['old', 'xtask_kit-new-1', 'xtask_kit-old-1']) {
      directory('${into()}.$suffix', {ownerMark: 'other\n'});
    }

    expect(await install('v1'), ExitCode.success);

    expect(beside(), hasLength(3));
  });

  test('a copy stopped part-way is cleared by the next install', () async {
    await interrupted();
    expect(beside(), hasLength(1));

    expect(await install('v1'), ExitCode.success);

    expect(beside(), isEmpty);
  });

  test('as is one stopped before its mark was written whole', () async {
    directory('${into()}.xtask_kit-new-1');
    directory('${into()}.xtask_kit-new-2', {ownerMark: 'te'});

    expect(await install('v1'), ExitCode.success);

    expect(beside(), isEmpty);
  });

  test('and what a swap left marked', () async {
    directory('${into()}.xtask_kit-old-1', {ownerMark: 'test\n', 'v0': 'v0'});

    expect(await install('v1'), ExitCode.success);

    expect(beside(), isEmpty);
  });

  test("a person's `cp -a` copy of the install stays, and is named", () async {
    expect(await install('v1'), ExitCode.success);
    for (final suffix in ['old', 'new']) {
      final copy = '${into()}.$suffix';
      expect(Process.runSync('cp', ['-a', into(), copy]).exitCode, 0);
      File('$copy/my-notes').writeAsStringSync('mine');
    }
    said.clear();

    expect(await install('v2'), ExitCode.success);

    for (final suffix in ['old', 'new']) {
      final copy = '${into()}.$suffix';
      expect(File('$copy/my-notes').existsSync(), isTrue, reason: suffix);
      expect(
        said.where((line) => line.startsWith('$copy ')),
        [contains('remove it by hand')],
        reason: suffix,
      );
    }
    expect(said, hasLength(2));
  });

  test(
    'the earlier copy a stopped swap left is kept until a copy succeeds',
    () async {
      final old = '${into()}.xtask_kit-old-1';
      directory(old, {ownerMark: 'test\n', 'v0': 'v0'});

      expect(
        await replaceDirectory(
          context(),
          sources: [p.join(root.path, 'missing')],
          into: into(),
          owner: 'test',
        ),
        ExitCode.taskFailed,
      );

      expect(File(p.join(old, 'v0')).existsSync(), isTrue);
    },
  );

  test('an adopted install is marked before it is moved aside', () async {
    directory(into(), {'stamp': 'earlier'});
    lockedInside(into());

    expect(
      await install('v1', adopt: const EarlierInstall(files: ['stamp'])),
      ExitCode.success,
    );

    final [left] = beside();
    expect(
      File(p.join(root.path, left, ownerMark)).readAsStringSync(),
      'test\n',
    );
  });

  test('a leftover it cannot clear is said, and does not stop it', () async {
    final old = '${into()}.xtask_kit-old-1';
    directory(old, {ownerMark: 'test\n'});
    lockedInside(old);

    expect(await install('v1'), ExitCode.success);

    expect(File(p.join(into(), 'v1')).existsSync(), isTrue);
    expect(said.single, contains(old));
    expect(File(p.join(old, ownerMark)).existsSync(), isTrue);
  });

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

  test('leaves a stray file at .new and preserves ownerMark on partial '
      'delete', () async {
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
    expect(File('$target.new').readAsStringSync(), 'stray file');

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
