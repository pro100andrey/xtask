import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/src/boundary.dart';
import 'package:xtask/src/errors.dart';
import 'package:xtask/src/exit_codes.dart';
import 'package:xtask/src/primitives.dart';
import 'package:xtask/testing.dart';

import 'helpers.dart';

void main() {
  late Directory root;
  late List<String> logged;

  setUp(() {
    root = tempRepo('remove');
    logged = [];
  });

  void given(List<String> paths) {
    for (final path in paths) {
      File(p.join(root.path, p.joinAll(p.posix.split(path))))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('x');
    }
  }

  bool exists(String path) =>
      FileSystemEntity.typeSync(
        p.join(root.path, p.joinAll(p.posix.split(path))),
        followLinks: false,
      ) !=
      FileSystemEntityType.notFound;

  // Nothing is scripted, so a `remove` that started a program would fail.
  Future<int> remove(List<String> args) async {
    final verb = RecordingVerbContext(root: root.path, args: args);
    try {
      return await removeVerb(verb.context);
    } finally {
      logged.addAll(verb.logged);
    }
  }

  group('a link that leads outside the repository', () {
    late Directory outside;

    setUp(() {
      outside = Directory.systemTemp.createTempSync('xtask_outside_');
      addTearDown(() => outside.deleteSync(recursive: true));
      File(p.join(outside.path, 'x')).writeAsStringSync('x');
      Link(p.join(root.path, 'out')).createSync(outside.path);
    });

    test('is not followed by a delete', () async {
      // The written fence is asked of the file and cannot see a link; this is
      // the same fence asked of the machine, at the moment of the delete.
      expect(await remove(['out/x']), ExitCode.invalidFile);
      expect(File(p.join(outside.path, 'x')).existsSync(), isTrue);
      expect(logged.join('\n'), contains('through a link'));
    });

    test('and the plan says so rather than promising the delete', () {
      final would = removeWouldDelete(
        ['out/x'],
        root: root.path,
        base: root.path,
      );
      expect(would.refused, contains('through a link'));
      expect(would.paths, isEmpty);
    });

    test('while the link itself is removed and never followed', () async {
      expect(await remove(['out']), ExitCode.success);
      expect(exists('out'), isFalse);
      expect(File(p.join(outside.path, 'x')).existsSync(), isTrue);
    });
  }, testOn: '!windows');

  group('deletes what it is given', () {
    test('a file', () async {
      given(['build/out.js', 'keep.txt']);
      expect(await remove(['build/out.js']), ExitCode.success);
      expect(exists('build/out.js'), isFalse);
      expect(exists('keep.txt'), isTrue);
    });

    test('a directory, recursively', () async {
      given(['out/a.js', 'out/deep/b.js']);
      expect(await remove(['out']), ExitCode.success);
      expect(exists('out'), isFalse);
    });

    test('several arguments, each of them', () async {
      given(['a.txt', 'b.txt', 'c.txt']);
      await remove(['a.txt', 'b.txt']);
      expect(exists('a.txt'), isFalse);
      expect(exists('b.txt'), isFalse);
      expect(exists('c.txt'), isTrue);
    });

    test(
      'and says what it removed, because silence reads as success',
      () async {
        given(['out/a.js']);
        await remove(['out']);
        expect(logged.join('\n'), contains('removed'));
        expect(logged.join('\n'), contains('out'));
      },
    );
  });

  group('a path that is not there is not an error', () {
    test('a plain name', () async {
      expect(await remove(['never-existed']), ExitCode.success);
    });

    test('and so `clean` can run twice, which is the whole point', () async {
      // The reading of `remove` this verb takes, stated as a test because the
      // section can be read the other way. `clean` names build output that is
      // usually already gone; a second run must not fail.
      given(['vscode/out/a.js', 'vscode/plugin.vsix']);
      expect(await remove(['vscode/out', 'vscode/*.vsix']), ExitCode.success);
      expect(await remove(['vscode/out', 'vscode/*.vsix']), ExitCode.success);
    });

    test('a glob matching nothing is not an error either', () async {
      // The other half of the `remove` reading. A NAMED SET expanding to
      // nothing is an error (sets) because a task given no files checked
      // nothing; a pattern among THIS verb's arguments matching nothing is not,
      // because "delete what is there" is satisfied by there being nothing.
      given(['keep.txt']);
      expect(await remove(['*.vsix']), ExitCode.success);
      expect(exists('keep.txt'), isTrue);
    });
  });

  group('globs are expanded by the engine, not by a shell', () {
    test('a star matches within one directory', () async {
      given(['vscode/a.vsix', 'vscode/b.vsix', 'vscode/keep.js']);
      await remove(['vscode/*.vsix']);
      expect(exists('vscode/a.vsix'), isFalse);
      expect(exists('vscode/b.vsix'), isFalse);
      expect(exists('vscode/keep.js'), isTrue);
    });

    test('`**/` reads as none-or-more here too, not one-or-more', () async {
      // The divergence this closes: `sets:` corrected `package:glob`'s
      // reading of `**/` and this verb did not, so the same pattern in the
      // same file matched a different set of paths depending on which key it
      // was written under. `packages/coverage` is the case that tells them
      // apart — one-or-more never reaches it.
      given([
        'packages/coverage/f',
        'packages/one/coverage/f',
        'packages/one/lib/keep.dart',
      ]);
      await remove(['packages/**/coverage']);
      expect(exists('packages/coverage'), isFalse);
      expect(exists('packages/one/coverage'), isFalse);
      expect(exists('packages/one/lib/keep.dart'), isTrue);
    });

    test('a star in the middle matches directories', () async {
      // the README's `packages/*/coverage`, which is the reason this has to
      // reach directories and not only files.
      given([
        'packages/one/coverage/f',
        'packages/two/coverage/f',
        'packages/one/lib/keep.dart',
      ]);
      await remove(['packages/*/coverage']);
      expect(exists('packages/one/coverage'), isFalse);
      expect(exists('packages/two/coverage'), isFalse);
      expect(exists('packages/one/lib/keep.dart'), isTrue);
    });

    test('a literal that looks like a path is not globbed', () async {
      // `[` rather than `*`, and that is the whole reason: Windows refuses
      // `*` in a file name, so a fixture built on it cannot exist there and
      // the assertion could only ever have been skipped. `[` is a glob
      // metacharacter on every platform and a legal name character on every
      // platform, which is what lets this run where it matters — on the host
      // whose own separator is the escape character.
      given(['a[b.txt']);
      await remove([r'a\[b.txt']);
      expect(exists('a[b.txt'), isFalse);
    });
  });

  group('a symlink is removed, never followed', () {
    test('the link goes and its target stays', () async {
      given(['real/keep.txt']);
      Link(p.join(root.path, 'alias')).createSync(p.join(root.path, 'real'));
      expect(await remove(['alias']), ExitCode.success);
      expect(exists('alias'), isFalse);
      expect(
        exists('real/keep.txt'),
        isTrue,
        reason: 'following it would have deleted the target directory',
      );
    });

    test('a BROKEN link is removed, not read as an absent path', () async {
      // The one case where following or not following is visible on POSIX.
      // Dart's own Directory.delete already leaves a live link's target
      // alone, so the explicit branch is defence there rather than something
      // this suite could catch you removing — but a dangling link answers
      // `notFound` to a following lookup, and would survive `clean` forever.
      Link(p.join(root.path, 'dangling')).createSync(
        p.join(root.path, 'gone'),
      );
      expect(await remove(['dangling']), ExitCode.success);
      expect(exists('dangling'), isFalse);
    });

    test('a link matched by a glob goes the same way', () async {
      given(['real/keep.txt']);
      Link(p.join(root.path, 'a.vsix')).createSync(p.join(root.path, 'real'));
      await remove(['*.vsix']);
      expect(exists('a.vsix'), isFalse);
      expect(exists('real/keep.txt'), isTrue);
    });
  });

  group('it refuses to reach outside the repository', () {
    // The check that matters most in the whole file: this is the verb that
    // deletes recursively, and `remove`'s "a missing path is not an error"
    // means a path taken on trust would be followed without a word.
    test('an absolute path', () async {
      final outside = tempRepo('outside');
      expect(await remove([outside.path]), ExitCode.invalidFile);
      expect(outside.existsSync(), isTrue);
      expect(logged.join('\n'), contains('outside the repository'));
    });

    test('a path climbing through `..`', () async {
      final sibling = Directory(p.join(root.parent.path, 'xtask_sibling_probe'))
        ..createSync();
      addTearDown(() => sibling.deleteSync(recursive: true));
      final code = await remove(['../${p.basename(sibling.path)}']);
      expect(code, ExitCode.invalidFile);
      expect(sibling.existsSync(), isTrue);
    });

    test('a Windows absolute path', () async {
      expect(await remove([r'C:\Windows']), ExitCode.invalidFile);
    });

    test(
      'and it refuses BEFORE deleting anything else in the same call',
      () async {
        given(['a.txt']);
        final code = await remove(['/etc', 'a.txt']);
        expect(code, ExitCode.invalidFile);
        expect(
          exists('a.txt'),
          isTrue,
          reason: 'the call stopped at the refusal',
        );
      },
    );
  });

  group('the walk is pruned, as `sets:` prunes it', () {
    test('a subtree no pattern can reach is not read', () {
      // Not a timing assertion — the point is that the ANSWER is unchanged
      // while the reading is not. Include patterns were used to match and
      // never to prune here, so `do: remove build/**` read all of
      // `node_modules` and all of `.git` on every invocation to find nothing
      // there by construction: 0.19s against 0.01s on eighteen thousand files.
      given([
        'build/out/a.o',
        'build/keep/b.o',
        'node_modules/pkg/lib/src/deep.js',
        '.git/objects/ab/cdef',
      ]);
      // The directories themselves, not their contents: a match is about to
      // be deleted whole, so the walk does not descend into one.
      expect(pathsMatchingAll(['build/**'], root: root.path), [
        'build/keep',
        'build/out',
      ]);
    });

    test('and a pattern that can reach anywhere still does', () {
      given(['a/b/c/x.tmp', 'y.tmp', 'node_modules/pkg/z.tmp']);
      expect(pathsMatchingAll(['**/*.tmp'], root: root.path), [
        'a/b/c/x.tmp',
        'node_modules/pkg/z.tmp',
        'y.tmp',
      ]);
    });
  });

  group('a path named twice is one path', () {
    test('a literal and a glob that both reach it', () {
      // `found` was seeded with the literals and then appended to by the walk,
      // so `--dry-run` printed `del build` twice and the verb issued a second
      // delete of a path it had just removed.
      given(['build/out.js']);
      expect(pathsMatchingAll(['build', 'build*'], root: root.path), ['build']);
    });
  });

  group('the answer is sorted, whatever the arguments look like', () {
    test('literals alone come back in order, not in written order', () {
      // The invariant is stated where the walk sorts — everything sorts,
      // literals included — and the early answer for a call with no glob in it
      // was the one place it did not hold. So `remove` printed one order for
      // `[coverage, build]` and another for `[coverage, build, '**/*.tmp']`,
      // and a `--dry-run` of one block could not be compared with another's.
      expect(pathsMatchingAll(['coverage', 'build'], root: root.path), [
        'build',
        'coverage',
      ]);
    });

    test('and a glob beside them does not change the order of the rest', () {
      given(['a.tmp']);
      expect(
        pathsMatchingAll(['coverage', 'build', '**/*.tmp'], root: root.path),
        ['a.tmp', 'build', 'coverage'],
      );
    });
  });

  group('a pattern that will not compile is a sentence, not a stack trace', () {
    test('the verb says which argument and why', () async {
      // Uncaught, `[` left the verb as a raw `FormatException` whose "line 1,
      // column 2" points inside the pattern string rather than at anything in
      // the file — reported as "task threw FormatException", which sends the
      // reader to look at this engine.
      given(['a.txt']);
      expect(await remove(['a{b']), ExitCode.invalidFile);
      expect(logged.join('\n'), contains('a{b'));
      expect(logged.join('\n'), contains('not a valid pattern'));
      expect(exists('a.txt'), isTrue, reason: 'it deleted something anyway');
    });
  });

  group('what a dry run may say it would delete', () {
    test('is what is on disk, and nothing that is not', () {
      given(['build/out/a.o', 'keep.txt']);
      final would = removeWouldDelete(
        ['build', 'coverage', 'keep.txt'],
        root: root.path,
        base: root.path,
      );
      expect(
        would.paths,
        ['build', 'keep.txt'],
        reason: '`coverage` is not there, and a missing path is not deleted',
      );
      expect(would.refused, isNull);
    });

    test('and where the run would refuse, it says why in the same words', () {
      // It used to answer an empty list here, which the caller renders as
      // "nothing of these is on disk, which is not an error" — a positive
      // assurance about a recursive delete aimed outside the repository.
      given(['a.txt']);
      final outside = removeWouldDelete(
        ['../etc'],
        root: root.path,
        base: root.path,
      );
      expect(outside.paths, isEmpty);
      expect(outside.refused, contains('outside the repository'));
      expect(outside.refused, contains('../etc'));

      final bad = removeWouldDelete(['a{b'], root: root.path, base: root.path);
      expect(bad.paths, isEmpty);
      expect(bad.refused, contains('not a valid pattern'));
    });

    test('and it deletes nothing itself', () {
      given(['build/out/a.o']);
      removeWouldDelete(['build'], root: root.path, base: root.path);
      expect(exists('build/out/a.o'), isTrue);
    });
  });

  group('a delete that could not happen', () {
    test('is a sentence about the path, not about the verb', () async {
      // Unguarded, a permission error came out through the general handler as
      // "the project's own verb threw PathAccessException", which sends the
      // reader to look at a verb the engine ships.
      given(['build/inner/f.txt']);
      final build = Directory(p.join(root.path, 'build'));
      Process.runSync('chmod', ['500', build.path]);
      addTearDown(() => Process.runSync('chmod', ['755', build.path]));

      await expectLater(
        remove(['build']),
        throwsA(
          isA<RunFailure>().having(
            (f) => f.message,
            'message',
            allOf(contains('could not delete'), contains('build')),
          ),
        ),
      );
      expect(
        logged.join('\n'),
        isNot(contains('removed')),
        reason: 'it announced a deletion that did not happen',
      );
    }, testOn: '!windows');
  });

  group('the closed list `remove` promises', () {
    test('is exactly one verb', () {
      expect(builtInVerbNames, {'remove'});
    });

    test('and what is bound matches what is named', () {
      // Two lists of the same thing would be the defect this tool exists to
      // remove, and this is the pair most likely to drift: a primitive added to
      // the map and forgotten in the set is one `--validate` would then refuse.
      expect(builtInVerbs.keys.toSet(), builtInVerbNames);
    });
  });

  group('what `remove` is relative to', () {
    // **The task's `in:`, and it was the repository root.** A task written
    // `in: sub` had `build` looked for and deleted at the root instead, and
    // `--dry-run` printed `in …/sub` on the line directly above `del build` —
    // so the plan promised the one thing the run would not do, in the only
    // body that deletes.
    test('is where the task runs, not where the repository starts', () {
      given(['sub/build/inner.o', 'build/outer.o']);
      final base = p.join(root.path, 'sub');

      final would = removeWouldDelete(['build'], root: root.path, base: base);
      expect(would.refused, isNull);
      expect(would.paths, ['build']);

      expect(
        pathsMatchingAll(['build'], root: base),
        ['build'],
        reason: 'read from `sub`, where the body runs',
      );
    });

    test('and the fence is still where the repository ends', () {
      // The base moves with `in:`; the boundary does not. An argument cannot
      // climb, so a deeper base only ever reaches deeper — and a link out is
      // asked about against the root itself.
      given(['sub/build/inner.o']);
      final base = p.join(root.path, 'sub');
      final would = removeWouldDelete(
        ['../../etc'],
        root: root.path,
        base: base,
      );
      expect(would.refused, isNotNull);
      expect(would.paths, isEmpty);
    });
  });

  // The preview promises what a recursive delete will do, so each row is put to
  // both and they have to answer alike.
  group('the preview and the verb answer the same arguments alike', () {
    late Directory outside;

    setUp(() {
      outside = Directory.systemTemp.createTempSync('xtask_outside_');
      addTearDown(() => outside.deleteSync(recursive: true));
      File(p.join(outside.path, 'x')).writeAsStringSync('x');
      Link(p.join(root.path, 'out')).createSync(outside.path);
      given(['a.tmp', 'build/o', 'sub/build/o', 'sub/b.tmp']);
      Link(p.join(root.path, 'sub', 'away')).createSync(outside.path);
    });

    // Every path that leaves the root leads into [outside], so that a fence
    // that stopped working would cost nothing but that directory.
    final cases =
        <
          ({
            String what,
            List<String> Function(String outside) args,
            String? base,
            String? refused,
            List<String> deleted,
          })
        >[
          (
            what: 'an absolute path',
            args: (outside) => ['build', p.join(outside, 'x')],
            base: null,
            refused: 'outside the repository',
            deleted: [],
          ),
          (
            what: 'a path climbing through `..`',
            args: (outside) => ['build', '../${p.basename(outside)}/x'],
            base: null,
            refused: 'outside the repository',
            deleted: [],
          ),
          (
            what: 'a path through a link out',
            args: (_) => ['build', 'out/x'],
            base: null,
            refused: 'through a link',
            deleted: [],
          ),
          (
            what: 'a pattern under a link out, which no walk follows',
            args: (_) => ['out/*'],
            base: null,
            refused: null,
            deleted: [],
          ),
          (
            what: 'the directory it runs in',
            args: (_) => ['build', '.'],
            base: null,
            refused: 'the directory the task runs in',
            deleted: [],
          ),
          (
            what: 'a pattern that will not compile',
            args: (_) => ['build', 'a{b'],
            base: null,
            refused: 'not a valid pattern',
            deleted: [],
          ),
          (
            what: 'a glob matching nothing',
            args: (_) => ['nothing/**', '*.none'],
            base: null,
            refused: null,
            deleted: [],
          ),
          (
            what: 'a path that is not there',
            args: (_) => ['missing'],
            base: null,
            refused: null,
            deleted: [],
          ),
          (
            what: 'a literal, a glob and a repeat',
            args: (_) => ['build', '*.tmp', 'build'],
            base: null,
            refused: null,
            deleted: ['a.tmp', 'build'],
          ),
          (
            what: 'arguments read from below the root',
            args: (_) => ['build', '*.tmp', 'a.tmp'],
            base: 'sub',
            refused: null,
            deleted: ['b.tmp', 'build'],
          ),
          (
            what: 'a climb from below the root',
            args: (outside) => ['../../${p.basename(outside)}/x'],
            base: 'sub',
            refused: 'outside the repository',
            deleted: [],
          ),
          (
            what: 'a link out below the root',
            args: (_) => ['away/x'],
            base: 'sub',
            refused: 'through a link',
            deleted: [],
          ),
        ];

    for (final row in cases) {
      test(row.what, () async {
        final args = row.args(outside.path);
        final base = row.base == null ? root.path : p.join(root.path, row.base);
        final would = removeWouldDelete(args, root: root.path, base: base);
        final verb = RecordingVerbContext(
          root: root.path,
          workingDirectory: base,
          args: args,
        );

        final code = await removeVerb(verb.context);

        expect(would.paths, row.deleted);
        expect(
          [
            for (final line in verb.logged)
              if (line.startsWith('removed '))
                p.basename(line.substring('removed '.length)),
          ],
          row.deleted,
        );
        if (row.refused case final reason?) {
          expect(code, ExitCode.invalidFile);
          expect(would.refused, contains(reason));
          expect(verb.logged, [would.refused]);
        } else {
          expect(code, ExitCode.success);
          expect(would.refused, isNull);
        }
        expect(File(p.join(outside.path, 'x')).existsSync(), isTrue);
      });
    }
  }, testOn: '!windows');

  group('what `remove` may not be handed', () {
    // **The directory it runs in.** `args: ['']` is an ordinary entry for a
    // program — `dart test --name ''` is why an empty argument is legal at all
    // — and here every fence passed: the working directory is inside the
    // repository, nothing climbs, no link is crossed. `in: sub` with an empty
    // argument deleted `sub` whole and answered 0.
    test('is the whole of where it stands, however that is written', () {
      for (final argument in ['', '.', './']) {
        expect(
          removeRefuses(
            root: root.path,
            base: root.path,
            written: argument,
            absolute: underRoot(root.path, argument),
          ),
          isNotNull,
          reason: '`$argument` names the working directory itself',
        );
      }
    });

    test('while something inside it is what the verb is for', () {
      expect(
        removeRefuses(
          root: root.path,
          base: root.path,
          written: 'build',
          absolute: underRoot(root.path, 'build'),
        ),
        isNull,
      );
    });

    test('and a dry run asks before it asks what is on disk', () {
      // `--dry-run` filtered the absent paths away and only then asked the
      // boundary, so a leaf that is missing behind a link out of the
      // repository was dropped before the fence was reached: the plan said
      // "nothing of these is on disk" about an argument the run refuses.
      Directory(p.join(root.parent.path, 'outside-remove')).createSync();
      addTearDown(
        () => Directory(
          p.join(root.parent.path, 'outside-remove'),
        ).deleteSync(recursive: true),
      );
      Link(
        p.join(root.path, 'build'),
      ).createSync(p.join(root.parent.path, 'outside-remove'));
      final would = removeWouldDelete(
        ['build/x'],
        root: root.path,
        base: root.path,
      );
      expect(would.refused, contains('through a link'));
      expect(would.paths, isEmpty);
    }, testOn: 'posix');
  });
}
