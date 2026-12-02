import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

void main() {
  late Directory root;
  late Directory outside;
  late List<String> logs;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_secret_root_');
    outside = Directory.systemTemp.createTempSync('xtask_ship_secret_out_');
    logs = [];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
    if (outside.existsSync()) {
      outside.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    Map<String, String> env = const {},
    Future<int> Function(List<String> argv, {String? workingDirectory})? start,
    Future<Captured> Function(
      List<String> argv, {
      String? workingDirectory,
      Duration? timeout,
    })?
    collect,
    bool Function()? isInterrupted,
  }) => VerbContext(
    args: const [],
    env: env,
    root: root.path,
    workingDirectory: root.path,
    log: logs.add,
    start: start ?? (_, {workingDirectory}) async => ExitCode.success,
    collect: collect,
    isInterrupted: isInterrupted,
  );

  group('ShipException', () {
    test('carries message and valid ExitCode mapping', () {
      const e1 = ShipException('failed');
      expect(e1.exitCode, ExitCode.taskFailed);
      expect('$e1', 'failed');

      const e2 = SecretException('missing key');
      expect(e2, isA<ShipException>());
      expect(e2.exitCode, ExitCode.invalidFile);

      const e3 = ShipException('missing tool', exitCode: ExitCode.missingTool);
      expect(e3.exitCode, ExitCode.missingTool);

      const e4 = ShipException(
        'uploaded, post-step failed',
        exitCode: ExitCode.continuationFailed,
      );
      expect(e4.exitCode, ExitCode.continuationFailed);
    });
  });

  group('InlineSecret & EnvSecret', () {
    test('InlineSecret never exposes value in toString()', () {
      const secret = InlineSecret('super-secret-token-123');
      expect('$secret', isNot(contains('super-secret-token-123')));
      expect('$secret', contains('<redacted>'));
    });

    test('resolves utf8, base64, and rawFilePath from InlineSecret and '
        'EnvSecret', () async {
      final rawFile = File(p.join(outside.path, 'key.bin'))
        ..writeAsBytesSync([0x01, 0x02, 0xFE, 0xFF]);
      final relFile = File(p.join(root.path, 'local.key'))
        ..writeAsStringSync('local-file-secret');

      final ctx = makeContext(
        env: {
          'PLAIN': 'hello-world',
          'B64': '  aGVs\nbG8t\r\nYmFzZTY0  ',
          'ABS_PATH': rawFile.path,
          'REL_PATH': 'local.key',
        },
      );

      expect(
        await resolveSecretString(ctx, const EnvSecret('PLAIN')),
        'hello-world',
      );
      expect(
        await resolveSecretString(
          ctx,
          const EnvSecret('B64', encoding: SecretEncoding.base64),
        ),
        'hello-base64',
      );
      expect(
        await resolveSecretBytes(
          ctx,
          const EnvSecret('ABS_PATH', encoding: SecretEncoding.rawFilePath),
        ),
        Uint8List.fromList([0x01, 0x02, 0xFE, 0xFF]),
      );
      expect(
        await resolveSecretString(
          ctx,
          const EnvSecret('REL_PATH', encoding: SecretEncoding.rawFilePath),
        ),
        'local-file-secret',
      );
      expect(
        await resolveSecretString(
          ctx,
          InlineSecret(
            base64.encode(utf8.encode('inline-b64')),
            encoding: SecretEncoding.base64,
          ),
        ),
        'inline-b64',
      );
      expect(relFile.existsSync(), isTrue);
    });

    test('supports Windows case-insensitive env lookup via ShipHost', () async {
      final ctx = makeContext(env: {'apple_key': 'p8-content'});
      expect(
        await resolveSecretString(
          ctx,
          const EnvSecret('APPLE_KEY'),
          host: ShipHost.fake(isWindows: true),
        ),
        'p8-content',
      );
      await expectLater(
        resolveSecretString(
          ctx,
          const EnvSecret('APPLE_KEY'),
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<SecretException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'message', contains('APPLE_KEY')),
        ),
      );
    });

    test('throws SecretException without leaking secret bytes on bad base64 '
        'or bad UTF-8', () async {
      const secretPayload = 'NOT!VALID!BASE64!SECRET!9999';
      final ctx = makeContext(env: {'BROKEN_B64': secretPayload});
      await expectLater(
        resolveSecretBytes(
          ctx,
          const EnvSecret('BROKEN_B64', encoding: SecretEncoding.base64),
        ),
        throwsA(
          isA<SecretException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'message', contains('BROKEN_B64'))
              .having(
                (e) => e.message,
                'no leak',
                isNot(contains(secretPayload)),
              ),
        ),
      );

      final badUtf8 = File(p.join(outside.path, 'bad.bin'))
        ..writeAsBytesSync([0xFF, 0xFE, 0xFD]);
      await expectLater(
        resolveSecretString(ctx, FileSecret(badUtf8.path)),
        throwsA(
          isA<SecretException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
    });
  });

  group('FileSecret with real git', () {
    void runGit(List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: root.path);
      if (result.exitCode != 0) {
        fail('git ${args.join(' ')} failed: ${result.stderr}');
      }
    }

    VerbContext gitContext() => makeContext(
      collect: (argv, {workingDirectory, timeout}) async {
        final result = await Process.run(
          argv.first,
          argv.skip(1).toList(),
          workingDirectory: workingDirectory ?? root.path,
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

    setUp(() {
      runGit(['init', '-q']);
      runGit(['config', 'user.name', 'tester']);
      runGit(['config', 'user.email', 'tester@example.com']);
    });

    test(
      'refuses git-tracked secret files by default and allows opt-out',
      () async {
        File(p.join(root.path, 'secrets', 'signing.p12'))
          ..createSync(recursive: true)
          ..writeAsStringSync('tracked-secret');
        runGit(['add', 'secrets/signing.p12']);
        runGit(['commit', '-q', '-m', 'accidental commit']);

        final ctx = gitContext();
        await expectLater(
          resolveSecretString(ctx, const FileSecret('secrets/signing.p12')),
          throwsA(
            isA<SecretException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having((e) => e.message, 'message', contains('git-tracked'))
                .having(
                  (e) => e.message,
                  'no leak',
                  isNot(contains('tracked-secret')),
                ),
          ),
        );

        expect(
          await resolveSecretString(
            ctx,
            const FileSecret('secrets/signing.p12', refuseGitTracked: false),
          ),
          'tracked-secret',
        );
      },
    );

    test('allows untracked local secret files and external files', () async {
      File(p.join(root.path, 'local.p8')).writeAsStringSync('untracked-p8');
      final external = File(p.join(outside.path, 'ext.p8'))
        ..writeAsStringSync('external-p8');

      final ctx = gitContext();
      expect(
        await resolveSecretString(ctx, const FileSecret('local.p8')),
        'untracked-p8',
      );
      expect(
        await resolveSecretString(ctx, FileSecret(external.path)),
        'external-p8',
      );
    });

    test(
      'refuses symlink outside repo pointing to tracked secret file',
      () async {
        final tracked = File(p.join(root.path, 'tracked.key'))
          ..writeAsStringSync('tracked-key');
        runGit(['add', 'tracked.key']);
        runGit(['commit', '-q', '-m', 'add key']);

        final link = Link(p.join(outside.path, 'alias.key'))
          ..createSync(tracked.path);

        await expectLater(
          resolveSecretString(gitContext(), FileSecret(link.path)),
          throwsA(
            isA<SecretException>().having(
              (e) => e.message,
              'message',
              contains('git-tracked'),
            ),
          ),
        );
      },
    );

    test(
      'allows file inside non-git directory when git reports exit 128',
      () async {
        final nonGitRoot = Directory.systemTemp.createTempSync('xtask_nongit_');
        addTearDown(() => nonGitRoot.deleteSync(recursive: true));
        File(p.join(nonGitRoot.path, 'key.txt')).writeAsStringSync('plain-key');

        final ctx = VerbContext(
          args: const [],
          env: const {},
          root: nonGitRoot.path,
          workingDirectory: nonGitRoot.path,
          log: logs.add,
          start: (_, {workingDirectory}) async => ExitCode.success,
          collect: (argv, {workingDirectory, timeout}) async => (
            exitCode: 128,
            stdout: '',
            stderr: 'fatal: not a git repository (or any of the parent dirs)',
          ),
        );

        expect(
          await resolveSecretString(ctx, const FileSecret('key.txt')),
          'plain-key',
        );
      },
    );

    test('preserves ExitCode.missingTool when git is missing', () async {
      File(p.join(root.path, 'local.key')).writeAsStringSync('secret');
      final missingGitCtx = makeContext(
        collect: (_, {workingDirectory, timeout}) async => (
          exitCode: ExitCode.missingTool,
          stdout: '',
          stderr: 'git not found',
        ),
      );
      await expectLater(
        resolveSecretString(missingGitCtx, const FileSecret('local.key')),
        throwsA(
          isA<SecretException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );
    });
  });

  group('materializeSecretFile', () {
    test(
      'writes bytes and applies chmod 0600 on POSIX via VerbContext.run',
      () async {
        final ran = <List<String>>[];
        final ctx = makeContext(
          start: (argv, {workingDirectory}) async {
            ran.add(argv);
            if (!Platform.isWindows && argv.first == 'chmod') {
              final res = await Process.run(argv.first, argv.skip(1).toList());
              return res.exitCode;
            }
            return ExitCode.success;
          },
        );

        await ctx.withScratchDir((scratch) async {
          final file = await materializeSecretFile(
            ctx,
            const InlineSecret('my-keystore-bytes'),
            scratch,
            'upload.jks',
            host: ShipHost.fake(isLinux: true),
          );
          expect(file.existsSync(), isTrue);
          expect(file.readAsStringSync(), 'my-keystore-bytes');
          expect(ran, [
            ['chmod', '0600', file.path],
          ]);
          if (!Platform.isWindows) {
            final mode = file.statSync().mode & 0x1FF;
            expect(mode, 0x180, reason: 'expected POSIX mode 0600');
          }
        });
      },
    );

    test('skips chmod on Windows host', () async {
      final ran = <List<String>>[];
      final ctx = makeContext(
        start: (argv, {workingDirectory}) async {
          ran.add(argv);
          return ExitCode.success;
        },
      );

      await ctx.withScratchDir((scratch) async {
        final file = await materializeSecretFile(
          ctx,
          const InlineSecret('pfx-data'),
          scratch,
          'cert.pfx',
          host: ShipHost.fake(isWindows: true),
        );
        expect(file.readAsStringSync(), 'pfx-data');
        expect(ran, isEmpty);
      });
    });

    test('rejects non-flat fileName values', () async {
      final ctx = makeContext();
      await ctx.withScratchDir((scratch) async {
        for (final bad in [
          '',
          '.',
          '..',
          '../escape.key',
          'sub/key.p8',
          r'sub\key.p8',
          'a..b.key',
          'bad\x00name',
          ' leading.key',
        ]) {
          await expectLater(
            materializeSecretFile(
              ctx,
              const InlineSecret('abc'),
              scratch,
              bad,
              host: ShipHost.fake(isLinux: true),
            ),
            throwsArgumentError,
            reason: 'should reject `$bad`',
          );
        }
      });
    });

    test('cleans up file if chmod fails', () async {
      final ctx = makeContext(start: (_, {workingDirectory}) async => 1);
      await ctx.withScratchDir((scratch) async {
        await expectLater(
          materializeSecretFile(
            ctx,
            const InlineSecret('secret-bytes'),
            scratch,
            'key.p8',
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(
            isA<SecretException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.taskFailed,
            ),
          ),
        );
        expect(File(p.join(scratch.path, 'key.p8')).existsSync(), isFalse);
      });
    });

    test('preserves ExitCode.missingTool when chmod is missing', () async {
      final ctx = makeContext(
        start: (_, {workingDirectory}) async => ExitCode.missingTool,
      );
      await ctx.withScratchDir((scratch) async {
        await expectLater(
          materializeSecretFile(
            ctx,
            const InlineSecret('secret-bytes'),
            scratch,
            'key.p8',
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(
            isA<SecretException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.missingTool,
            ),
          ),
        );
        expect(File(p.join(scratch.path, 'key.p8')).existsSync(), isFalse);
      });
    });
  });

  group('emitCiMask', () {
    test('does nothing outside GitHub Actions or for short values', () {
      final localCtx = makeContext();
      emitCiMask(localCtx, 'super-secret-value');
      expect(logs, isEmpty);

      final ghCtx = makeContext(env: const {'GITHUB_ACTIONS': 'true'});
      emitCiMask(ghCtx, 'abc');
      expect(logs, isEmpty);
    });

    test('escapes %, CR, LF and emits one mask per valid unique line on '
        'GitHub Actions', () {
      final ghCtx = makeContext(env: const {'GITHUB_ACTIONS': 'true'});
      emitCiMask(ghCtx, 'tok%0Aen\rvalue', host: ShipHost.fake(isLinux: true));
      expect(logs, ['::add-mask::tok%250Aen%0Dvalue']);

      logs.clear();
      emitCiMask(
        ghCtx,
        '-----BEGIN KEY-----\nabc\nLINE_ONE_100%\r\n'
        'LINE_ONE_100%\n-----END KEY-----',
        host: ShipHost.fake(isLinux: true),
      );
      expect(logs, [
        '::add-mask::-----BEGIN KEY-----',
        '::add-mask::LINE_ONE_100%25',
        '::add-mask::-----END KEY-----',
      ]);
    });
  });
}
