import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/windows_config.dart';
import 'package:xtask_ship/src/windows_signing.dart';

typedef _CapturedCall = ({
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
  String? stdin,
});

void main() {
  late Directory root;
  late Directory kitsRoot;
  late List<String> logs;

  final winHost = ShipHost.fake(isWindows: true);
  final linuxHost = ShipHost.fake(isLinux: true);
  const sampleThumbprint = '0123456789abcdef0123456789abcdef01234567';

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_win_sign_root_');
    kitsRoot = Directory.systemTemp.createTempSync('xtask_ship_win_kits_');
    logs = <String>[];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
    if (kitsRoot.existsSync()) {
      kitsRoot.deleteSync(recursive: true);
    }
  });

  /// A file that does exist, beside the repository, and the relative path
  /// that climbs to it: nothing but the containment check can refuse it.
  ({File file, String path}) outsideRoot(String name) {
    final outside = Directory.systemTemp.createTempSync(
      'xtask_ship_win_sign_out_',
    );
    addTearDown(() => outside.deleteSync(recursive: true));
    final file = File(p.join(outside.path, name))..writeAsBytesSync([1]);
    return (file: file, path: p.relative(file.path, from: root.path));
  }

  Matcher refusedAsOutside(String label) => throwsA(
    isA<ShipException>()
        .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
        .having(
          (e) => e.message,
          'message',
          allOf(
            startsWith('invalid $label '),
            contains('outside the repository'),
          ),
        ),
  );

  VerbContext makeContext({
    Map<String, String> env = const {},
    Map<String, String?> tools = const {},
    Future<Captured> Function(_CapturedCall call)? onCapture,
    void Function(_CapturedCall call)? onCleanup,
    bool Function()? isInterrupted,
  }) => VerbContext(
    args: const [],
    env: env,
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
            env: env == null ? null : Map<String, String>.from(env),
            stdin: stdin,
          );
          if (onCapture != null) {
            return onCapture(call);
          }
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
    cleanupWith: onCleanup == null
        ? null
        : (
            argv, {
            workingDirectory,
            env,
            unsetEnv,
            includeParentEnvironment = true,
            timeout,
            stdin,
          }) async {
            onCleanup((
              argv: List<String>.from(argv),
              workingDirectory: workingDirectory,
              env: env == null ? null : Map<String, String>.from(env),
              stdin: stdin,
            ));
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
    isInterrupted: isInterrupted,
  );

  group('locateWindowsSdkTool', () {
    test('prefers PATH result from VerbContext.which over kitsRoot', () {
      final sdkTool = File(
        p.join(
          kitsRoot.path,
          '10',
          'bin',
          '10.0.22621.0',
          'x64',
          'signtool.exe',
        ),
      )..createSync(recursive: true);
      expect(sdkTool.existsSync(), isTrue);

      final ctx = makeContext(tools: {'signtool.exe': r'C:\Path\signtool.exe'});
      final found = locateWindowsSdkTool(
        ctx,
        'signtool.exe',
        host: winHost,
        kitsRoot: kitsRoot,
      );
      expect(found, r'C:\Path\signtool.exe');
    });

    test('scans kitsRoot/10/bin/*/x64 picking highest numeric SDK version', () {
      for (final version in [
        '10.0.9999.0',
        '10.0.19041.0',
        '10.0.26100.0',
        '10.0.22621.0',
      ]) {
        File(
          p.join(kitsRoot.path, '10', 'bin', version, 'x64', 'signtool.exe'),
        ).createSync(recursive: true);
      }
      // Highest directory lacks signtool.exe; must fall back to 10.0.26100.0.
      Directory(
        p.join(kitsRoot.path, '10', 'bin', '10.0.99999.0', 'x64'),
      ).createSync(recursive: true);
      // Non-version directory must be ignored cleanly.
      Directory(p.join(kitsRoot.path, '10', 'bin', 'x64')).createSync();

      final ctx = makeContext();
      final found = locateWindowsSdkTool(
        ctx,
        'signtool.exe',
        host: winHost,
        kitsRoot: kitsRoot,
      );
      expect(
        found,
        p.join(
          kitsRoot.path,
          '10',
          'bin',
          '10.0.26100.0',
          'x64',
          'signtool.exe',
        ),
      );
    });

    test('returns null when absent and rejects non-flat tool names', () {
      final ctx = makeContext();
      expect(
        locateWindowsSdkTool(
          ctx,
          'signtool.exe',
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        isNull,
      );
      expect(
        () => locateWindowsSdkTool(
          ctx,
          '../signtool.exe',
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        throwsArgumentError,
      );
      expect(
        () => locateWindowsSdkTool(
          ctx,
          'signtool.exe\n',
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        throwsArgumentError,
      );
    });

    test('falls back from x64 to arm64 then x86 when x64 is absent', () {
      final ctx = makeContext();

      // Only x86 present -> falls back to x86.
      final x86Tool = File(
        p.join(
          kitsRoot.path,
          '10',
          'bin',
          '10.0.22621.0',
          'x86',
          'signtool.exe',
        ),
      )..createSync(recursive: true);
      expect(
        locateWindowsSdkTool(
          ctx,
          'signtool.exe',
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        x86Tool.path,
      );

      // Adding arm64 -> x64 lookup prefers arm64 over x86.
      final arm64Tool = File(
        p.join(
          kitsRoot.path,
          '10',
          'bin',
          '10.0.26100.0',
          'arm64',
          'signtool.exe',
        ),
      )..createSync(recursive: true);
      expect(
        locateWindowsSdkTool(
          ctx,
          'signtool.exe',
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        arm64Tool.path,
      );

      // Explicit non-x64 architecture does not silently fall back.
      expect(
        locateWindowsSdkTool(
          ctx,
          'signtool.exe',
          host: winHost,
          kitsRoot: kitsRoot,
          architecture: 'arm',
        ),
        isNull,
      );
    });
  });

  group('Host & missing tool guards', () {
    test('refuses non-Windows hosts with ExitCode.invalidFile', () async {
      final bin = File(p.join(root.path, 'app.exe'))..writeAsBytesSync([1, 2]);
      final ctx = makeContext(tools: {'signtool.exe': '/fake/signtool.exe'});

      await expectLater(
        withWindowsSigning(
          ctx,
          const StoreThumbprintSigner(thumbprint: sampleThumbprint),
          (_) async {},
          host: linuxHost,
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      await expectLater(
        verifyWindowsSignature(
          ctx,
          bin.path,
          host: ShipHost.fake(isMacOS: true),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
    });

    test('throws ExitCode.missingTool when signtool.exe is absent', () async {
      final ctx = makeContext();
      await expectLater(
        withWindowsSigning(
          ctx,
          const StoreThumbprintSigner(thumbprint: sampleThumbprint),
          (_) async {},
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );
    });

    test(
      'throws ExitCode.missingTool when PowerShell is absent for ephemeral PFX',
      () async {
        final ctx = makeContext(
          tools: {'signtool.exe': r'C:\Kits\signtool.exe'},
        );
        await expectLater(
          withWindowsSigning(
            ctx,
            const PfxSigner(
              pfx: InlineSecret('fake-pfx-bytes'),
              password: InlineSecret('secret-pass-123'),
            ),
            (_) async {},
            host: winHost,
            kitsRoot: kitsRoot,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.missingTool,
            ),
          ),
        );
      },
    );
  });

  group('PfxSigner ephemeralCertStore', () {
    test(
      'imports via PowerShell env, never puts password in argv, signs by '
      'thumbprint, and deletes cert in finally',
      () async {
        const pfxPassword = r'Super$ecret!Pass#99';
        final target = File(p.join(root.path, 'my_app.exe'))
          ..writeAsBytesSync([0x4d, 0x5a]);
        final calls = <_CapturedCall>[];
        String? observedPfxPath;

        final ctx = makeContext(
          env: const {'GITHUB_ACTIONS': 'true'},
          tools: {
            'signtool.exe': r'C:\Kits\signtool.exe',
            'powershell': r'C:\Windows\powershell.exe',
          },
          onCapture: (call) async {
            calls.add(call);
            if (call.argv.first == r'C:\Windows\powershell.exe' &&
                (call.env?.containsKey('XTASK_WIN_PFX_PASSWORD') ?? false)) {
              observedPfxPath = call.env!['XTASK_WIN_PFX_PATH'];
              expect(File(observedPfxPath!).existsSync(), isTrue);
              expect(
                File(observedPfxPath!).readAsStringSync(),
                'raw-pfx-content',
              );
              return (
                exitCode: ExitCode.success,
                stdout: 'IMPORTED:$sampleThumbprint\r\n',
                stderr: '',
              );
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        await withWindowsSigning(
          ctx,
          const PfxSigner(
            pfx: InlineSecret('raw-pfx-content'),
            password: InlineSecret(pfxPassword),
          ),
          (session) async {
            expect(session.thumbprint, sampleThumbprint.toUpperCase());
            expect(session.toString(), isNot(contains(pfxPassword)));
            await signWindowsBinary(
              ctx,
              target.path,
              session: session,
              host: winHost,
            );
          },
          host: winHost,
          kitsRoot: kitsRoot,
        );

        // GitHub Actions mask emitted for password.
        expect(logs, contains('::add-mask::$pfxPassword'));

        // Three subprocess calls: import -> signtool -> remove.
        expect(calls, hasLength(3));

        // 1. Import via env, NEVER in argv, uses $pfxPassword (never $pwd!),
        // casts X509KeyStorageFlags, checks Test-Path, and disposes $cert.
        expect(calls[0].argv.first, r'C:\Windows\powershell.exe');
        expect(calls[0].argv.join(' '), isNot(contains(pfxPassword)));
        expect(calls[0].argv.last, isNot(contains(r'$pwd')));
        expect(calls[0].argv.last, contains(r'$pfxPassword'));
        expect(
          calls[0].argv.last,
          contains(
            '[System.Security.Cryptography.X509Certificates.'
            r'X509KeyStorageFlags]$flags',
          ),
        );
        expect(
          calls[0].argv.last,
          contains(
            r'Test-Path -LiteralPath "Cert:\CurrentUser\My\$($cert.Thumbprint)"',
          ),
        );
        expect(calls[0].argv.last, contains(r'$cert.Dispose()'));
        expect(calls[0].env?['XTASK_WIN_PFX_PASSWORD'], pfxPassword);
        expect(calls[0].env?['XTASK_WIN_PFX_PATH'], isNotNull);

        // 2. signtool sign /sha1 <UPPER> /s My ...
        expect(calls[1].argv, [
          r'C:\Kits\signtool.exe',
          'sign',
          '/sha1',
          sampleThumbprint.toUpperCase(),
          '/s',
          'My',
          '/fd',
          'SHA256',
          '/tr',
          defaultWindowsTimestampUrl,
          '/td',
          'SHA256',
          target.path,
        ]);
        expect(calls[1].argv.join(' '), isNot(contains(pfxPassword)));

        // 3. Ephemeral cert removed from CurrentUser\My in finally.
        expect(calls[2].argv.first, r'C:\Windows\powershell.exe');
        expect(
          calls[2].env?['XTASK_WIN_CERT_THUMBPRINT'],
          sampleThumbprint.toUpperCase(),
        );
        expect(calls[2].argv.last, contains(r'Cert:\CurrentUser\My'));
        expect(calls[2].argv.last, contains('-DeleteKey'));

        // Scratch PFX file cleaned up after withWindowsSigning returns.
        expect(File(observedPfxPath!).existsSync(), isFalse);
      },
    );

    test(
      r'preserves pre-existing certificate in CurrentUser\My when EXISTING '
      'marker is emitted',
      () async {
        final target = File(p.join(root.path, 'app.exe'))
          ..writeAsBytesSync([0x4d, 0x5a]);
        final calls = <_CapturedCall>[];
        final ctx = makeContext(
          tools: {
            'signtool.exe': r'C:\Kits\signtool.exe',
            'pwsh.exe': r'C:\Program Files\PowerShell\7\pwsh.exe',
          },
          onCapture: (call) async {
            calls.add(call);
            if (call.env?.containsKey('XTASK_WIN_PFX_PASSWORD') ?? false) {
              return (
                exitCode: ExitCode.success,
                stdout: 'EXISTING:$sampleThumbprint\n',
                stderr: '',
              );
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        await withWindowsSigning(
          ctx,
          const PfxSigner(
            pfx: InlineSecret('raw-pfx-content'),
            password: InlineSecret('pw-12345'),
          ),
          (session) async {
            expect(session.thumbprint, sampleThumbprint.toUpperCase());
            await signWindowsBinary(
              ctx,
              target.path,
              session: session,
              host: winHost,
            );
          },
          host: winHost,
          kitsRoot: kitsRoot,
        );

        // Only 2 calls: pwsh.exe import + signtool sign — NO Remove-Item!
        expect(calls, hasLength(2));
        expect(calls[0].argv.first, r'C:\Program Files\PowerShell\7\pwsh.exe');
        expect(calls[1].argv.first, r'C:\Kits\signtool.exe');
      },
    );

    test(
      'cleans up imported cert via `cleanup` when interrupted right '
      'after PowerShell import or during body',
      () async {
        var interrupted = false;
        final teardownCalls = <_CapturedCall>[];
        final ctx = makeContext(
          tools: {
            'signtool.exe': r'C:\Kits\signtool.exe',
            'powershell.exe': r'C:\Windows\powershell.exe',
          },
          isInterrupted: () => interrupted,
          onCleanup: teardownCalls.add,
          onCapture: (call) async {
            if (call.env?.containsKey('XTASK_WIN_PFX_PASSWORD') ?? false) {
              // Simulate Ctrl-C arriving right after PowerShell printed
              // IMPORTED:<thumb>.
              interrupted = true;
              return (
                exitCode: ExitCode.success,
                stdout: 'IMPORTED:$sampleThumbprint\n',
                stderr: '',
              );
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        await expectLater(
          withWindowsSigning(
            ctx,
            const PfxSigner(
              pfx: InlineSecret('pfx-bytes'),
              password: InlineSecret('pw-12345'),
            ),
            (_) async => fail('body must not run when interrupted'),
            host: winHost,
            kitsRoot: kitsRoot,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.message,
              'interrupted',
              contains('interrupted'),
            ),
          ),
        );

        expect(teardownCalls, hasLength(1));
        expect(teardownCalls.single.argv.first, r'C:\Windows\powershell.exe');
        expect(
          teardownCalls.single.env?['XTASK_WIN_CERT_THUMBPRINT'],
          sampleThumbprint.toUpperCase(),
        );

        // Now simulate Ctrl-C arriving inside body after clean import.
        interrupted = false;
        teardownCalls.clear();
        final ctx2 = makeContext(
          tools: {
            'signtool.exe': r'C:\Kits\signtool.exe',
            'powershell': r'C:\Windows\powershell.exe',
          },
          isInterrupted: () => interrupted,
          onCleanup: teardownCalls.add,
          onCapture: (call) async {
            if (call.env?.containsKey('XTASK_WIN_PFX_PASSWORD') ?? false) {
              return (
                exitCode: ExitCode.success,
                stdout: 'IMPORTED:$sampleThumbprint\n',
                stderr: '',
              );
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        await expectLater(
          withWindowsSigning<void>(
            ctx2,
            const PfxSigner(
              pfx: InlineSecret('pfx-bytes'),
              password: InlineSecret('pw-12345'),
            ),
            (_) {
              interrupted = true;
              throw const ShipException('cancelled mid-sign');
            },
            host: winHost,
            kitsRoot: kitsRoot,
          ),
          throwsA(isA<ShipException>()),
        );

        expect(teardownCalls, hasLength(1));
        expect(
          teardownCalls.single.env?['XTASK_WIN_CERT_THUMBPRINT'],
          sampleThumbprint.toUpperCase(),
        );
      },
    );

    test(
      r'ALWAYS deletes imported cert from CurrentUser\My even when body throws',
      () async {
        final calls = <_CapturedCall>[];
        final ctx = makeContext(
          tools: {
            'signtool.exe': r'C:\Kits\signtool.exe',
            'powershell': r'C:\Windows\powershell.exe',
          },
          onCapture: (call) async {
            calls.add(call);
            if (call.env?.containsKey('XTASK_WIN_PFX_PASSWORD') ?? false) {
              return (
                exitCode: ExitCode.success,
                stdout: 'IMPORTED:$sampleThumbprint\n',
                stderr: '',
              );
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        await expectLater(
          withWindowsSigning(
            ctx,
            const PfxSigner(
              pfx: InlineSecret('pfx-bytes'),
              password: InlineSecret('pw-12345'),
            ),
            (_) async => throw StateError('boom during signing'),
            host: winHost,
            kitsRoot: kitsRoot,
          ),
          throwsStateError,
        );

        expect(calls, hasLength(2));
        expect(
          calls[1].env?['XTASK_WIN_CERT_THUMBPRINT'],
          sampleThumbprint.toUpperCase(),
        );
      },
    );

    test('redacts PFX password from PowerShell import errors', () async {
      // Echoed where collapsing whitespace would rewrite it, and again across
      // the length the summary is cut at.
      const secretPw = 'Qz7  spaced  password';
      final ctx = makeContext(
        tools: {
          'signtool.exe': r'C:\Kits\signtool.exe',
          'powershell': r'C:\Windows\powershell.exe',
        },
        onCapture: (_) async => (
          exitCode: 1,
          stdout: '',
          stderr:
              'Invalid password $secretPw while opening PFX '
              '${'x' * 318} $secretPw',
        ),
      );

      await expectLater(
        withWindowsSigning(
          ctx,
          const PfxSigner(
            pfx: InlineSecret('pfx-bytes'),
            password: InlineSecret(secretPw),
          ),
          (_) async {},
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
              .having((e) => e.message, 'no leak', isNot(contains('Qz7')))
              .having((e) => e.message, 'redacted', contains('<redacted>')),
        ),
      );
    });

    test(
      'ephemeralCertStore: false passes /f /p and redacts password on failure',
      () async {
        const directPw = 'Qz7  spaced  password';
        final target = File(p.join(root.path, 'direct.exe'))
          ..writeAsBytesSync([0x4d, 0x5a]);
        final ctx = makeContext(
          tools: {'signtool.exe': r'C:\Kits\signtool.exe'},
          onCapture: (call) async {
            expect(call.argv, contains('/f'));
            expect(call.argv, contains('/p'));
            return (
              exitCode: 1,
              stdout: '',
              stderr: 'SignTool failed with $directPw ${'x' * 339} $directPw',
            );
          },
        );

        await expectLater(
          signWindowsBinary(
            ctx,
            target.path,
            signer: const PfxSigner(
              pfx: InlineSecret('pfx-bytes'),
              password: InlineSecret(directPw),
              ephemeralCertStore: false,
            ),
            host: winHost,
            kitsRoot: kitsRoot,
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
                .having((e) => e.message, 'no leak', isNot(contains('Qz7')))
                .having((e) => e.message, 'redacted', contains('<redacted>')),
          ),
        );
      },
    );
  });

  group('AzureTrustedSigner, StoreThumbprintSigner & CustomSignCommand', () {
    test(
      'AzureTrustedSigner writes metadata.json in scratch dir and calls '
      'signtool with /v /dlib /dmdf',
      () async {
        final target = File(p.join(root.path, 'app.exe'))
          ..writeAsBytesSync([1, 2, 3]);
        final calls = <_CapturedCall>[];
        String? capturedMetadataPath;
        Map<String, Object?>? capturedMetadataJson;

        final ctx = makeContext(
          tools: {'signtool.exe': r'C:\Kits\signtool.exe'},
          onCapture: (call) async {
            calls.add(call);
            final dmdfIdx = call.argv.indexOf('/dmdf');
            expect(dmdfIdx, greaterThan(0));
            capturedMetadataPath = call.argv[dmdfIdx + 1];
            capturedMetadataJson =
                jsonDecode(File(capturedMetadataPath!).readAsStringSync())
                    as Map<String, Object?>;
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        await signWindowsBinary(
          ctx,
          target.path,
          signer: const AzureTrustedSigner(
            endpoint: 'https://eus.codesigning.azure.net/',
            codeSigningAccountName: 'acme-signing',
            certificateProfileName: 'acme-public-profile',
            dlibPath: r'C:\Tools\Azure.CodeSigning.Dlib.dll',
          ),
          host: winHost,
          kitsRoot: kitsRoot,
        );

        expect(calls, hasLength(1));
        expect(calls.single.argv, [
          r'C:\Kits\signtool.exe',
          'sign',
          '/v',
          '/fd',
          'SHA256',
          '/tr',
          defaultAzureTrustedTimestampUrl,
          '/td',
          'SHA256',
          '/dlib',
          r'C:\Tools\Azure.CodeSigning.Dlib.dll',
          '/dmdf',
          capturedMetadataPath,
          target.path,
        ]);
        expect(capturedMetadataJson, {
          'Endpoint': 'https://eus.codesigning.azure.net/',
          'CodeSigningAccountName': 'acme-signing',
          'CertificateProfileName': 'acme-public-profile',
        });
        // Scratch metadata.json deleted on exit.
        expect(File(capturedMetadataPath!).existsSync(), isFalse);
      },
    );

    test('AzureTrustedSigner rejects non-HTTPS endpoint', () async {
      final ctx = makeContext(tools: {'signtool.exe': r'C:\Kits\signtool.exe'});
      await expectLater(
        withWindowsSigning(
          ctx,
          const AzureTrustedSigner(
            endpoint: 'http://insecure.example.com/',
            codeSigningAccountName: 'acct',
            certificateProfileName: 'prof',
            dlibPath: r'C:\dlib.dll',
          ),
          (_) async {},
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
    });

    test('StoreThumbprintSigner validates 40-char hex and passes /s', () async {
      final target = File(p.join(root.path, 'app.exe'))..writeAsBytesSync([1]);
      final calls = <_CapturedCall>[];
      final ctx = makeContext(
        tools: {'signtool.exe': r'C:\Kits\signtool.exe'},
        onCapture: (call) async {
          calls.add(call);
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
      );

      await expectLater(
        withWindowsSigning(
          ctx,
          const StoreThumbprintSigner(thumbprint: 'not-a-valid-sha1'),
          (_) async {},
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      await signWindowsBinary(
        ctx,
        target.path,
        signer: const StoreThumbprintSigner(
          thumbprint: sampleThumbprint,
          storeName: 'My',
        ),
        host: winHost,
        kitsRoot: kitsRoot,
      );

      expect(calls.single.argv, [
        r'C:\Kits\signtool.exe',
        'sign',
        '/sha1',
        sampleThumbprint.toUpperCase(),
        '/s',
        'My',
        '/fd',
        'SHA256',
        '/tr',
        defaultWindowsTimestampUrl,
        '/td',
        'SHA256',
        target.path,
      ]);
    });

    test('CustomSignCommand executes custom argv without signtool', () async {
      final target = File(p.join(root.path, 'app.exe'))..writeAsBytesSync([1]);
      final calls = <_CapturedCall>[];
      final ctx = makeContext(
        onCapture: (call) async {
          calls.add(call);
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
      );

      await signWindowsBinary(
        ctx,
        target.path,
        signer: CustomSignCommand((file) => ['custom-signer', '--file', file]),
        host: winHost,
        kitsRoot: kitsRoot,
      );

      expect(calls.single.argv, ['custom-signer', '--file', target.path]);
    });
  });

  group('verifyWindowsSignature', () {
    test('runs signtool verify /pa /v and reports failures cleanly', () async {
      final target = File(p.join(root.path, 'signed.exe'))
        ..writeAsBytesSync([1, 2]);
      final calls = <_CapturedCall>[];
      final okCtx = makeContext(
        tools: {'signtool.exe': r'C:\Kits\signtool.exe'},
        onCapture: (call) async {
          calls.add(call);
          return (exitCode: ExitCode.success, stdout: 'Verified', stderr: '');
        },
      );

      await verifyWindowsSignature(
        okCtx,
        target.path,
        host: winHost,
        kitsRoot: kitsRoot,
      );
      expect(calls.single.argv, [
        r'C:\Kits\signtool.exe',
        'verify',
        '/pa',
        '/v',
        target.path,
      ]);

      final failCtx = makeContext(
        tools: {'signtool.exe': r'C:\Kits\signtool.exe'},
        onCapture: (_) async => (
          exitCode: 1,
          stdout: '',
          stderr: 'SignTool Error: No signature found.',
        ),
      );
      await expectLater(
        verifyWindowsSignature(
          failCtx,
          target.path,
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
              .having((e) => e.message, 'detail', contains('No signature')),
        ),
      );
    });
  });

  group('signtool timestamp retry', () {
    Future<(int, List<List<String>>, List<Duration>)> run(
      List<Captured> answers,
    ) async {
      final target = File(p.join(root.path, 'app.exe'))
        ..writeAsBytesSync([1, 2]);
      final signs = <List<String>>[];
      final sleeps = <Duration>[];
      final ctx = makeContext(
        tools: {'signtool.exe': r'C:\Kits\signtool.exe'},
        onCapture: (call) async {
          signs.add(call.argv);
          return answers[signs.length > answers.length
              ? answers.length - 1
              : signs.length - 1];
        },
      );
      var code = ExitCode.success;
      try {
        await signWindowsBinary(
          ctx,
          target.path,
          signer: const StoreThumbprintSigner(thumbprint: sampleThumbprint),
          host: winHost,
          kitsRoot: kitsRoot,
          sleep: (d) async => sleeps.add(d),
        );
      } on ShipException catch (error) {
        code = error.exitCode;
      }
      return (code, signs, sleeps);
    }

    test('repeats up to 3 times while the timestamp server fails', () async {
      final (code, calls, sleeps) = await run([
        (
          exitCode: 1,
          stdout: '',
          stderr:
              'SignTool Error: The specified timestamp server could not '
              'be reached',
        ),
        (exitCode: 1, stdout: 'Timestamp server failed', stderr: ''),
        (exitCode: 0, stdout: '', stderr: ''),
      ]);
      expect(code, ExitCode.success);
      expect(calls, hasLength(3));
      expect(sleeps, hasLength(2));
    });

    test('gives up after 3 timestamp failures with exit 1', () async {
      final (code, calls, _) = await run([
        (exitCode: 1, stdout: '', stderr: 'timestamp server error'),
      ]);
      expect(code, ExitCode.taskFailed);
      expect(calls, hasLength(3));
    });

    test('fails at once on any other signtool failure', () async {
      final (code, calls, sleeps) = await run([
        (exitCode: 1, stdout: '', stderr: 'No certificates were found'),
      ]);
      expect(code, ExitCode.taskFailed);
      expect(calls, hasLength(1));
      expect(sleeps, isEmpty);
    });
  });

  group('a path that leaves the repository is refused', () {
    late List<_CapturedCall> calls;

    VerbContext signtoolContext() {
      calls = <_CapturedCall>[];
      return makeContext(
        tools: const {'signtool.exe': r'C:\WinSDK\signtool.exe'},
        onCapture: (call) async {
          calls.add(call);
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
      );
    }

    test('file to sign', () async {
      final outside = outsideRoot('app.exe');

      await expectLater(
        signWindowsBinary(
          signtoolContext(),
          outside.path,
          signer: const StoreThumbprintSigner(thumbprint: sampleThumbprint),
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        refusedAsOutside('file to sign'),
      );
      expect(calls, isEmpty);
    });

    test('file to verify', () async {
      final outside = outsideRoot('app.exe');

      await expectLater(
        verifyWindowsSignature(
          signtoolContext(),
          outside.path,
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        refusedAsOutside('file to verify'),
      );
      expect(calls, isEmpty);
    });
  });

  group('audit regressions', () {
    test(
      'warns when PfxSigner(ephemeralCertStore: false) passes /p on argv',
      () async {
        final pfx = File(p.join(root.path, 'app.pfx'))
          ..writeAsBytesSync([1, 2, 3]);
        final exe = File(p.join(root.path, 'app.exe'))
          ..writeAsBytesSync([4, 5, 6]);
        final ctx = makeContext(
          env: const {'PFX_PASS': 'supersecret'},
          tools: const {'signtool.exe': r'C:\WinSDK\signtool.exe'},
          onCapture: (_) => Future.value((exitCode: 0, stdout: '', stderr: '')),
        );
        await withWindowsSigning(
          ctx,
          PfxSigner(
            pfx: FileSecret(pfx.path, refuseGitTracked: false),
            password: const EnvSecret('PFX_PASS'),
            ephemeralCertStore: false,
          ),
          (session) => signWindowsBinary(
            ctx,
            exe.path,
            session: session,
            host: winHost,
          ),
          host: winHost,
        );
        expect(
          logs.any((l) => l.contains('ephemeralCertStore: false')),
          isTrue,
        );
      },
    );
  });
}
