import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/direct_release.dart';
import 'package:xtask_ship/src/release_notes.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/windows_config.dart';

typedef _CapturedCall = ({
  List<String> argv,
  String? workingDirectory,
  String? stdin,
});

void main() {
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
    test('produces sorted GNU sha256sum lines matching FIPS 180-4 vectors', () {
      final fileZ = File(p.join(root.path, 'z_empty.bin'))
        ..writeAsBytesSync(const []);
      final fileA = File(p.join(root.path, 'a_abc.txt'))
        ..writeAsBytesSync(utf8.encode('abc'));

      final sums = generateSha256Sums([fileZ, fileA]);

      // Known NIST FIPS 180-4 SHA-256 vectors:
      const abcDigest =
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
      const emptyDigest =
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
      expect(
        sums,
        '$abcDigest  a_abc.txt\n'
        '$emptyDigest  z_empty.bin\n',
      );
      expect(generateSha256Sums(const []), '');
    });

    test('rejects duplicate basenames and missing files', () {
      final f1 = File(p.join(root.path, 'win', 'app.zip'))
        ..createSync(recursive: true)
        ..writeAsStringSync('win');
      final f2 = File(p.join(root.path, 'mac', 'app.zip'))
        ..createSync(recursive: true)
        ..writeAsStringSync('mac');

      expect(
        () => generateSha256Sums([f1, f2]),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'duplicate', contains('duplicate')),
        ),
      );

      expect(
        () => generateSha256Sums([File(p.join(root.path, 'missing.zip'))]),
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

  group('shipDirectRelease & directReleaseUpload', () {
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

        final code = await shipDirectRelease(
          ctx,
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
        );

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

        // 3. gh release upload --clobber with both assets + SHA256SUMS.txt
        expect(calls[2].argv, [
          '/usr/bin/gh',
          'release',
          'upload',
          'v1.2.3',
          '--repo',
          'acme/myapp',
          '--clobber',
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

        // Scratch checksum file cleaned up after shipDirectRelease returns.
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

        final code = await shipDirectRelease(
          ctx,
          DirectReleaseConfig(
            tag: 'v2.0.0',
            assets: [asset.path],
            generateChecksums: false,
            clobber: false,
          ),
        );

        expect(code, ExitCode.success);
        expect(calls, hasLength(2));
        expect(calls[0].argv, ['/usr/bin/gh', 'release', 'view', 'v2.0.0']);
        expect(calls[1].argv, [
          '/usr/bin/gh',
          'release',
          'upload',
          'v2.0.0',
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
              return (exitCode: 1, stdout: '', stderr: 'not found');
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

        final code = await shipDirectRelease(
          ctx,
          DirectReleaseConfig(tag: 'v3.0.0', assets: [asset.path]),
        );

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

        final code = await shipDirectRelease(
          ctx,
          DirectReleaseConfig(tag: 'v3.0.0', assets: [asset.path]),
        );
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
          await shipDirectRelease(
            ctx,
            DirectReleaseConfig(tag: '--bad-tag', assets: [f1.path]),
          ),
          ExitCode.invalidFile,
        );
        expect(
          await shipDirectRelease(
            ctx,
            DirectReleaseConfig(
              tag: 'v1.0.0-rc.1',
              assets: [f1.path],
              prerelease: true,
              latest: true,
            ),
          ),
          ExitCode.invalidFile,
        );
        expect(
          await shipDirectRelease(
            ctx,
            const DirectReleaseConfig(tag: 'v1.0.0', assets: []),
          ),
          ExitCode.invalidFile,
        );
        expect(
          await shipDirectRelease(
            ctx,
            const DirectReleaseConfig(
              tag: 'v1.0.0',
              assets: ['nonexistent.exe'],
            ),
          ),
          ExitCode.invalidFile,
        );
        expect(
          await shipDirectRelease(
            ctx,
            DirectReleaseConfig(tag: 'v1.0.0', assets: [f1.path, f2.path]),
          ),
          ExitCode.invalidFile,
        );
        expect(
          await shipDirectRelease(
            ctx,
            DirectReleaseConfig(tag: 'v1.0.0', assets: [sumsCollision.path]),
          ),
          ExitCode.invalidFile,
        );
      },
    );
  });
}
