import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/testing.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/direct_release.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/release_notes.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/ship_verb.dart';
import 'package:xtask_ship/src/windows_config.dart';

typedef _CapturedCall = ({
  List<String> argv,
  String? workingDirectory,
  String? stdin,
});

/// The exit code [run] answers with as a verb, its message in the log.
Future<int> _exitCode(
  RecordingVerbContext verb,
  Future<void> Function(VerbContext context) run,
) => shipVerb('release', run)(verb.context);

void _exitCodeTests() {
  group('what a direct release answers', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('xtask_ship_release_codes_');
      File(p.join(root.path, 'app.exe')).writeAsStringSync('binary');
    });

    tearDown(() => root.deleteSync(recursive: true));

    for (final (name, config) in const [
      ('tag', DirectReleaseConfig(tag: '-v', assets: ['app.exe'])),
      (
        'draft and latest',
        DirectReleaseConfig(
          tag: 'v1',
          assets: ['app.exe'],
          draft: true,
          latest: true,
        ),
      ),
      (
        'prerelease and latest',
        DirectReleaseConfig(
          tag: 'v1',
          assets: ['app.exe'],
          prerelease: true,
          latest: true,
        ),
      ),
      ('target', DirectReleaseConfig(tag: 'v1', assets: [], target: '-x')),
      (
        'repository',
        DirectReleaseConfig(tag: 'v1', assets: [], repository: 'x'),
      ),
      (
        'checksum name',
        DirectReleaseConfig(tag: 'v1', assets: [], checksumFileName: 'a/b'),
      ),
      ('no assets', DirectReleaseConfig(tag: 'v1', assets: [])),
      ('missing asset', DirectReleaseConfig(tag: 'v1', assets: ['none'])),
      (
        'duplicate asset',
        DirectReleaseConfig(tag: 'v1', assets: ['app.exe', 'app.exe']),
      ),
    ]) {
      test('refused $name: 2, nothing started', () async {
        final verb = RecordingVerbContext(
          root: root.path,
          which: (name) => name,
        );
        final code = await _exitCode(
          verb,
          (c) => uploadDirectRelease(c, config),
        );
        expect(code, ExitCode.invalidFile);
        expect(verb.calls, isEmpty);
      });
    }

    // Each row: how `view`, `create` and `upload` end, and at which of them
    // Ctrl-C arrives.
    for (final (name, view, create, upload, stopAt, code) in [
      ('view fails', 70, 0, 0, null, 1),
      ('view cannot start', 3, 0, 0, null, 3),
      ('Ctrl-C during view', 0, 0, 0, 'view', 1),
      ('create fails', null, 70, 0, null, 1),
      ('create cannot start', null, 3, 0, null, 3),
      ('Ctrl-C fails create', null, 70, 0, 'create', 1),
      ('Ctrl-C after create', null, 0, 0, 'create', 4),
      ('upload fails after create', null, 0, 70, null, 4),
      ('upload cannot start after create', null, 0, 3, null, 4),
      ('Ctrl-C during upload after create', null, 0, 0, 'upload', 4),
      ('upload fails', 0, 0, 70, null, 1),
      ('upload cannot start', 0, 0, 3, null, 3),
      ('Ctrl-C during upload', 0, 0, 0, 'upload', 1),
    ]) {
      test('$name: $code', () async {
        late final RecordingVerbContext verb;
        verb = RecordingVerbContext(
          root: root.path,
          which: (name) => name,
          script: (call) {
            final step = call.argv[2];
            if (step == stopAt) {
              verb.interrupt();
            }
            return switch (step) {
              'view' when view == null => answer(
                exitCode: ExitCode.taskFailed,
                stderr: 'release not found',
              ),
              'view' => answer(exitCode: view!),
              'create' => answer(exitCode: create),
              _ => answer(exitCode: upload),
            };
          },
        );
        final answered = await _exitCode(
          verb,
          (c) => uploadDirectRelease(
            c,
            const DirectReleaseConfig(tag: 'v1', assets: ['app.exe']),
          ),
        );
        expect(answered, code);
      });
    }

    test('returns the tag, what was uploaded and who created it', () async {
      for (final existing in [false, true]) {
        final verb = RecordingVerbContext(
          root: root.path,
          which: (name) => name,
          script: (call) => call.argv[2] == 'view' && !existing
              ? answer(
                  exitCode: ExitCode.taskFailed,
                  stderr: 'release not found',
                )
              : answer(),
        );

        final result = await uploadDirectRelease(
          verb.context,
          const DirectReleaseConfig(tag: 'v1', assets: ['app.exe']),
        );

        expect(result.tag, 'v1');
        expect(result.createdRelease, !existing);
        expect(result.assetNames, ['app.exe', 'SHA256SUMS.txt']);
      }
    });

    test('gh is missing: 3', () async {
      final verb = RecordingVerbContext(root: root.path, which: (_) => null);
      final code = await _exitCode(
        verb,
        (c) => uploadDirectRelease(
          c,
          const DirectReleaseConfig(tag: 'v1', assets: ['app.exe']),
        ),
      );
      expect(code, ExitCode.missingTool);
    });

    test('already stopped: 1, nothing started', () async {
      final verb = RecordingVerbContext(root: root.path, which: (name) => name)
        ..interrupt();
      final code = await _exitCode(
        verb,
        (c) => uploadDirectRelease(
          c,
          const DirectReleaseConfig(tag: 'v1', assets: ['app.exe']),
        ),
      );
      expect(code, ExitCode.taskFailed);
      expect(verb.calls, isEmpty);
    });
  });
}

void main() {
  _exitCodeTests();

  late Directory root;
  late List<String> logs;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_direct_rel_root_');
    logs = <String>[];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    Map<String, String?> tools = const {},
    Future<Captured> Function(_CapturedCall call)? onCapture,
    bool Function()? isInterrupted,
  }) => VerbContext(
    args: const [],
    env: const {},
    root: root.path,
    workingDirectory: root.path,
    log: logs.add,
    startWith:
        (
          argv, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
          timeout,
          stdin,
        }) async => ExitCode.success,
    locateWith:
        (
          name, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
        }) => tools[name],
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
          final call = (
            argv: List<String>.from(argv),
            workingDirectory: workingDirectory,
            stdin: stdin,
          );
          if (onCapture != null) {
            return onCapture(call);
          }
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
    isInterrupted: isInterrupted,
  );

  group('generateSha256Sums', () {
    test(
      'produces sorted GNU sha256sum lines matching FIPS 180-4 vectors '
      'via streaming SHA-256',
      () async {
        final fileZ = File(p.join(root.path, 'z_empty.bin'))
          ..writeAsBytesSync(const []);
        final fileA = File(p.join(root.path, 'a_abc.txt'))
          ..writeAsBytesSync(utf8.encode('abc'));
        // NIST FIPS 180-4 1,000,000 'a' vector (exercises multi-chunk stream).
        final fileM = File(p.join(root.path, 'm_million.txt'))
          ..writeAsBytesSync(List<int>.filled(1000000, 0x61));

        final sums = await generateSha256Sums([fileZ, fileM, fileA]);

        // Known NIST FIPS 180-4 SHA-256 vectors:
        const abcDigest =
            'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
        const millionADigest =
            'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0';
        const emptyDigest =
            'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
        expect(
          sums,
          '$abcDigest  a_abc.txt\n'
          '$millionADigest  m_million.txt\n'
          '$emptyDigest  z_empty.bin\n',
        );
        expect(await generateSha256Sums(const []), '');
      },
    );

    test('rejects duplicate basenames and missing files', () async {
      final f1 = File(p.join(root.path, 'win', 'app.zip'))
        ..createSync(recursive: true)
        ..writeAsStringSync('win');
      final f2 = File(p.join(root.path, 'mac', 'app.zip'))
        ..createSync(recursive: true)
        ..writeAsStringSync('mac');

      await expectLater(
        generateSha256Sums([f1, f2]),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'duplicate', contains('duplicate')),
        ),
      );

      await expectLater(
        generateSha256Sums([File(p.join(root.path, 'missing.zip'))]),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
    });
  });

  group('uploadDirectRelease & directReleaseUpload', () {
    test('returns ExitCode.missingTool (3) when gh is absent', () async {
      final asset = File(p.join(root.path, 'dist', 'app.exe'))
        ..createSync(recursive: true)
        ..writeAsStringSync('binary');
      final ctx = makeContext();

      final verb = directReleaseUpload(
        DirectReleaseConfig(tag: 'v1.0.0', assets: [asset.path]),
      );
      expect(await verb(ctx), ExitCode.missingTool);
    });

    test(
      'creates new release with notes via stdin and uploads assets + '
      'SHA256SUMS.txt',
      () async {
        File(p.join(root.path, 'CHANGELOG.md')).writeAsStringSync(
          '# Changelog\n\n## 1.2.3\n\n'
          '- Added Windows installer\n- Fixed crash\n',
        );
        final winExe = File(p.join(root.path, 'dist', 'app-win.exe'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(utf8.encode('abc'));
        final macDmg = File(p.join(root.path, 'dist', 'app-mac.dmg'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(const []);

        final calls = <_CapturedCall>[];
        String? capturedSumsPath;
        String? capturedSumsContent;

        final ctx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          onCapture: (call) async {
            calls.add(call);
            if (call.argv[1] == 'release' && call.argv[2] == 'view') {
              return (
                exitCode: 1,
                stdout: '',
                stderr: 'release not found',
              );
            }
            if (call.argv[1] == 'release' && call.argv[2] == 'upload') {
              capturedSumsPath = call.argv.last;
              expect(p.basename(capturedSumsPath!), 'SHA256SUMS.txt');
              capturedSumsContent = File(capturedSumsPath!).readAsStringSync();
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        final code = await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            DirectReleaseConfig(
              tag: 'v1.2.3',
              title: 'MyApp v1.2.3',
              assets: ['dist/app-win.exe', macDmg.path],
              releaseNotes: const ChangelogReleaseNotes(),
              prerelease: true,
              draft: true,
              latest: false,
              repository: 'acme/myapp',
            ),
          ),
        )(ctx);

        expect(code, ExitCode.success);
        expect(calls, hasLength(3));

        // 1. gh release view
        expect(calls[0].argv, [
          '/usr/bin/gh',
          'release',
          'view',
          'v1.2.3',
          '--repo',
          'acme/myapp',
        ]);

        // 2. gh release create with --notes-file - and stdin
        expect(calls[1].argv, [
          '/usr/bin/gh',
          'release',
          'create',
          'v1.2.3',
          '--repo',
          'acme/myapp',
          '--title',
          'MyApp v1.2.3',
          '--prerelease',
          '--draft',
          '--latest=false',
          '--notes-file',
          '-',
        ]);
        expect(calls[1].stdin, '- Added Windows installer\n- Fixed crash');

        // 3. gh release upload --clobber -- with both assets + SHA256SUMS.txt
        expect(calls[2].argv, [
          '/usr/bin/gh',
          'release',
          'upload',
          'v1.2.3',
          '--repo',
          'acme/myapp',
          '--clobber',
          '--',
          winExe.path,
          macDmg.path,
          capturedSumsPath,
        ]);

        const emptyDigest =
            'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
        const abcDigest =
            'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
        expect(
          capturedSumsContent,
          '$emptyDigest  app-mac.dmg\n'
          '$abcDigest  app-win.exe\n',
        );

        // Scratch checksum file cleaned up after uploadDirectRelease returns.
        expect(File(capturedSumsPath!).existsSync(), isFalse);
      },
    );

    test(
      'skips gh release create when release already exists and uploads assets',
      () async {
        final asset = File(p.join(root.path, 'app.tar.gz'))
          ..writeAsStringSync('payload');
        final calls = <_CapturedCall>[];
        final ctx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          onCapture: (call) async {
            calls.add(call);
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        final code = await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            DirectReleaseConfig(
              tag: 'v2.0.0',
              assets: [asset.path],
              generateChecksums: false,
              clobber: false,
            ),
          ),
        )(ctx);

        expect(code, ExitCode.success);
        expect(calls, hasLength(2));
        expect(calls[0].argv, ['/usr/bin/gh', 'release', 'view', 'v2.0.0']);
        expect(calls[1].argv, [
          '/usr/bin/gh',
          'release',
          'upload',
          'v2.0.0',
          '--',
          asset.path,
        ]);
      },
    );

    test(
      'returns ExitCode.continuationFailed (4) when release was created but '
      'asset upload fails',
      () async {
        final asset = File(p.join(root.path, 'app.exe'))
          ..writeAsStringSync('binary');
        final ctx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          onCapture: (call) async {
            if (call.argv[2] == 'view') {
              return (exitCode: 1, stdout: '', stderr: 'release not found');
            }
            if (call.argv[2] == 'create') {
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            }
            if (call.argv[2] == 'upload') {
              return (exitCode: 1, stdout: '', stderr: 'HTTP 502 upload error');
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        final code = await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            DirectReleaseConfig(tag: 'v3.0.0', assets: [asset.path]),
          ),
        )(ctx);

        expect(code, ExitCode.continuationFailed);
        expect(
          logs.any((l) => l.contains('was created') && l.contains('re-run')),
          isTrue,
        );
      },
    );

    test(
      'returns ExitCode.taskFailed (1) when upload fails on an already '
      'existing release',
      () async {
        final asset = File(p.join(root.path, 'app.exe'))
          ..writeAsStringSync('binary');
        final ctx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          onCapture: (call) async {
            if (call.argv[2] == 'view') {
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            }
            return (exitCode: 1, stdout: '', stderr: 'upload failed');
          },
        );

        final code = await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            DirectReleaseConfig(tag: 'v3.0.0', assets: [asset.path]),
          ),
        )(ctx);
        expect(code, ExitCode.taskFailed);
      },
    );

    test(
      'refuses invalid tags, prerelease+latest, missing assets, duplicate '
      'basenames, and checksum filename collisions with ExitCode.invalidFile',
      () async {
        final f1 = File(p.join(root.path, 'a', 'app.zip'))
          ..createSync(recursive: true)
          ..writeAsStringSync('1');
        final f2 = File(p.join(root.path, 'b', 'app.zip'))
          ..createSync(recursive: true)
          ..writeAsStringSync('2');
        final sumsCollision = File(p.join(root.path, 'SHA256SUMS.txt'))
          ..writeAsStringSync('manual');

        final ctx = makeContext(tools: {'gh': '/usr/bin/gh'});

        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(tag: '--bad-tag', assets: [f1.path]),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v1.0.0-rc.1',
                assets: [f1.path],
                prerelease: true,
                latest: true,
              ),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              const DirectReleaseConfig(tag: 'v1.0.0', assets: []),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              const DirectReleaseConfig(
                tag: 'v1.0.0',
                assets: ['nonexistent.exe'],
              ),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(tag: 'v1.0.0', assets: [f1.path, f2.path]),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(tag: 'v1.0.0', assets: [sumsCollision.path]),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        // draft + latest is invalid on GitHub Releases.
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v1.0.0',
                assets: [f1.path],
                draft: true,
                latest: true,
              ),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        // Checksum file names with CR/LF or `#` are refused.
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v1.0.0',
                assets: [f1.path],
                checksumFileName: 'SUMS\n.txt',
              ),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v1.0.0',
                assets: [f1.path],
                checksumFileName: 'SUMS#1.txt',
              ),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        // Asset basenames containing `#` are refused.
        final hashAsset = File(p.join(root.path, 'app#1.zip'))
          ..writeAsStringSync('hash');
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(tag: 'v1.0.0', assets: [hashAsset.path]),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
      },
    );

    test(
      'fails immediately when gh release view returns auth error (exit 4) or '
      'transient non-404 error without calling gh release create',
      () async {
        final asset = File(p.join(root.path, 'app.exe'))
          ..writeAsStringSync('binary');

        // 1. Exit 4 (gh auth failure) must never call create.
        final authCalls = <_CapturedCall>[];
        final authCtx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          onCapture: (call) async {
            authCalls.add(call);
            return (
              exitCode: 4,
              stdout: '',
              stderr: 'authentication required',
            );
          },
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v4.0.0',
                assets: [asset.path],
                draft: true,
              ),
            ),
          )(authCtx),
          ExitCode.taskFailed,
        );
        expect(authCalls, hasLength(1));
        expect(authCalls.single.argv[2], 'view');

        // 2. Exit 1 with HTTP 502 transient error must never call create.
        final transientCalls = <_CapturedCall>[];
        final transientCtx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          onCapture: (call) async {
            transientCalls.add(call);
            return (exitCode: 1, stdout: '', stderr: 'HTTP 502: Bad Gateway');
          },
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v4.0.0',
                assets: [asset.path],
                draft: true,
              ),
            ),
          )(transientCtx),
          ExitCode.taskFailed,
        );
        expect(transientCalls, hasLength(1));

        // 3. `gh release view` reports a missing release as `release not found`
        // (cli/cli pkg/cmd/release/shared/fetch.go: ErrReleaseNotFound, which
        // `fetchReleasePath` returns for every 404), and that DOES proceed to
        // gh release create.
        final notFoundCalls = <_CapturedCall>[];
        final notFoundCtx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          onCapture: (call) async {
            notFoundCalls.add(call);
            if (call.argv[2] == 'view') {
              return (exitCode: 1, stdout: '', stderr: 'release not found');
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v4.0.0',
                assets: [asset.path],
                generateChecksums: false,
              ),
            ),
          )(notFoundCtx),
          ExitCode.success,
        );
        expect(notFoundCalls.map((c) => c.argv[2]).toList(), [
          'view',
          'create',
          'upload',
        ]);
      },
    );

    test(
      'does not treat an unrelated `404` in gh release view stderr as a '
      'missing release',
      () async {
        final asset = File(p.join(root.path, 'app.exe'))
          ..writeAsStringSync('binary');
        for (final stderr in const [
          // gh turns every 404 into `release not found`, so this text is not
          // something `gh release view` prints for a missing release.
          'HTTP 404: Not Found',
          'dial tcp 10.0.4.4:404: connect: connection refused',
        ]) {
          final calls = <_CapturedCall>[];
          final ctx = makeContext(
            tools: {'gh': '/usr/bin/gh'},
            onCapture: (call) async {
              calls.add(call);
              return (exitCode: 1, stdout: '', stderr: stderr);
            },
          );
          expect(
            await shipVerb(
              'release',
              (c) => uploadDirectRelease(
                c,
                DirectReleaseConfig(tag: 'v4.0.0', assets: [asset.path]),
              ),
            )(ctx),
            ExitCode.taskFailed,
            reason: stderr,
          );
          expect(calls.map((c) => c.argv[2]), ['view'], reason: stderr);
        }
      },
    );

    test('treats a backslash as a glob character only on a host that is '
        'not Windows', () async {
      // Go's hasMeta counts `\\` as a pattern character everywhere but
      // Windows, where it is the path separator; the host passed in decides.
      final calls = <_CapturedCall>[];
      final ctx = makeContext(
        tools: {'gh': '/usr/bin/gh'},
        onCapture: (call) async {
          calls.add(call);
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
      );
      final asset = File(p.join(root.path, r'app\1.zip'))
        ..writeAsStringSync('x');
      final config = DirectReleaseConfig(
        tag: 'v1.0.0',
        assets: [asset.path],
        generateChecksums: false,
      );
      expect(
        await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            config,
            host: ShipHost.fake(isLinux: true),
          ),
        )(ctx),
        ExitCode.invalidFile,
      );
      expect(calls, isEmpty);
      expect(
        await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            config,
            host: ShipHost.fake(isWindows: true),
          ),
        )(ctx),
        ExitCode.success,
      );
      expect(calls, isNotEmpty);
    });

    test(
      'refuses asset paths that `gh release upload` would expand as globs '
      'and passes repo-relative paths when the root has glob characters',
      () async {
        // cli/cli pkg/cmd/release/shared/upload.go AssetsFromArgs passes every
        // argument without `#` through filepath.Glob and fails with `no
        // matches found` when nothing matches; Go's hasMeta treats `*?[` (and
        // `\` outside Windows) as pattern characters.
        final calls = <_CapturedCall>[];
        final ctx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          onCapture: (call) async {
            calls.add(call);
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );
        final bracket = File(p.join(root.path, 'app[1].zip'))
          ..writeAsStringSync('x');
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(tag: 'v1.0.0', assets: [bracket.path]),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(calls, isEmpty);
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v1.0.0',
                assets: [bracket.path],
                generateChecksums: false,
              ),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        final plain = File(p.join(root.path, 'app.zip'))
          ..writeAsStringSync('x');
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v1.0.0',
                assets: [plain.path],
                checksumFileName: 'SUMS[1].txt',
              ),
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(calls, isEmpty);

        final globRoot = Directory.systemTemp.createTempSync(
          'xtask_ship_glob[1]_root_',
        );
        addTearDown(() {
          if (globRoot.existsSync()) {
            globRoot.deleteSync(recursive: true);
          }
        });
        final asset = File(p.join(globRoot.path, 'dist', 'app.zip'))
          ..createSync(recursive: true)
          ..writeAsStringSync('payload');
        final globCalls = <_CapturedCall>[];
        final globCtx = VerbContext(
          args: const [],
          env: const {},
          root: globRoot.path,
          workingDirectory: globRoot.path,
          log: logs.add,
          start: (_, {workingDirectory}) async => ExitCode.success,
          locateWith:
              (
                name, {
                workingDirectory,
                env,
                unsetEnv,
                includeParentEnvironment = true,
              }) => name == 'gh' ? '/usr/bin/gh' : null,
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
                globCalls.add((
                  argv: List<String>.from(argv),
                  workingDirectory: workingDirectory,
                  stdin: stdin,
                ));
                if (argv[2] == 'view') {
                  return (exitCode: 1, stdout: '', stderr: 'release not found');
                }
                return (exitCode: ExitCode.success, stdout: '', stderr: '');
              },
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'v1.0.0',
                assets: [asset.path],
                generateChecksums: false,
              ),
            ),
          )(globCtx),
          ExitCode.success,
        );
        expect(globCalls.last.argv.skip(globCalls.last.argv.indexOf('--')), [
          '--',
          p.join('dist', 'app.zip'),
        ]);
      },
    );

    test(
      'passes repo-relative asset paths when workspace root contains `#` and '
      'does not mangle non-version `-v` or leading `v` tags',
      () async {
        final hashRoot = Directory.systemTemp.createTempSync(
          'xtask_ship_hash#root_',
        );
        addTearDown(() {
          if (hashRoot.existsSync()) {
            hashRoot.deleteSync(recursive: true);
          }
        });

        File(p.join(hashRoot.path, 'CHANGELOG.md')).writeAsStringSync(
          '# Changelog\n\n'
          '## my-vibe-1.0.0\n\n- Kept vibe tag intact.\n\n'
          '## version-2.0.0\n\n- Kept version prefix intact.\n\n'
          '## 3.1.4\n\n- Extracted prefixed semver.\n',
        );
        final asset = File(p.join(hashRoot.path, 'dist', 'app.zip'))
          ..createSync(recursive: true)
          ..writeAsStringSync('payload');

        final calls = <_CapturedCall>[];
        final hashCtx = VerbContext(
          args: const [],
          env: const {},
          root: hashRoot.path,
          workingDirectory: hashRoot.path,
          log: logs.add,
          start: (_, {workingDirectory}) async => ExitCode.success,
          locateWith:
              (
                name, {
                workingDirectory,
                env,
                unsetEnv,
                includeParentEnvironment = true,
              }) => name == 'gh' ? '/usr/bin/gh' : null,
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
                calls.add((
                  argv: List<String>.from(argv),
                  workingDirectory: workingDirectory,
                  stdin: stdin,
                ));
                if (argv[2] == 'view') {
                  return (
                    exitCode: 1,
                    stdout: '',
                    stderr: 'release not found',
                  );
                }
                return (exitCode: ExitCode.success, stdout: '', stderr: '');
              },
        );

        // 1. Tag `my-vibe-1.0.0` must NOT strip `-v` from `-vibe`, and asset
        // under `#` root must be passed as repo-relative path after `--`.
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'my-vibe-1.0.0',
                assets: [asset.path],
                releaseNotes: const ChangelogReleaseNotes(),
                generateChecksums: false,
              ),
            ),
          )(hashCtx),
          ExitCode.success,
        );
        expect(calls[1].stdin, '- Kept vibe tag intact.');
        expect(calls[2].workingDirectory, hashRoot.path);
        expect(calls[2].argv, [
          '/usr/bin/gh',
          'release',
          'upload',
          'my-vibe-1.0.0',
          '--clobber',
          '--',
          p.join('dist', 'app.zip'),
        ]);

        // 2. Tag `version-2.0.0` must NOT strip leading `v` from `version`.
        calls.clear();
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'version-2.0.0',
                assets: [asset.path],
                releaseNotes: const ChangelogReleaseNotes(),
                generateChecksums: false,
              ),
            ),
          )(hashCtx),
          ExitCode.success,
        );
        expect(calls[1].stdin, '- Kept version prefix intact.');

        // 3. Tag `app-v3.1.4` DOES strip `-v` before digit.
        calls.clear();
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              DirectReleaseConfig(
                tag: 'app-v3.1.4',
                assets: [asset.path],
                releaseNotes: const ChangelogReleaseNotes(),
                generateChecksums: false,
              ),
            ),
          )(hashCtx),
          ExitCode.success,
        );
        expect(calls[1].stdin, '- Extracted prefixed semver.');
      },
    );

    test('passes --target so the tag is created at the built commit', () async {
      File(p.join(root.path, 'app.exe')).writeAsBytesSync([1]);
      final calls = <_CapturedCall>[];
      final ctx = makeContext(
        tools: {'gh': '/usr/bin/gh'},
        onCapture: (call) async {
          calls.add(call);
          if (call.argv[2] == 'view') {
            return (exitCode: 1, stdout: '', stderr: 'release not found');
          }
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
      );
      final code = await shipVerb(
        'release',
        (c) => uploadDirectRelease(
          c,
          const DirectReleaseConfig(
            tag: 'v1.0.0',
            assets: ['app.exe'],
            generateChecksums: false,
            target: 'abc123',
          ),
        ),
      )(ctx);
      expect(code, ExitCode.success);
      final create = calls.firstWhere((c) => c.argv[2] == 'create').argv;
      expect(create, containsAllInOrder(['--target', 'abc123']));

      expect(
        await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            const DirectReleaseConfig(
              tag: 'v1.0.0',
              assets: ['app.exe'],
              target: '--evil',
            ),
          ),
        )(ctx),
        ExitCode.invalidFile,
      );
    });

    test(
      'returns exit 4 on interruption right after gh release create exit 0',
      () async {
        File(p.join(root.path, 'app.exe')).writeAsBytesSync([1]);
        var interrupted = false;
        final ctx = makeContext(
          tools: {'gh': '/usr/bin/gh'},
          isInterrupted: () => interrupted,
          onCapture: (call) async {
            if (call.argv[2] == 'view') {
              return (exitCode: 1, stdout: '', stderr: 'release not found');
            }
            if (call.argv[2] == 'create') {
              interrupted = true;
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );
        expect(
          await shipVerb(
            'release',
            (c) => uploadDirectRelease(
              c,
              const DirectReleaseConfig(tag: 'v1.0.0', assets: ['app.exe']),
            ),
          )(ctx),
          ExitCode.continuationFailed,
        );
      },
    );

    test('an interruption while gh release create fails says the release may '
        'exist, and uploads nothing', () async {
      File(p.join(root.path, 'app.exe')).writeAsBytesSync([1]);
      var interrupted = false;
      final subcommands = <String>[];
      final ctx = makeContext(
        tools: {'gh': '/usr/bin/gh'},
        isInterrupted: () => interrupted,
        onCapture: (call) async {
          subcommands.add(call.argv[2]);
          if (call.argv[2] == 'view') {
            return (exitCode: 1, stdout: '', stderr: 'release not found');
          }
          interrupted = true;
          return (exitCode: 130, stdout: '', stderr: '');
        },
      );

      expect(
        await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            const DirectReleaseConfig(tag: 'v1.0.0', assets: ['app.exe']),
          ),
        )(ctx),
        ExitCode.taskFailed,
      );
      expect(subcommands, ['view', 'create']);
      expect(logs.join('\n'), contains('may or may not have been created'));
    });

    test('refuses an asset that exists outside the repository, before gh is '
        'run', () async {
      final outside = Directory.systemTemp.createTempSync(
        'xtask_ship_direct_rel_out_',
      );
      addTearDown(() => outside.deleteSync(recursive: true));
      final secret = File(p.join(outside.path, 'secret.exe'))
        ..writeAsBytesSync([1]);
      var ran = 0;
      final ctx = makeContext(
        tools: {'gh': '/usr/bin/gh'},
        onCapture: (call) async {
          ran++;
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
      );

      expect(
        await shipVerb(
          'release',
          (c) => uploadDirectRelease(
            c,
            DirectReleaseConfig(
              tag: 'v1.0.0',
              assets: [p.relative(secret.path, from: root.path)],
            ),
          ),
        )(ctx),
        ExitCode.invalidFile,
      );
      expect(
        logs.join('\n'),
        allOf(
          contains('invalid direct release asset '),
          contains('outside the repository'),
        ),
      );
      expect(ran, 0);
    });
  });
}
