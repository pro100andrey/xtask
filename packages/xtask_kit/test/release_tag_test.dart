import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

import 'publish_fakes.dart';

/// What `dart pub publish --dry-run` prints for the demo package.
const _listing = '''
Publishing demo 1.2.0 to https://pub.dev:
├── CHANGELOG.md (<1 KB)
├── lib
│   └── demo.dart (<1 KB)
└── pubspec.yaml (<1 KB)

Package has 0 warnings.
''';

void main() {
  group('a release tag', () {
    test('is the pattern with the name and the version in it', () {
      expect(
        releaseTag(releaseTagPattern, 'twk_core', '0.2.0'),
        'twk_core-v0.2.0',
      );
      expect(releaseTag('v{{version}}', 'demo', '1.2.0-dev.1'), 'v1.2.0-dev.1');
    });

    test('takes no pattern without the version', () {
      expect(
        () => releaseTag('{{name}}', 'demo', '1.2.0'),
        throwsArgumentError,
      );
    });
  });

  group("a changelog's entry", () {
    const changelog = '''
# Changelog

## 1.2.0

### Added

- New.

## [1.1.0] - 2026-10-01

- Old.
''';

    test('is what its heading has under it, up to the next of its level', () {
      expect(changelogEntry(changelog, '1.2.0'), '### Added\n\n- New.');
      expect(changelogEntry(changelog, '1.1.0'), '- Old.');
    });

    test('is none where no heading names the version', () {
      expect(changelogEntry(changelog, '1.0.0'), isNull);
      expect(changelogEntry('- 1.2.0 in passing\n', '1.2.0'), isNull);
    });

    test('ignores `#` lines inside fenced code blocks and `#tag` words', () {
      const fenced = '''
## 1.2.0

```sh
# a shell comment
echo "# 1.1.0"
```

~~~yaml
# another comment
key: 1
~~~

See #issue-12 for details.

## 1.1.0

- Old.
''';
      expect(
        changelogEntry(fenced, '1.2.0'),
        contains('See #issue-12 for details.'),
      );
      expect(
        changelogNames('```md\n## 2.0.0\n```\n\n## 1.2.0\n', '2.0.0'),
        isFalse,
      );
      expect(changelogNames('###9.9.9\n', '9.9.9'), isFalse);

      // CommonMark edge cases: BOM on line 0, 4-space indented code, unclosed
      // fence at EOF, shorter/mismatched fence, closing hash sequence, and
      // version boundaries (`_` vs `.`).
      expect(changelogNames('\uFEFF# 1.2.0\n', '1.2.0'), isTrue);
      expect(changelogEntry('\uFEFF## 1.2.0\n\n- Bom.\n', '1.2.0'), '- Bom.');
      expect(changelogNames('    ## 2.0.0\n\n## 1.0.0\n', '2.0.0'), isFalse);
      expect(changelogNames('```sh\n## 2.0.0\n', '2.0.0'), isFalse);
      expect(
        changelogNames('````\n```\n~~~\n## 2.0.0\n````\n', '2.0.0'),
        isFalse,
      );
      expect(
        changelogNames('```sh\n```not-closed\n## 2.0.0\n```\n', '2.0.0'),
        isFalse,
      );
      expect(changelogNames('## 1.2.0 ###\n', '1.2.0'), isTrue);
      expect(changelogNames('## Version 1.2.0.\n', '1.2.0'), isTrue);
      expect(changelogNames('## 1.2.0_beta\n', '1.2.0'), isFalse);
      expect(changelogNames('## 1.2.0###\n', '1.2.0'), isFalse);
    });
  });

  group('against a real git', () {
    // Git itself, with a bare repository for its remote: what a tag here and
    // there is is git's answer, not one the test assumed. Only gh is faked,
    // as the commands it was given and what it answered.
    late Directory root;
    late Directory remote;
    late List<String> said;
    late List<List<String>> gh;
    late List<String?> ghNotes;
    late bool ghInstalled;
    late bool releaseThere;
    late List<List<String>> ran;

    String git(List<String> args, {String? directory}) {
      final result = Process.runSync(
        'git',
        args,
        workingDirectory: directory ?? root.path,
      );
      if (result.exitCode != 0) {
        fail('git ${args.join(' ')}: ${result.stderr}');
      }
      return (result.stdout as String).trim();
    }

    void write(String path, String content) => File(p.join(root.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);

    String commit(String version) {
      write(
        'packages/demo/pubspec.yaml',
        'name: demo\nversion: $version\n\nenvironment:\n  sdk: ^3.12.0\n',
      );
      write(
        'packages/demo/CHANGELOG.md',
        '# Changelog\n\n## $version\n\n- In $version.\n',
      );
      write('packages/demo/lib/demo.dart', '// demo\n');
      git(['add', '-A']);
      git(['commit', '-q', '-m', version]);
      return git(['rev-parse', 'HEAD']);
    }

    /// A commit after the last that keeps its version: lib/ changed only.
    String again() {
      write('packages/demo/lib/demo.dart', '// demo, again\n');
      git(['commit', '-q', '-am', 'again']);
      return git(['rev-parse', 'HEAD']);
    }

    VerbContext context({
      List<String> args = const [],
      int published = 0,
    }) => VerbContext(
      args: args,
      env: const {},
      root: root.path,
      workingDirectory: root.path,
      log: said.add,
      locate: (name, {workingDirectory}) =>
          name == 'gh' && ghInstalled ? '/usr/bin/gh' : null,
      start: (argv, {workingDirectory}) async {
        ran.add(argv);
        return published;
      },
      collectWith:
          (
            argv, {
            workingDirectory,
            env,
            unsetEnv,
            includeParentEnvironment = true,
            timeout,
            stdin,
          }) async {
            if (argv case ['dart', 'pub', 'publish', '--dry-run']) {
              return (exitCode: 0, stdout: _listing, stderr: '');
            }
            if (argv.first == 'gh') {
              gh.add(argv);
              ghNotes.add(stdin);
              final view =
                  argv.length > 1 && argv[1] == 'release' && argv[2] == 'view';
              if (view) {
                return (exitCode: releaseThere ? 0 : 1, stdout: '', stderr: '');
              }
              releaseThere = true;
              return (exitCode: 0, stdout: '', stderr: '');
            }
            final result = await Process.run(
              argv.first,
              argv.skip(1).toList(),
              workingDirectory: p.join(root.path, workingDirectory ?? '.'),
              stdoutEncoding: utf8,
              stderrEncoding: utf8,
            );
            return (
              exitCode: result.exitCode,
              stdout: result.stdout as String,
              stderr: result.stderr as String,
            );
          },
    );

    /// The commit [tag] is at here, or null where there is none.
    String? here(String tag) {
      final result = Process.runSync('git', [
        'rev-parse',
        '-q',
        '--verify',
        'refs/tags/$tag^{commit}',
      ], workingDirectory: root.path);
      return result.exitCode == 0 ? (result.stdout as String).trim() : null;
    }

    /// The commit [tag] is at on the remote, or null where there is none.
    String? there(String tag) {
      final result = Process.runSync('git', [
        'rev-parse',
        '-q',
        '--verify',
        'refs/tags/$tag^{commit}',
      ], workingDirectory: remote.path);
      return result.exitCode == 0 ? (result.stdout as String).trim() : null;
    }

    setUp(() {
      root = Directory.systemTemp.createTempSync('xtask_kit_tag_');
      remote = Directory.systemTemp.createTempSync('xtask_kit_remote_');
      said = [];
      gh = [];
      ghNotes = [];
      ghInstalled = true;
      releaseThere = false;
      ran = [];
      git(['init', '-q', '--bare'], directory: remote.path);
      git(['init', '-q']);
      git(['config', 'user.name', 't']);
      git(['config', 'user.email', 't@t']);
      git(['remote', 'add', 'origin', remote.path]);
    });

    tearDown(() {
      root.deleteSync(recursive: true);
      remote.deleteSync(recursive: true);
    });

    test(
      'refuses a `version:` with whitespace around it, as pub does',
      () async {
        commit('"1.2.0 "');

        expect(
          await tagRelease(context(), 'packages/demo'),
          ExitCode.invalidFile,
        );
        expect(said.join('\n'), contains('surrounding whitespace'));
        expect(git(['tag', '--list']), isEmpty);
      },
    );

    test('tags the version at the commit, pushes it, and releases it with '
        'its changelog entry', () async {
      final sha = commit('1.2.0');
      expect(await tagRelease(context(), 'packages/demo'), ExitCode.success);
      expect(here('demo-v1.2.0'), sha);
      expect(there('demo-v1.2.0'), sha);
      expect(
        git([
          'for-each-ref',
          '--format=%(objecttype) %(contents:subject)',
          'refs/tags/demo-v1.2.0',
        ]),
        'tag demo 1.2.0',
        reason: 'annotated, with the release as its message',
      );
      expect(gh.last, [
        'gh',
        'release',
        'create',
        'demo-v1.2.0',
        '--verify-tag',
        '--title',
        'demo 1.2.0',
        '--notes-file',
        '-',
      ]);
      expect(ghNotes.last, '- In 1.2.0.');
    });

    test('run again, makes nothing that is there already', () async {
      commit('1.2.0');
      await tagRelease(context(), 'packages/demo');
      gh.clear();
      said.clear();
      expect(
        await tagRelease(context(), 'packages/demo'),
        ExitCode.success,
        reason: said.join('\n'),
      );
      expect(gh, [
        ['gh', 'release', 'view', 'demo-v1.2.0'],
      ]);
      expect(said, isNot(anyElement(startsWith('tagged'))));
      expect(said, isNot(anyElement(startsWith('pushed'))));
    });

    test(
      'a version of an older commit is tagged at it, with its notes',
      () async {
        final first = commit('1.1.0');
        commit('1.2.0');
        expect(
          await pubTagRelease()(context(args: ['packages/demo', first])),
          ExitCode.success,
        );
        expect(here('demo-v1.1.0'), first);
        expect(there('demo-v1.1.0'), first);
        expect(gh.last.sublist(gh.last.length - 2), ['--notes-file', '-']);
        expect(ghNotes.last, '- In 1.1.0.');
      },
    );

    test('moves no tag, here or on the remote', () async {
      final first = commit('1.2.0');
      git(['tag', '-a', 'demo-v1.2.0', '-m', 'early', first]);
      again();
      expect(await tagRelease(context(), 'packages/demo'), ExitCode.taskFailed);
      expect(there('demo-v1.2.0'), isNull, reason: 'nothing pushed');
      expect(gh, isEmpty);

      // and on the remote alone
      git(['tag', '-d', 'demo-v1.2.0']);
      git(['tag', '-a', 'demo-v1.2.0', '-m', 'early', first]);
      git(['push', '-q', 'origin', 'refs/tags/demo-v1.2.0']);
      git(['tag', '-d', 'demo-v1.2.0']);
      expect(await tagRelease(context(), 'packages/demo'), ExitCode.taskFailed);
      expect(there('demo-v1.2.0'), first);
      expect(gh, isEmpty);
    });

    test(
      'without gh, pushes the tag and says the release is not made',
      () async {
        ghInstalled = false;
        final sha = commit('1.2.0');
        expect(await tagRelease(context(), 'packages/demo'), ExitCode.success);
        expect(there('demo-v1.2.0'), sha);
        expect(gh, isEmpty);
        expect(said.last, contains('no gh on the PATH'));
      },
    );

    test('takes no version its changelog does not name', () async {
      commit('1.2.0');
      write('packages/demo/CHANGELOG.md', '# Changelog\n\n## 1.1.0\n');
      git(['commit', '-q', '-am', 'lost the entry']);
      expect(await tagRelease(context(), 'packages/demo'), ExitCode.taskFailed);
      expect(here('demo-v1.2.0'), isNull);
    });

    test(
      'normalizes directory paths and rejects flag-like args or escapes',
      () async {
        final sha = commit('1.2.0');
        expect(
          await tagRelease(context(), 'packages/demo', commit: '--all'),
          ExitCode.invalidFile,
        );
        expect(
          await tagRelease(
            context(),
            'packages/demo',
            tag: const ReleaseTag(
              remote: '--upload-pack=x',
            ),
          ),
          ExitCode.invalidFile,
        );
        expect(
          await tagRelease(context(), '../escape'),
          ExitCode.invalidFile,
        );
        expect(
          await tagRelease(
            context(),
            'packages/demo',
            tag: const ReleaseTag(
              pattern: '-{{version}}',
            ),
          ),
          ExitCode.invalidFile,
        );
        expect(
          await tagRelease(context(), r'.\packages\demo\'),
          ExitCode.success,
        );
        expect(there('demo-v1.2.0'), sha);
      },
    );

    test(
      'passes --prerelease for prerelease versions, skips it for build '
      'metadata, and supports --latest=false',
      () async {
        commit('1.2.0-dev.1');
        expect(
          await tagRelease(
            context(),
            'packages/demo',
            tag: const ReleaseTag(
              latest: false,
            ),
          ),
          ExitCode.success,
        );
        expect(gh.last, containsAllInOrder(['--prerelease', '--latest=false']));

        commit('1.2.0+hotfix-1');
        expect(
          await tagRelease(context(), 'packages/demo'),
          ExitCode.success,
        );
        expect(gh.last, isNot(contains('--prerelease')));
      },
    );

    test(
      'returns continuationFailed (4) when `gh release create` fails after '
      'push',
      () async {
        final sha = commit('1.2.0');
        final failingGhContext = VerbContext(
          args: const [],
          env: const {},
          root: root.path,
          workingDirectory: root.path,
          log: said.add,
          locate: (name, {workingDirectory}) =>
              name == 'gh' ? '/usr/bin/gh' : null,
          start: (argv, {workingDirectory}) async => 0,
          collectWith:
              (
                argv, {
                workingDirectory,
                env,
                unsetEnv,
                includeParentEnvironment = true,
                timeout,
                stdin,
              }) async {
                if (argv.first == 'gh') {
                  return argv[2] == 'view'
                      ? (exitCode: 1, stdout: '', stderr: '')
                      : (exitCode: 1, stdout: '', stderr: 'HTTP 500');
                }
                final result = await Process.run(
                  argv.first,
                  argv.skip(1).toList(),
                  workingDirectory: p.join(root.path, workingDirectory ?? '.'),
                  stdoutEncoding: utf8,
                  stderrEncoding: utf8,
                );
                return (
                  exitCode: result.exitCode,
                  stdout: result.stdout as String,
                  stderr: result.stderr as String,
                );
              },
        );
        expect(
          await tagRelease(failingGhContext, 'packages/demo'),
          ExitCode.continuationFailed,
        );
        expect(there('demo-v1.2.0'), sha);
      },
    );

    test('pubTagRelease pushes to the remote it is given', () async {
      commit('1.2.0');
      final upstream = Directory.systemTemp.createTempSync('xtask_kit_up_');
      addTearDown(() => upstream.deleteSync(recursive: true));
      git(['init', '-q', '--bare'], directory: upstream.path);
      git(['remote', 'add', 'upstream', upstream.path]);

      final code =
          await pubTagRelease(
            tag: const ReleaseTag(
              remote: 'upstream',
            ),
          )(
            context(args: ['packages/demo']),
          );

      expect(code, ExitCode.success, reason: said.join('\n'));
      expect(
        git(['tag', '--list'], directory: upstream.path),
        'demo-v1.2.0',
      );
      expect(there('demo-v1.2.0'), isNull);
    });

    group('a publish naming a tag', () {
      const package = PubPackage(
        'packages/demo',
        policy: PublishPolicy(
          waits: [Duration.zero],
          alreadyServed: AlreadyServed.skip,
        ),
        tag: ReleaseTag(),
      );

      test('tags the version it uploaded, at HEAD', () async {
        final sha = commit('1.2.0');
        final answers = [
          <String>{'1.1.0'},
          <String>{'1.1.0'},
          <String>{'1.1.0', '1.2.0'},
        ];
        final code = await publishToPub(
          context(),
          faked(
            package,
            probe: (_, _, _) async =>
                answers.length > 1 ? answers.removeAt(0) : answers.first,
            pause: (_) async {},
          ),
        );
        expect(code, ExitCode.success, reason: said.join('\n'));
        expect(there('demo-v1.2.0'), sha);
        expect(gh.last.sublist(0, 4), [
          'gh',
          'release',
          'create',
          'demo-v1.2.0',
        ]);
      });

      test('tags the commit it published, though HEAD has moved', () async {
        final sha = commit('1.2.0');
        var looks = 0;
        final code = await publishToPub(
          context(),
          faked(
            package,
            probe: (_, _, _) async {
              if (++looks < 3) {
                return const {};
              }
              commit('1.3.0');
              return const {'1.2.0'};
            },
            pause: (_) async {},
          ),
        );
        expect(code, ExitCode.success, reason: said.join('\n'));
        expect(there('demo-v1.2.0'), sha);
        expect(here('demo-v1.3.0'), isNull);
      });

      for (final (what, version, refused, code, named) in [
        (
          'a tag pattern without the version',
          '1.2.0',
          const PubPackage(
            'packages/demo',
            tag: ReleaseTag(
              pattern: 'v1',
            ),
          ),
          ExitCode.invalidFile,
          '{{version}}',
        ),
        (
          'a tag git would not take',
          '1.2.0',
          const PubPackage(
            'packages/demo',
            tag: ReleaseTag(
              pattern: 'v {{version}}',
            ),
          ),
          ExitCode.invalidFile,
          'v 1.2.0',
        ),
        (
          'a remote that reads as an option',
          '1.2.0',
          const PubPackage(
            'packages/demo',
            tag: ReleaseTag(
              pattern: 'v{{version}}',
              remote: '-x',
            ),
          ),
          ExitCode.invalidFile,
          '-x',
        ),
        (
          'a prerelease to be marked latest',
          '1.2.0-rc.1',
          const PubPackage(
            'packages/demo',
            tag: ReleaseTag(
              pattern: 'v{{version}}',
              latest: true,
            ),
          ),
          ExitCode.invalidFile,
          'latest',
        ),
        (
          'a changelog outside the package, though none is required',
          '1.2.0',
          const PubPackage(
            'packages/demo',
            policy: PublishPolicy(
              requireChangelog: false,
              changelog: '../CHANGELOG.md',
            ),
            tag: ReleaseTag(
              pattern: 'v{{version}}',
            ),
          ),
          ExitCode.invalidFile,
          '../CHANGELOG.md',
        ),
      ]) {
        test('uploads nothing for $what', () async {
          commit(version);
          expect(
            await publishToPub(
              context(),
              faked(
                refused,
                probe: (_, _, _) async => const {},
                pause: (_) async {},
              ),
            ),
            code,
            reason: said.join('\n'),
          );
          expect(said.join('\n'), contains(named));
          expect(ran, isEmpty);
        });
      }

      test('uploads nothing where the tag is at another commit', () async {
        final first = commit('1.2.0');
        git(['tag', '-a', 'demo-v1.2.0', '-m', 'early', first]);
        again();
        expect(
          await publishToPub(
            context(),
            faked(
              package,
              probe: (_, _, _) async => const {},
              pause: (_) async {},
            ),
          ),
          ExitCode.taskFailed,
          reason: said.join('\n'),
        );
        expect(said.last, contains('demo-v1.2.0 is at $first'));
        expect(ran, isEmpty);
      });

      test('says what to tag with when stopped during the wait', () async {
        final sha = commit('1.2.0');
        var stopped = false;
        final stop = Completer<void>();
        final base = context();
        final code = await publishToPub(
          VerbContext(
            args: const [],
            env: const {},
            root: root.path,
            workingDirectory: root.path,
            log: said.add,
            start: base.start,
            collectWith: base.collectWith,
            isInterrupted: () => stopped,
            interrupted: stop.future,
          ),
          faked(
            const PubPackage(
              'packages/demo',
              policy: PublishPolicy(
                waits: [Duration.zero],
              ),
              tag: ReleaseTag(
                remote: 'upstream',
              ),
            ),
            probe: (_, _, _) async => const {},
            pause: (_) async {
              stopped = true;
              stop.complete();
            },
          ),
        );
        expect(code, ExitCode.taskFailed, reason: said.join('\n'));
        expect(said.last, contains('demo 1.2.0 is uploaded'));
        expect(said.last, contains('pubTagRelease'));
        expect(said.last, contains('packages/demo $sha'));
        expect(said.last, contains('upstream'));
      });

      test('tags no version the registry served already', () async {
        commit('1.2.0');
        final code = await publishToPub(
          context(),
          faked(
            package,
            probe: (_, _, _) async => {'1.2.0'},
            pause: (_) async {},
          ),
        );
        expect(code, ExitCode.success);
        expect(here('demo-v1.2.0'), isNull);
        expect(gh, isEmpty);
      });

      test('a tag it cannot make is a 4: the upload stands', () async {
        commit('1.2.0');
        git(['remote', 'set-url', 'origin', p.join(root.path, 'nowhere')]);
        final answers = [
          <String>{},
          <String>{},
          <String>{'1.2.0'},
        ];
        final code = await publishToPub(
          context(),
          faked(
            package,
            probe: (_, _, _) async =>
                answers.length > 1 ? answers.removeAt(0) : answers.first,
            pause: (_) async {},
          ),
        );
        expect(code, ExitCode.continuationFailed, reason: said.join('\n'));
        expect(said.last, contains('make it with pubTagRelease'));
      });

      test(
        'skips tagging when interrupted mid-probe (served or throwing)',
        () async {
          commit('1.2.0');
          for (final throwsOnProbe in [false, true]) {
            said.clear();
            gh.clear();
            var isStopped = false;
            final stop = Completer<void>();
            final ctx = VerbContext(
              args: const [],
              env: const {},
              root: root.path,
              workingDirectory: root.path,
              log: said.add,
              locate: (name, {workingDirectory}) =>
                  name == 'gh' ? '/usr/bin/gh' : null,
              start: (argv, {workingDirectory}) async => ExitCode.success,
              collectWith:
                  (
                    argv, {
                    workingDirectory,
                    env,
                    unsetEnv,
                    includeParentEnvironment = true,
                    timeout,
                    stdin,
                  }) async {
                    if (argv[0] == 'git' && argv[1] == 'status') {
                      return (exitCode: 0, stdout: '', stderr: '');
                    }
                    if (argv[0] == 'git' && argv[1] == 'ls-files') {
                      final r = Process.runSync(
                        'git',
                        argv.skip(1).toList(),
                        workingDirectory: workingDirectory == null
                            ? root.path
                            : p.join(root.path, workingDirectory),
                        stdoutEncoding: utf8,
                        stderrEncoding: utf8,
                      );
                      return (
                        exitCode: r.exitCode,
                        stdout: r.stdout as String,
                        stderr: r.stderr as String,
                      );
                    }
                    if (argv.take(3).join(' ') == 'dart pub publish') {
                      return (
                        exitCode: 0,
                        stdout: _listing,
                        stderr: '',
                      );
                    }
                    return (exitCode: 0, stdout: '', stderr: '');
                  },
              isInterrupted: () => isStopped,
              interrupted: stop.future,
            );
            var callCount = 0;
            final code = await publishToPub(
              ctx,
              faked(
                package,
                probe: (_, _, _) async {
                  callCount++;
                  if (callCount < 3) {
                    return const {};
                  }
                  isStopped = true;
                  stop.complete();
                  if (throwsOnProbe) {
                    throw const RegistryUnavailable('timed out');
                  }
                  return const {'1.2.0'};
                },
                pause: (_) async {},
              ),
            );
            expect(callCount, 3, reason: 'post-upload probe triggered stop');
            expect(code, ExitCode.taskFailed, reason: 'throws=$throwsOnProbe');
            expect(here('demo-v1.2.0'), isNull);
            expect(gh, isEmpty);
          }
        },
      );

      test(
        'falls back to release name on empty changelog section and preserves '
        'unicode + shell metacharacters over stdin',
        () async {
          commit('1.2.0');
          write(
            'packages/demo/CHANGELOG.md',
            '# Changelog\n\n## 1.2.0\n\n## 1.1.0\n',
          );
          git(['add', 'packages/demo/CHANGELOG.md']);
          git(['commit', '-q', '-m', 'empty changelog body']);
          await tagRelease(context(), 'packages/demo');
          expect(ghNotes.last, 'demo 1.2.0');

          const tricky =
              '- Unicode: кириллица & 🚀\n'
              r'- Shell chars: %PATH% | "quoted" $HOME `whoami`';
          write(
            'packages/demo/pubspec.yaml',
            'name: demo\nversion: 1.2.1\n\nenvironment:\n  sdk: ^3.12.0\n',
          );
          write(
            'packages/demo/CHANGELOG.md',
            '# Changelog\n\n## 1.2.1\n\n$tricky\n',
          );
          git(['add', '-A']);
          git(['commit', '-q', '-m', '1.2.1']);
          releaseThere = false;
          await tagRelease(context(), 'packages/demo');
          expect(ghNotes.last, tricky);
        },
      );

      test(
        'refuses prerelease+latest, invalid changelog traversal, empty version '
        'heading check, and interruption',
        () async {
          expect(changelogEntry('## \n\nbody\n', ''), isNull);
          expect(changelogNames('## \n', ''), isFalse);
          commit('1.2.0-rc.1');
          expect(
            await tagRelease(
              context(),
              'packages/demo',
              tag: const ReleaseTag(
                prerelease: true,
                latest: true,
              ),
            ),
            ExitCode.invalidFile,
          );
          expect(
            await tagRelease(
              context(),
              'packages/demo',
              changelog: '../CHANGELOG.md',
            ),
            ExitCode.invalidFile,
          );
          expect(here('demo-v1.2.0-rc.1'), isNull);

          final stopCtx = VerbContext(
            args: const [],
            env: const {},
            root: root.path,
            workingDirectory: root.path,
            log: said.add,
            start: (_, {workingDirectory}) async => 0,
            collectWith:
                (
                  _, {
                  workingDirectory,
                  env,
                  unsetEnv,
                  includeParentEnvironment = true,
                  timeout,
                  stdin,
                }) async => (exitCode: 0, stdout: '', stderr: ''),
            isInterrupted: () => true,
          );
          expect(
            await tagRelease(stopCtx, 'packages/demo'),
            ExitCode.taskFailed,
          );
        },
      );
    });
  });
}
