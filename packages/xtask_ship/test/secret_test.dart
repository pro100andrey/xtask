import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/_internal.dart';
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

    test('uses --literal-pathspecs on POSIX, :(icase,literal) on Windows, '
        'and passes LC_ALL=C when collectWith is wired', () async {
      // Real git glob-bypass check: track `secret1.p8`, leave `secret[1].p8`
      // untracked; without `--literal-pathspecs`, git would match `secret1.p8`
      // as a glob! Also track `tracked[a].p8` and confirm it IS refused.
      File(p.join(root.path, 'secret1.p8')).writeAsStringSync('tracked-1');
      File(p.join(root.path, 'tracked[a].p8')).writeAsStringSync('tracked-a');
      runGit(['add', 'secret1.p8', 'tracked[a].p8']);
      runGit(['commit', '-q', '-m', 'add literal files']);

      File(p.join(root.path, 'secret[1].p8')).writeAsStringSync('untracked-g');
      final realCtx = gitContext();
      expect(
        await resolveSecretString(
          realCtx,
          const FileSecret('secret[1].p8'),
          host: ShipHost.fake(isLinux: true),
        ),
        'untracked-g',
      );
      await expectLater(
        resolveSecretString(
          realCtx,
          const FileSecret('tracked[a].p8'),
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(isA<SecretException>()),
      );

      // Verify exact argv & LC_ALL=C env on POSIX and Windows via collectWith.
      final calls = <({List<String> argv, Map<String, String>? env})>[];
      final inspectCtx = VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: logs.add,
        start: (_, {workingDirectory}) async => ExitCode.success,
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
              calls.add((argv: argv, env: env));
              return (exitCode: 1, stdout: '', stderr: '');
            },
      );
      File(p.join(root.path, 'probe.key')).writeAsStringSync('ok');

      await resolveSecretString(
        inspectCtx,
        const FileSecret('probe.key'),
        host: ShipHost.fake(isLinux: true),
      );
      expect(calls.last.argv, [
        'git',
        '--literal-pathspecs',
        'ls-files',
        '--error-unmatch',
        '--',
        'probe.key',
      ]);
      expect(calls.last.env, {'LC_ALL': 'C'});

      await resolveSecretString(
        inspectCtx,
        const FileSecret('probe.key'),
        host: ShipHost.fake(isWindows: true),
      );
      expect(calls.last.argv, [
        'git',
        'ls-files',
        '--error-unmatch',
        '--',
        ':(icase,literal)probe.key',
      ]);
      expect(calls.last.env, {'LC_ALL': 'C'});
    });
  });

  group('materializeSecretFile', () {
    test(
      'stages inside private 0700 dir, applies chmod 0600, renames into '
      'place, and cleans up staging dir on POSIX',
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
          expect(ran, hasLength(1));
          expect(ran.single, [
            'chmod',
            '0600',
            allOf(contains('.xtask_secret_'), endsWith('upload.jks')),
          ]);
          // Staging directory must have been cleaned up.
          expect(
            scratch.listSync().map((e) => p.basename(e.path)).toList(),
            ['upload.jks'],
          );
          if (!Platform.isWindows) {
            final mode = file.statSync().mode & 0x1FF;
            expect(mode, 0x180, reason: 'expected POSIX mode 0600');
          }

          // A dash-prefixed name stays a path: chmod is given the absolute one.
          final dashFile = await materializeSecretFile(
            ctx,
            const InlineSecret('dash-secret'),
            scratch,
            '-dash.key',
            host: ShipHost.fake(isLinux: true),
          );
          expect(dashFile.readAsStringSync(), 'dash-secret');
        });
      },
    );

    // POSIXLY_CORRECT makes GNU chmod stop reading options at the mode, as the
    // BSD chmod of macOS always does.
    test(
      'the chmod argv is accepted by a chmod that stops options at the mode',
      () async {
        final stderr = StringBuffer();
        final ctx = makeContext(
          start: (argv, {workingDirectory}) async {
            final result = await Process.run(
              argv.first,
              argv.sublist(1),
              environment: const {'POSIXLY_CORRECT': '1'},
            );
            stderr.write(result.stderr);
            return result.exitCode;
          },
        );

        await ctx.withScratchDir((scratch) async {
          final file = await materializeSecretFile(
            ctx,
            const InlineSecret('secret-bytes'),
            scratch,
            'upload.jks',
            host: ShipHost.fake(isLinux: true),
          );
          expect(file.statSync().mode & 0x1FF, 0x180);
        });
        expect('$stderr', isEmpty);
      },
      testOn: '!windows',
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

  group('_internal shared helpers', () {
    test('redactSecrets redacts longest-first and multi-line PEM lines', () {
      const pem =
          '-----BEGIN PRIVATE KEY-----\n'
          'MIIEvgIBADANBgkqhkiG9w0BAQEF\n'
          'abc\n'
          'SECOND_SECRET_LINE_12345\n'
          '-----END PRIVATE KEY-----';
      final result = redactSecrets(
        'err: short=abc token=SUPER_SECRET_LONG base=SUPER_SECRET '
        'line=SECOND_SECRET_LINE_12345 full=$pem',
        const ['SUPER_SECRET', 'SUPER_SECRET_LONG', 'abc', pem],
      );
      expect(result, isNot(contains('SUPER_SECRET')));
      expect(result, isNot(contains('SECOND_SECRET_LINE_12345')));
      expect(result, isNot(contains('MIIEvgIBADAN')));
      expect(result, contains('short=abc'));
    });

    test('escapeXmlStrict escapes XML entities and rejects illegal XML 1.0 '
        'control chars', () {
      expect(
        escapeXmlStrict('a & b < c > "d" \'e\'\t\n\r', fieldName: 'note'),
        'a &amp; b &lt; c &gt; &quot;d&quot; &apos;e&apos;\t\n\r',
      );
      for (final bad in ['bad\x00null', 'bad\x07bell', 'bad\x1funit']) {
        expect(
          () => escapeXmlStrict(bad, fieldName: 'appName'),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
      }
    });

    test('validateResourceId and validateFlatFileName reject traversal and '
        'control characters', () {
      expect(validateResourceId(' abc-123_4.5 ', 'appId'), 'abc-123_4.5');
      for (final bad in ['', ' ', '.', '..', 'a/b', '../x', 'id?q=1']) {
        expect(
          () => validateResourceId(bad, 'appId'),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
      }

      validateFlatFileName('ok-file.txt', 'name');
      validateFlatFileName('-ok.txt', 'name');
      expect(
        () => validateFlatFileName(
          '-bad.txt',
          'name',
          rejectLeadingDash: true,
        ),
        throwsArgumentError,
      );
      expect(
        () => validateFlatFileName('line1\nline2', 'name'),
        throwsArgumentError,
      );
      expect(
        () => validateFlatFileName('line1\rline2', 'name'),
        throwsArgumentError,
      );
    });

    test('resolveAgainstRoot, resolveRealWithAncestors, '
        'summarizeProcessOutput, ensureToolAvailable, and '
        'runTeardownCommand', () async {
      final sub = Directory(p.join(root.path, 'sub'))..createSync();
      expect(
        resolveAgainstRoot(makeContext(), 'sub/out.bin', label: 'output'),
        p.join(sub.path, 'out.bin'),
      );
      expect(
        () => resolveAgainstRoot(makeContext(), '../escape', label: 'output'),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      final nonExisting = p.join(sub.path, 'missing_dir', 'leaf.txt');
      expect(
        resolveRealWithAncestors(nonExisting),
        p.join(sub.resolveSymbolicLinksSync(), 'missing_dir', 'leaf.txt'),
      );

      expect(
        summarizeProcessOutput((
          exitCode: 1,
          stdout: 'stdout msg',
          stderr: 'line one\n  line\t two\r\n',
        )),
        'line one line two',
      );
      expect(
        summarizeProcessOutput((
          exitCode: 1,
          stdout: '  fallback   stdout  ',
          stderr: '   ',
        )),
        'fallback stdout',
      );

      // Minimal test context (no locate/locateWith): returns executable as-is.
      expect(ensureToolAvailable(makeContext(), 'openssl'), 'openssl');

      // Wired locate: resolves or throws ExitCode.missingTool.
      final wiredCtx = VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: logs.add,
        start: (_, {workingDirectory}) async => ExitCode.success,
        locate: (name, {workingDirectory}) =>
            name == 'openssl' ? '/usr/bin/openssl' : null,
      );
      expect(ensureToolAvailable(wiredCtx, 'openssl'), '/usr/bin/openssl');
      expect(
        () => ensureToolAvailable(
          wiredCtx,
          'missing-tool',
          installHint: 'install via brew',
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.missingTool)
              .having((e) => e.message, 'hint', contains('install via brew')),
        ),
      );

      // runTeardownCommand uses context.capture when not interrupted.
      final capturedCalls = <List<String>>[];
      var interrupted = false;
      final teardownCtx = makeContext(
        isInterrupted: () => interrupted,
        collect: (argv, {workingDirectory, timeout}) async {
          capturedCalls.add(argv);
          return (exitCode: 0, stdout: 'ok', stderr: '');
        },
      );
      await runTeardownCommand(teardownCtx, ['cleanup', 'arg1']);
      expect(capturedCalls, [
        ['cleanup', 'arg1'],
      ]);

      // When interrupted, delegates to interruptTeardown hook.
      interrupted = true;
      final hookCalls = <List<String>>[];
      await runTeardownCommand(
        teardownCtx,
        ['cleanup', 'arg2'],
        interruptTeardown: (argv, {env, workingDirectory}) async {
          hookCalls.add(argv);
        },
      );
      expect(hookCalls, [
        ['cleanup', 'arg2'],
      ]);
      expect(capturedCalls, hasLength(1));

      // Interrupted without a hook, it starts the command itself; a binary
      // that does not exist answers null rather than throwing.
      final fallback = await runTeardownCommand(
        teardownCtx,
        ['nonexistent-binary-for-test'],
      );
      expect(fallback, isNull);
    });
  });

  group('secret file size limit', () {
    const limit = 16 * 1024 * 1024;

    File sized(int length) {
      final file = File(p.join(root.path, 'big.key'));
      file.openSync(mode: FileMode.write)
        ..truncateSync(length)
        ..closeSync();
      return file;
    }

    final sources = <String, SecretSource Function(String path)>{
      'FileSecret': (path) => FileSecret(path, refuseGitTracked: false),
      'a rawFilePath secret': (path) => InlineSecret(
        path,
        encoding: SecretEncoding.rawFilePath,
        refuseGitTracked: false,
      ),
    };

    for (final MapEntry(key: name, value: source) in sources.entries) {
      test('$name takes 16 MiB and refuses a byte more', () async {
        expect(
          await resolveSecretBytes(makeContext(), source(sized(limit).path)),
          hasLength(limit),
        );
        await expectLater(
          resolveSecretBytes(makeContext(), source(sized(limit + 1).path)),
          throwsA(
            isA<SecretException>().having(
              (e) => e.message,
              'message',
              contains('exceeds maximum size'),
            ),
          ),
        );
      });
    }
  });

  group('audit regressions', () {
    test('checks rawFilePath against git tracking, checks macOS icase, and '
        'checks tracked files in parent/sibling git repo', () async {
      final tracked = File(p.join(root.path, 'tracked.key'))
        ..writeAsStringSync('secret-value');
      final calls = <List<String>>[];
      final ctx = makeContext(
        env: {'KEY_FILE': tracked.path},
        collect: (argv, {workingDirectory, timeout}) async {
          calls.add(argv);
          return (exitCode: 0, stdout: 'tracked.key\n', stderr: '');
        },
      );

      await expectLater(
        resolveSecretString(
          ctx,
          const EnvSecret('KEY_FILE', encoding: SecretEncoding.rawFilePath),
          host: ShipHost.fake(isMacOS: true),
        ),
        throwsA(isA<SecretException>()),
      );
      expect(calls.single, contains(':(icase,literal)tracked.key'));

      // The same tracked file is read once its source turns the check off.
      calls.clear();
      for (final source in <SecretSource>[
        const EnvSecret(
          'KEY_FILE',
          encoding: SecretEncoding.rawFilePath,
          refuseGitTracked: false,
        ),
        InlineSecret(
          tracked.path,
          encoding: SecretEncoding.rawFilePath,
          refuseGitTracked: false,
        ),
      ]) {
        expect(await resolveSecretString(ctx, source), 'secret-value');
      }
      expect(calls, isEmpty);

      // Parent git repo outside context.root.
      final repoDir = Directory(p.join(outside.path, 'repo'))..createSync();
      Directory(p.join(repoDir.path, '.git')).createSync();
      final subSecret = File(p.join(repoDir.path, 'secrets', 'ext.key'))
        ..createSync(recursive: true)
        ..writeAsStringSync('ext-secret');
      calls.clear();
      final extCtx = makeContext(
        collect: (argv, {workingDirectory, timeout}) async {
          calls.add(argv);
          return (exitCode: 0, stdout: 'ext.key\n', stderr: '');
        },
      );
      await expectLater(
        resolveSecretString(
          extCtx,
          FileSecret(subSecret.path),
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(isA<SecretException>()),
      );
      expect(calls.single, contains('-C'));
      expect(calls.single, contains(p.dirname(subSecret.path)));
    });
  });
}
