import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

void main() {
  group('sha256Hex FIPS 180-4 vectors', () {
    test('matches official NIST/FIPS 180-4 test vectors', () {
      expect(
        sha256Hex(const []),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256Hex(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256Hex(
          utf8.encode(
            'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq',
          ),
        ),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
      expect(
        sha256Hex(List<int>.filled(1000000, 0x61)),
        'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0',
      );
    });
  });

  group('snapshotFiles, diffSnapshots & assertFilesUnchanged', () {
    late Directory root;
    late Directory outside;
    late List<String> logged;

    setUp(() {
      root = Directory.systemTemp.createTempSync('xtask_kit_drift_');
      outside = Directory.systemTemp.createTempSync('xtask_kit_outside_');
      logged = <String>[];
      addTearDown(() {
        root.deleteSync(recursive: true);
        outside.deleteSync(recursive: true);
      });
    });

    VerbContext context() => VerbContext(
      args: const [],
      env: const {},
      root: root.path,
      workingDirectory: root.path,
      log: logged.add,
      start: (_, {workingDirectory}) async => 0,
    );

    test('tracks added, modified, and removed files deterministically', () {
      File(p.join(root.path, 'lib', 'a.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('a1');
      File(p.join(root.path, 'lib', 'b.dart')).writeAsStringSync('b1');

      final before = snapshotFiles(root, const ['lib', 'missing_yet.dart']);
      expect(before.hashes.keys, ['lib/a.dart', 'lib/b.dart']);

      File(p.join(root.path, 'lib', 'a.dart')).writeAsStringSync('a2');
      File(p.join(root.path, 'lib', 'b.dart')).deleteSync();
      File(p.join(root.path, 'missing_yet.dart')).writeAsStringSync('created');

      final after = snapshotFiles(root, const ['lib', 'missing_yet.dart']);
      final diff = diffSnapshots(before, after);
      expect(diff.added, ['missing_yet.dart']);
      expect(diff.modified, ['lib/a.dart']);
      expect(diff.removed, ['lib/b.dart']);
      expect(diff.formatLines(), [
        '+ missing_yet.dart (added)',
        '~ lib/a.dart (modified)',
        '- lib/b.dart (removed)',
      ]);
    });

    test('rejects traversal and symlinks cleanly', () {
      expect(
        () => snapshotFiles(root, const ['../outside']),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => snapshotFiles(root, const [r'lib\a.dart']),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => snapshotFiles(root, const ['C:foo']),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => snapshotFiles(root, const ['   ']),
        throwsFormatException,
      );

      if (!Platform.isWindows) {
        final secret = File(p.join(outside.path, 'secret.txt'))
          ..writeAsStringSync('nope');
        Link(p.join(root.path, 'escape')).createSync(secret.path);
        expect(
          () => snapshotFiles(root, const ['escape']),
          throwsA(isA<FileSystemException>()),
        );
        expect(
          () => snapshotFiles(root, const ['escape'], followLinks: true),
          throwsA(isA<FileSystemException>()),
        );

        Link(p.join(root.path, 'escape')).deleteSync();

        final inner = File(p.join(root.path, 'lib', 'real.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('ok');
        Link(p.join(root.path, 'alias.dart')).createSync(inner.path);
        Link(p.join(root.path, 'lib', 'loop')).createSync(root.path);
        final snap = snapshotFiles(root, const ['lib/'], followLinks: true);
        expect(snap.hashes.containsKey('lib/real.dart'), isTrue);
        final aliasSnap = snapshotFiles(
          root,
          const ['alias.dart'],
          followLinks: true,
        );
        expect(aliasSnap.hashes['alias.dart'], snap.hashes['lib/real.dart']);
      }
    });

    test(
      'assertFilesUnchanged passes when unchanged, fails with diff/hint on '
      'change, refuses invalid paths, and propagates action failure',
      () async {
        final generated = File(p.join(root.path, 'lib', 'gen.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('same');

        expect(
          await assertFilesUnchanged(
            context(),
            const ['../bad'],
            () async => fail('action must not run on invalid paths'),
          ),
          ExitCode.invalidFile,
        );

        expect(
          await assertFilesUnchanged(
            context(),
            const ['lib'],
            () async => ExitCode.success,
          ),
          ExitCode.success,
        );

        expect(
          await assertFilesUnchanged(
            context(),
            const ['lib'],
            () async {
              generated.writeAsStringSync('changed');
              return ExitCode.success;
            },
            hint: 'Run codegen locally.',
          ),
          ExitCode.taskFailed,
        );
        expect(logged.join('\n'), contains('~ lib/gen.dart (modified)'));
        expect(logged.join('\n'), contains('Run codegen locally.'));

        expect(
          await assertFilesUnchanged(
            context(),
            const ['lib'],
            () async => 7,
          ),
          7,
        );
      },
    );

    test('handles sha256Bytes, dot root, traversal rejection, post-action '
        'exception, diamond & chained symlinks', () async {
      final digest = sha256Bytes(utf8.encode('abc'));
      expect(digest.length, 32);
      expect(
        [for (final b in digest) b.toRadixString(16).padLeft(2, '0')].join(),
        sha256Hex(utf8.encode('abc')),
      );

      File(p.join(root.path, 'lib', 'item.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('v1');

      final dotSnap = snapshotFiles(root, const ['.']);
      expect(dotSnap.hashes.containsKey('lib/item.dart'), isTrue);
      expect(diffSnapshots(dotSnap, dotSnap).isEmpty, isTrue);
      expect(diffSnapshots(dotSnap, dotSnap).hasChanges, isFalse);

      expect(
        () => snapshotFiles(root, const ['lib/..']),
        throwsA(isA<FileSystemException>()),
      );

      if (!Platform.isWindows) {
        final badLink = Link(p.join(root.path, 'lib', 'bad_link'));
        expect(
          await assertFilesUnchanged(
            context(),
            const ['lib'],
            () async {
              badLink.createSync(p.join(root.path, 'lib', 'item.dart'));
              return ExitCode.success;
            },
          ),
          ExitCode.taskFailed,
        );
        expect(logged.join('\n'), contains('symbolic link not permitted'));
        badLink.deleteSync();
      }

      if (!Platform.isWindows) {
        final secret = File(p.join(outside.path, 'secret.txt'))
          ..writeAsStringSync('secret');
        Link(p.join(outside.path, 'hop')).createSync(secret.path);
        Link(
          p.join(root.path, 'chain'),
        ).createSync(p.join(outside.path, 'hop'));
        expect(
          () => snapshotFiles(root, const ['chain'], followLinks: true),
          throwsA(isA<FileSystemException>()),
        );

        final shared = Directory(p.join(root.path, 'shared'))..createSync();
        File(p.join(shared.path, 's.dart')).writeAsStringSync('shared');
        Link(p.join(root.path, 'alias_dir')).createSync(shared.path);
        final diamond = snapshotFiles(
          root,
          const ['shared', 'alias_dir'],
          followLinks: true,
        );
        expect(diamond.hashes['shared/s.dart'], isNotEmpty);
        expect(
          diamond.hashes['alias_dir/s.dart'],
          diamond.hashes['shared/s.dart'],
        );
      }
    });
  });
}
