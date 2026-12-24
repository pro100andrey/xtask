import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/android_artifact.dart';
import 'package:xtask_ship/src/android_config.dart';
import 'package:xtask_ship/src/android_signing.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

typedef _Invocation = ({
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
});

void main() {
  late Directory root;
  late List<String> logs;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_android_sign_test_');
    logs = [];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    Map<String, String> env = const {},
    StartProcess? startWith,
    CaptureProcess? collectWith,
    LocateExecutable? locateWith,
    bool Function()? isInterrupted,
  }) => VerbContext(
    args: const [],
    env: env,
    root: root.path,
    workingDirectory: root.path,
    log: logs.add,
    startWith:
        startWith ??
        (
          argv, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
          timeout,
          stdin,
        }) async => ExitCode.success,
    collectWith: collectWith,
    locateWith: locateWith,
    isInterrupted: isInterrupted,
  );

  group('AndroidConfig & GooglePlayTarget validation', () {
    test('AndroidKeystoreConfig.env provides const defaults and redacts '
        'secrets in toString()', () {
      const cfg = AndroidKeystoreConfig.env();
      expect(cfg.storePathEnv, 'ANDROID_KEYSTORE_PATH');
      expect(cfg.storePasswordEnv, 'ANDROID_KEYSTORE_PASSWORD');
      expect(cfg.keyAliasEnv, 'ANDROID_KEY_ALIAS');
      expect(cfg.keyPasswordEnv, 'ANDROID_KEY_PASSWORD');
      expect(cfg.writeScratchKeyProperties, isFalse);

      final ks = cfg.keystore as EnvSecret;
      expect(ks.envVar, 'ANDROID_KEYSTORE_BASE64');
      expect(ks.encoding, SecretEncoding.base64);

      const inlineCfg = AndroidKeystoreConfig(
        keystore: InlineSecret('raw-ks-secret'),
        storePassword: InlineSecret('super-store-pass'),
        keyAlias: InlineSecret('upload-alias'),
        keyPassword: InlineSecret('super-key-pass'),
      );
      expect('$inlineCfg', isNot(contains('super-store-pass')));
      expect('$inlineCfg', isNot(contains('super-key-pass')));
      expect('$inlineCfg', isNot(contains('raw-ks-secret')));
    });

    test('PlayTrack standard constants and custom track validation', () {
      expect(PlayTrack.internal.name, 'internal');
      expect(PlayTrack.alpha.name, 'alpha');
      expect(PlayTrack.beta.name, 'beta');
      expect(PlayTrack.production.name, 'production');

      const custom = PlayTrack.custom('qa-staging_2.0');
      expect(custom.isValid, isTrue);
      custom.validate();
      expect(custom, const PlayTrack.custom('qa-staging_2.0'));

      for (final formFactor in [
        'wear:production',
        'automotive:beta',
        'tv:qa',
        'google_play_games_pc:production',
      ]) {
        final track = PlayTrack.custom(formFactor);
        expect(track.isValid, isTrue, reason: 'should accept `$formFactor`');
        track.validate();
      }

      for (final bad in [
        '../evil',
        'a/b',
        r'a\b',
        'bad track',
        'a..b',
        '-x',
        ':production',
        'wear:',
        'wear:prod:extra',
        'wear:-bad',
        'wear:.hidden',
        'wear:a..b',
      ]) {
        final track = PlayTrack.custom(bad);
        expect(track.isValid, isFalse, reason: 'should reject `$bad`');
        expect(
          track.validate,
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

    test('PlayReleaseStatus maps to exact Google Play API enum strings', () {
      expect(PlayReleaseStatus.completed.apiValue, 'completed');
      expect(PlayReleaseStatus.draft.apiValue, 'draft');
      expect(PlayReleaseStatus.inProgress.apiValue, 'inProgress');
      expect(PlayReleaseStatus.halted.apiValue, 'halted');
    });

    test('GooglePlayTarget.validate enforces packageName, userFraction, '
        'priority, and releaseName', () {
      const auth = OAuthTokenPlayAuth(InlineSecret('tok'));

      // Valid completed release.
      const GooglePlayTarget(
        packageName: 'com.example.my_app',
        auth: auth,
        inAppUpdatePriority: 3,
        releaseName: '1.2.3 (42)',
      ).validate();

      // Valid inProgress release.
      const GooglePlayTarget(
        packageName: 'com.example.my_app',
        auth: auth,
        track: PlayTrack.production,
        status: PlayReleaseStatus.inProgress,
        userFraction: 0.1,
      ).validate();

      // Invalid packageName.
      expect(
        () => const GooglePlayTarget(
          packageName: 'not_a_package',
          auth: auth,
        ).validate(),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // inProgress without userFraction or out of (0, 1).
      for (final badFraction in <double?>[null, 0, 1, -0.5, 1.2]) {
        expect(
          () => GooglePlayTarget(
            packageName: 'com.example.app',
            auth: auth,
            status: PlayReleaseStatus.inProgress,
            userFraction: badFraction,
          ).validate(),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
          reason: 'inProgress should reject userFraction=$badFraction',
        );
      }

      // completed with userFraction rejected.
      expect(
        () => const GooglePlayTarget(
          packageName: 'com.example.app',
          auth: auth,
          userFraction: 0.5,
        ).validate(),
        throwsA(isA<ShipException>()),
      );

      // inAppUpdatePriority out of 0..5 rejected.
      for (final badPrio in [-1, 6]) {
        expect(
          () => GooglePlayTarget(
            packageName: 'com.example.app',
            auth: auth,
            inAppUpdatePriority: badPrio,
          ).validate(),
          throwsA(isA<ShipException>()),
        );
      }

      // releaseName over Google Play's 50 character limit rejected, 50 allowed.
      GooglePlayTarget(
        packageName: 'com.example.app',
        auth: const OAuthTokenPlayAuth(InlineSecret('t')),
        releaseName: 'a' * 50,
      ).validate();
      expect(
        GooglePlayTarget(
          packageName: 'com.example.app',
          auth: const OAuthTokenPlayAuth(InlineSecret('t')),
          releaseName: 'a' * 51,
        ).validate,
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Multi-line releaseName rejected.
      expect(
        () => const GooglePlayTarget(
          packageName: 'com.example.app',
          auth: auth,
          releaseName: 'bad\nname',
        ).validate(),
        throwsA(isA<ShipException>()),
      );
    });
  });

  group('Java .properties escaping', () {
    test('escapes backslashes, delimiters, comments, newlines, leading spaces, '
        'and non-ASCII characters', () {
      expect(
        escapeJavaPropertiesValue(r'C:\Users\dev\release.keystore'),
        r'C\:\\Users\\dev\\release.keystore',
      );
      expect(
        escapeJavaPropertiesValue('  p@ss=w:rd#1!2\nline2\r\tend'),
        r'\ \ p@ss\=w\:rd\#1\!2\nline2\r\tend',
      );
      expect(escapeJavaPropertiesValue('café'), r'caf\u00e9');

      final formatted = formatAndroidKeyProperties(
        storeFile: r'C:\tmp\ks.jks',
        storePassword: 'a=b:c',
        keyAlias: 'upload',
        keyPassword: 'x\\y\nz',
      );
      expect(
        formatted,
        'storeFile=C\\:\\\\tmp\\\\ks.jks\n'
        'storePassword=a\\=b\\:c\n'
        'keyAlias=upload\n'
        'keyPassword=x\\\\y\\nz\n',
      );
    });
  });

  group('withAndroidSigning', () {
    test('materializes keystore with 0600, emits CI masks, verifies via '
        'keytool -storepass:env, and cleans up scratch', () async {
      final ran = <_Invocation>[];
      final captured = <_Invocation>[];
      final keystoreBytes = utf8.encode('FAKE-JKS-KEYSTORE-BINARY-CONTENT');
      const storePass = 's3cr3t=Store:Pass!';
      const keyPass = 'k3y!Pass#456';
      const alias = 'release-upload';

      final ctx = makeContext(
        env: {
          'GITHUB_ACTIONS': 'true',
          'ANDROID_KEYSTORE_BASE64': base64.encode(keystoreBytes),
          'ANDROID_KEYSTORE_PASSWORD': storePass,
          'ANDROID_KEY_ALIAS': ' $alias ',
          'ANDROID_KEY_PASSWORD': keyPass,
        },
        startWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async {
              ran.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              if (!Platform.isWindows && argv.first == 'chmod') {
                final r = await Process.run(argv.first, argv.skip(1).toList());
                return r.exitCode;
              }
              return ExitCode.success;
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
              captured.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              return (
                exitCode: ExitCode.success,
                // `keytool -list -alias`, jdk21u keytool/Main.java doPrintEntry.
                stdout:
                    'upload, Dec 3, 2026, PrivateKeyEntry, \n'
                    'Certificate fingerprint (SHA-256): AB:CD\n',
                stderr: '',
              );
            },
      );

      late String keystorePathDuringBody;
      final result = await withAndroidSigning(
        ctx,
        const AndroidKeystoreConfig.env(),
        (session) async {
          keystorePathDuringBody = session.keystoreFile.path;
          expect(session.keystoreFile.existsSync(), isTrue);
          expect(session.keystoreFile.readAsBytesSync(), keystoreBytes);
          expect(session.keyPropertiesFile, isNull);
          expect(session.keyAlias, alias);
          expect(session.env, {
            'ANDROID_KEYSTORE_PATH': session.keystoreFile.path,
            'ANDROID_KEYSTORE_PASSWORD': storePass,
            'ANDROID_KEY_ALIAS': alias,
            'ANDROID_KEY_PASSWORD': keyPass,
          });
          expect('$session', isNot(contains(storePass)));
          expect('$session', isNot(contains(keyPass)));
          expect('$session', isNot(contains(alias)));
          if (!Platform.isWindows) {
            expect(session.keystoreFile.statSync().mode & 0x1ff, 0x180);
          }
          return 'signed-ok';
        },
        host: ShipHost.fake(isLinux: true),
      );

      expect(result, 'signed-ok');
      // Scratch directory was deleted after body completed.
      expect(File(keystorePathDuringBody).existsSync(), isFalse);
      // Repo working tree untouched.
      expect(root.listSync(), isEmpty);

      // chmod 0600 called on staged keystore inside private staging dir.
      expect(ran, hasLength(1));
      expect(ran.single.argv, [
        'chmod',
        '0600',
        endsWith(p.basename(keystorePathDuringBody)),
      ]);

      // CI masks emitted for passwords and alias.
      expect(
        logs,
        containsAll([
          '::add-mask::$storePass',
          '::add-mask::$keyPass',
          '::add-mask::$alias',
        ]),
      );

      // keytool received password ONLY via env, never in argv.
      expect(captured, hasLength(1));
      final kt = captured.single;
      expect(kt.argv, [
        'keytool',
        '-list',
        '-keystore',
        keystorePathDuringBody,
        '-alias',
        alias,
        '-storepass:env',
        keytoolStorePasswordEnvVar,
      ]);
      expect(kt.argv.join(' '), isNot(contains(storePass)));
      expect(kt.argv.join(' '), isNot(contains(keyPass)));
      expect(kt.env, {keytoolStorePasswordEnvVar: storePass});
    });

    test('writes escaped scratch key.properties with 0600 and cleans up even '
        'when body throws', () async {
      final ran = <_Invocation>[];
      const storePass = 'pass=with:special\\chars\nline2';
      const keyPass = '  leading!key#pass';

      final ctx = makeContext(
        startWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async {
              ran.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              if (!Platform.isWindows && argv.first == 'chmod') {
                final r = await Process.run(argv.first, argv.skip(1).toList());
                return r.exitCode;
              }
              return ExitCode.success;
            },
      );

      const cfg = AndroidKeystoreConfig(
        keystore: InlineSecret('keystore-bytes'),
        storePassword: InlineSecret(storePass),
        keyAlias: InlineSecret('my-alias'),
        keyPassword: InlineSecret(keyPass),
        writeScratchKeyProperties: true,
      );

      String? propsPath;
      String? ksPath;

      await expectLater(
        withAndroidSigning(
          ctx,
          cfg,
          (session) {
            ksPath = session.keystoreFile.path;
            propsPath = session.keyPropertiesFile?.path;
            expect(propsPath, isNotNull);
            expect(session.env[androidKeyPropertiesPathEnvVar], propsPath);
            expect(session.env[gradleKeyPropertiesProjectEnvVar], propsPath);
            final propsText = session.keyPropertiesFile!.readAsStringSync();
            expect(
              propsText,
              contains(r'storePassword=pass\=with\:special\\chars\nline2'),
            );
            expect(
              propsText,
              contains(r'keyPassword=\ \ leading\!key\#pass'),
            );
            expect(propsText, contains('keyAlias=my-alias'));
            if (!Platform.isWindows) {
              expect(session.keyPropertiesFile!.statSync().mode & 0x1ff, 0x180);
            }
            return Future<void>.error(StateError('build boom'));
          },
          verifyKeystore: false,
          host: ShipHost.fake(isLinux: true),
        ),
        throwsStateError,
      );

      expect(File(ksPath!).existsSync(), isFalse);
      expect(File(propsPath!).existsSync(), isFalse);
      expect(ran.where((r) => r.argv.first == 'chmod'), hasLength(2));
      expect(root.listSync(), isEmpty);
    });

    test('skips chmod on Windows and supports case-insensitive env', () async {
      final ran = <List<String>>[];
      final ctx = makeContext(
        env: {
          'android_keystore_base64': base64.encode(utf8.encode('win-ks')),
          'android_keystore_password': 'win-store-pass',
          'android_key_alias': 'win-alias',
          'android_key_password': 'win-key-pass',
        },
        startWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async {
              ran.add(argv);
              return ExitCode.success;
            },
      );

      await withAndroidSigning(
        ctx,
        const AndroidKeystoreConfig.env(writeScratchKeyProperties: true),
        (session) async {
          expect(session.keystoreFile.existsSync(), isTrue);
          expect(session.keyPropertiesFile!.existsSync(), isTrue);
          expect(session.env['ANDROID_KEY_ALIAS'], 'win-alias');
          expect(
            session.env[androidKeyPropertiesPathEnvVar],
            session.keyPropertiesFile!.path,
          );
          expect(
            session.env[gradleKeyPropertiesProjectEnvVar],
            session.keyPropertiesFile!.path,
          );
        },
        verifyKeystore: false,
        host: ShipHost.fake(isWindows: true),
      );

      expect(ran, isEmpty);
    });

    test('redacts a password keytool echoes before the summary rewrites or '
        'cuts it', () async {
      const password = 'Qz7  spaced  password';
      final ctx = makeContext(
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async => (
              exitCode: ExitCode.taskFailed,
              stdout: '',
              // Once where collapsing whitespace would rewrite it, and once
              // across the length the summary is cut at.
              stderr: 'bad password $password ${'x' * 350} $password',
            ),
      );

      await expectLater(
        withAndroidSigning(
          ctx,
          const AndroidKeystoreConfig(
            keystore: InlineSecret('ks'),
            storePassword: InlineSecret(password),
            keyAlias: InlineSecret('upload'),
            keyPassword: InlineSecret('OtherSecret888'),
          ),
          (_) async => 0,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(
          isA<SecretException>()
              .having((e) => e.message, 'no leak', isNot(contains('Qz7')))
              .having((e) => e.message, 'redacted', contains('<redacted>')),
        ),
      );
    });

    test('preserves ExitCode.missingTool (3) when keytool is missing and '
        'redacts password when keytool fails', () async {
      const secretPass = 'TopSecretPass999';
      const cfg = AndroidKeystoreConfig(
        keystore: InlineSecret('ks'),
        storePassword: InlineSecret(secretPass),
        keyAlias: InlineSecret('upload'),
        keyPassword: InlineSecret('OtherSecret888'),
      );

      // Missing keytool -> ExitCode.missingTool (3).
      final missingCtx = makeContext(
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async =>
                (exitCode: ExitCode.missingTool, stdout: '', stderr: ''),
      );
      await expectLater(
        withAndroidSigning(
          missingCtx,
          cfg,
          (_) async => 0,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );

      // keytool prints its failures to STDOUT, prefixed `keytool error: `, and
      // exits 1 (jdk21u keytool/Main.java `run`, Resources.java; the message
      // is PKCS12KeyStore's). The summary must carry that text.
      final realFailureCtx = makeContext(
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async => (
              exitCode: ExitCode.taskFailed,
              stdout:
                  'keytool error: java.io.IOException: keystore password was '
                  'incorrect\n',
              stderr: '',
            ),
      );
      await expectLater(
        withAndroidSigning(
          realFailureCtx,
          cfg,
          (_) async => 0,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(
          isA<SecretException>().having(
            (e) => e.message,
            'keytool text',
            contains('keystore password was incorrect'),
          ),
        ),
      );

      // Wrong password -> SecretException (2) with password and keyAlias
      // redacted, even if a tool echoes them.
      final badPassCtx = makeContext(
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async => (
              exitCode: ExitCode.taskFailed,
              stdout: '',
              stderr:
                  'keystore password $secretPass for alias upload was '
                  'incorrect',
            ),
      );
      await expectLater(
        withAndroidSigning(
          badPassCtx,
          cfg,
          (_) async => 0,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(
          isA<SecretException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having(
                (e) => e.message,
                'no password leak',
                isNot(contains(secretPass)),
              )
              .having(
                (e) => e.message,
                'no alias leak',
                isNot(contains('upload')),
              )
              .having((e) => e.message, 'redacted', contains('<redacted>')),
        ),
      );

      // Missing keytool via context.which (locateWith) fails before capture.
      var captureCalled = false;
      final missingWhichCtx = makeContext(
        locateWith:
            (
              _, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
            }) => null,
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
              captureCalled = true;
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            },
      );
      await expectLater(
        withAndroidSigning(
          missingWhichCtx,
          cfg,
          (_) async => 0,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );
      expect(captureCalled, isFalse);
    });

    test('refuses unsafe keyAlias, colliding env var names (case-insensitively '
        'on Windows), and keystoreFileName == key.properties', () async {
      final ctx = makeContext();
      await expectLater(
        withAndroidSigning(
          ctx,
          const AndroidKeystoreConfig(
            keystore: InlineSecret('ks'),
            storePassword: InlineSecret('pass'),
            keyAlias: InlineSecret('-injected-flag'),
            keyPassword: InlineSecret('pass'),
          ),
          (_) async => 0,
          verifyKeystore: false,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(isA<SecretException>()),
      );

      await expectLater(
        withAndroidSigning(
          ctx,
          const AndroidKeystoreConfig(
            keystore: InlineSecret('ks'),
            storePassword: InlineSecret('pass'),
            keyAlias: InlineSecret('upload'),
            keyPassword: InlineSecret('pass'),
            storePathEnv: 'SAME_VAR',
            storePasswordEnv: 'SAME_VAR',
          ),
          (_) async => 0,
          verifyKeystore: false,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(isA<SecretException>()),
      );

      // Case-insensitive env collision rejected on Windows, allowed on POSIX.
      const mixedCaseCfg = AndroidKeystoreConfig(
        keystore: InlineSecret('ks'),
        storePassword: InlineSecret('pass'),
        keyAlias: InlineSecret('upload'),
        keyPassword: InlineSecret('pass'),
        storePathEnv: 'SIGN_VAR',
        storePasswordEnv: 'sign_var',
      );
      await expectLater(
        withAndroidSigning(
          ctx,
          mixedCaseCfg,
          (_) async => 0,
          verifyKeystore: false,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(isA<SecretException>()),
      );
      expect(
        await withAndroidSigning(
          ctx,
          mixedCaseCfg,
          (s) async => s.env.length,
          verifyKeystore: false,
          host: ShipHost.fake(isLinux: true),
        ),
        4,
      );

      // Refuses keystoreFileName == key.properties (any case) when
      // writeScratchKeyProperties is true.
      for (final badName in ['key.properties', 'KEY.PROPERTIES']) {
        await expectLater(
          withAndroidSigning(
            ctx,
            AndroidKeystoreConfig(
              keystore: const InlineSecret('ks'),
              storePassword: const InlineSecret('pass'),
              keyAlias: const InlineSecret('upload'),
              keyPassword: const InlineSecret('pass'),
              writeScratchKeyProperties: true,
              keystoreFileName: badName,
            ),
            (_) async => 0,
            verifyKeystore: false,
            host: ShipHost.fake(isWindows: true),
          ),
          throwsA(isA<SecretException>()),
          reason: 'should reject keystoreFileName `$badName`',
        );
      }

      // Refuses env collision with ANDROID_KEY_PROPERTIES_PATH when
      // writeScratchKeyProperties is true.
      await expectLater(
        withAndroidSigning(
          ctx,
          const AndroidKeystoreConfig(
            keystore: InlineSecret('ks'),
            storePassword: InlineSecret('pass'),
            keyAlias: InlineSecret('upload'),
            keyPassword: InlineSecret('pass'),
            storePathEnv: 'android_key_properties_path',
            writeScratchKeyProperties: true,
          ),
          (_) async => 0,
          verifyKeystore: false,
          host: ShipHost.fake(isWindows: true),
        ),
        throwsA(isA<SecretException>()),
      );
    });
  });

  group('what a signing session refuses, in order', () {
    Future<void> refused(
      AndroidKeystoreConfig config,
      String message, {
      bool windows = false,
    }) async {
      logs.clear();
      await expectLater(
        withAndroidSigning(
          makeContext(env: const {'GITHUB_ACTIONS': 'true'}),
          config,
          (_) async => fail('a session was opened'),
          host: windows
              ? ShipHost.fake(isWindows: true)
              : ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<SecretException>()
              .having((e) => e.message, 'message', message)
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile),
        ),
      );
      // Nothing is masked until all three credentials are good.
      expect(logs, isEmpty);
    }

    AndroidKeystoreConfig config({
      String storePathEnv = 'PATH_VAR',
      String storePasswordEnv = 'STORE_VAR',
      String keyAliasEnv = 'ALIAS_VAR',
      String keyPasswordEnv = 'KEY_VAR',
      bool properties = true,
      String fileName = 'release.keystore',
      String storePassword = 'store-pass',
      String keyAlias = 'upload',
      String keyPassword = 'key-pass',
    }) => AndroidKeystoreConfig(
      keystore: const InlineSecret('ks'),
      storePassword: InlineSecret(storePassword),
      keyAlias: InlineSecret(keyAlias),
      keyPassword: InlineSecret(keyPassword),
      storePathEnv: storePathEnv,
      storePasswordEnv: storePasswordEnv,
      keyAliasEnv: keyAliasEnv,
      keyPasswordEnv: keyPasswordEnv,
      writeScratchKeyProperties: properties,
      keystoreFileName: fileName,
    );

    String badName(String field, String name) =>
        'invalid environment variable name `$name` for `$field`: expected '
        '`[A-Za-z_][A-Za-z0-9_]*`';
    const distinct =
        'Android signing environment variable names (`storePathEnv`, '
        '`storePasswordEnv`, `keyAliasEnv`, `keyPasswordEnv`) must be '
        'distinct';
    const fileName =
        'Android `keystoreFileName` must not be `key.properties` when '
        '`writeScratchKeyProperties` is `true`';
    String collides(String reserved) =>
        'Android signing environment variable names must not collide with '
        '`$reserved` when `writeScratchKeyProperties` is `true`';

    test('the names, field by field, then distinctness, the file name and '
        'the reserved variables, all before a secret is read', () async {
      await refused(
        config(
          storePathEnv: '1a',
          storePasswordEnv: '1b',
          storePassword: '',
        ),
        badName('storePathEnv', '1a'),
      );
      await refused(
        config(storePasswordEnv: '1b', keyAliasEnv: '1c'),
        badName('storePasswordEnv', '1b'),
      );
      await refused(
        config(keyAliasEnv: '1c', keyPasswordEnv: '1d'),
        badName('keyAliasEnv', '1c'),
      );
      await refused(
        config(
          keyPasswordEnv: '1d',
          keyAliasEnv: 'STORE_VAR',
        ),
        badName('keyPasswordEnv', '1d'),
      );
      await refused(
        config(keyAliasEnv: 'STORE_VAR', fileName: 'key.properties'),
        distinct,
      );
      await refused(
        config(keyAliasEnv: 'store_var'),
        distinct,
        windows: true,
      );
      await refused(
        config(
          fileName: ' Key.Properties ',
          storePathEnv: androidKeyPropertiesPathEnvVar,
        ),
        fileName,
      );
      await refused(
        config(
          storePathEnv: gradleKeyPropertiesProjectEnvVar,
          storePasswordEnv: androidKeyPropertiesPathEnvVar,
          storePassword: '',
        ),
        collides(androidKeyPropertiesPathEnvVar),
      );
      await refused(
        config(
          keyPasswordEnv: gradleKeyPropertiesProjectEnvVar.toUpperCase(),
        ),
        collides(gradleKeyPropertiesProjectEnvVar),
        windows: true,
      );
    });

    test('without key.properties the file name and the reserved variables '
        'are free', () async {
      var opened = false;
      await withAndroidSigning(
        makeContext(),
        config(
          properties: false,
          storePathEnv: androidKeyPropertiesPathEnvVar,
          fileName: 'key.properties',
        ),
        (session) async => opened = true,
        verifyKeystore: false,
        host: ShipHost.fake(isLinux: true),
      );
      expect(opened, isTrue);
    });

    test('the store password, the alias, the key password, each checked '
        'before the next is read, and masked only once all three are '
        'good', () async {
      const badStore =
          'Android keystore `storePassword` must be non-empty and contain no '
          'NUL bytes';
      const badAlias =
          'Android keystore `keyAlias` must be a non-empty single-line value '
          'not starting with `-`';
      const badKey =
          'Android keystore `keyPassword` must be non-empty and contain no '
          'NUL bytes';

      await refused(config(storePassword: 'a\x00b', keyAlias: '-a'), badStore);
      for (final alias in ['  ', '-a', 'a\nb', 'a\rb', 'a\x00b']) {
        await refused(config(keyAlias: alias, keyPassword: ''), badAlias);
      }
      await refused(config(keyPassword: 'a\x00b'), badKey);
    });
  });

  group('verifyAndroidSignature', () {
    test('uses apksigner for .apk, jarsigner for .aab, supports optional '
        'fallback, and preserves ExitCode.missingTool (3)', () async {
      final apk = File(p.join(root.path, 'app-release.apk'))
        ..writeAsBytesSync([1, 2, 3]);
      final aab = File(p.join(root.path, 'app-release.aab'))
        ..writeAsBytesSync([1, 2, 3]);
      final ran = <List<String>>[];

      final okCtx = makeContext(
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
              ran.add(argv);
              return (
                exitCode: ExitCode.success,
                // `apksigner verify` without `-v` prints nothing on success
                // (apksig ApkSignerTool.verify).
                stdout: argv.first == 'jarsigner' ? 'jar verified.\n' : '',
                stderr: '',
              );
            },
      );

      await verifyAndroidSignature(okCtx, 'app-release.apk');
      await verifyAndroidSignature(okCtx, 'app-release.aab');
      expect(ran, [
        ['apksigner', 'verify', apk.path],
        [
          'jarsigner',
          '-J-Duser.language=en',
          '-J-Duser.country=US',
          '-verify',
          '-strict',
          aab.path,
        ],
      ]);

      // Missing apksigner preserves exit 3 by default.
      final noApksignerCtx = makeContext(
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
              if (argv.first == 'apksigner') {
                return (exitCode: ExitCode.missingTool, stdout: '', stderr: '');
              }
              return (
                exitCode: ExitCode.success,
                stdout: 'jar verified',
                stderr: '',
              );
            },
      );
      await expectLater(
        verifyAndroidSignature(noApksignerCtx, apk.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );

      // With fallbackToJarsigner: true, falls back to jarsigner.
      await verifyAndroidSignature(
        noApksignerCtx,
        apk.path,
        fallbackToJarsigner: true,
      );

      // Missing jarsigner for .aab preserves exit 3.
      final noToolsCtx = makeContext(
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async =>
                (exitCode: ExitCode.missingTool, stdout: '', stderr: ''),
      );
      await expectLater(
        verifyAndroidSignature(noToolsCtx, aab.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );

      // Invalid APK signature (exit 1) does NOT fall back to jarsigner.
      final badSigTools = <String>[];
      final badSigCtx = makeContext(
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
              badSigTools.add(argv.first);
              return (
                exitCode: ExitCode.taskFailed,
                stdout: '',
                // ApkSignerTool.verify prints this to stderr, exit 1.
                stderr: 'DOES NOT VERIFY\n',
              );
            },
      );
      await expectLater(
        verifyAndroidSignature(
          badSigCtx,
          apk.path,
          fallbackToJarsigner: true,
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.taskFailed,
          ),
        ),
      );
      expect(badSigTools, ['apksigner']);
    });

    test('uses locateWith for fallbackToJarsigner without invoking missing '
        'apksigner', () async {
      final apk = File(p.join(root.path, 'fallback.apk'))
        ..writeAsBytesSync([1, 2, 3]);
      final invoked = <List<String>>[];

      final ctx = makeContext(
        locateWith:
            (
              exe, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
            }) => exe == 'jarsigner' ? '/usr/bin/jarsigner' : null,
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
              if (argv.first == 'apksigner') {
                fail('should not invoke missing apksigner when which is null');
              }
              invoked.add(argv);
              return (
                exitCode: ExitCode.success,
                stdout: 'jar verified.\n',
                stderr: '',
              );
            },
      );

      await expectLater(
        verifyAndroidSignature(ctx, apk.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );
      expect(invoked, isEmpty);

      await verifyAndroidSignature(ctx, apk.path, fallbackToJarsigner: true);
      expect(invoked, [
        [
          'jarsigner',
          '-J-Duser.language=en',
          '-J-Duser.country=US',
          '-verify',
          '-strict',
          apk.path,
        ],
      ]);
    });

    test('handles jarsigner exit 4 for self-signed upload keystores and '
        'rejects unsigned, expired, weak, disabled, or exit 16 jars', () async {
      final aab = File(p.join(root.path, 'signed.aab'))
        ..writeAsBytesSync([1, 2, 3]);

      VerbContext jarsignerCtx(int code, String stdout, {String stderr = ''}) =>
          makeContext(
            collectWith:
                (
                  argv, {
                  workingDirectory,
                  env,
                  unsetEnv,
                  includeParentEnvironment = true,
                  timeout,
                  stdin,
                }) async => (exitCode: code, stdout: stdout, stderr: stderr),
          );

      // Texts and exit bits are those of OpenJDK `jarsigner -verify -strict`
      // (jdk21u src/jdk.jartool/share/classes/sun/security/tools/jarsigner/
      // Main.java and Resources.java): an upload key is self-signed, so the
      // chain does not validate; both set exit bit 4 and print `jar verified,
      // with signer errors.` followed by an `Error:` section.
      await verifyAndroidSignature(
        jarsignerCtx(
          4,
          'jar verified, with signer errors.\n\nError:\n'
          'This jar contains entries whose certificate chain is invalid. '
          'Reason: PKIX path building failed: '
          'sun.security.provider.certpath.'
          'SunCertPathBuilderException: unable to find valid certification '
          'path to requested target\n'
          'This jar contains entries whose signer certificate is '
          'self-signed.\n',
        ),
        aab.path,
      );

      // Bit 8 is a key-usage warning; it may come with bit 4.
      for (final code in const [4, 8, 12]) {
        await verifyAndroidSignature(
          jarsignerCtx(
            code,
            'jar verified, with signer errors.\n\nError:\n'
            "This jar contains entries whose signer certificate's KeyUsage "
            "extension doesn't allow code signing.\n",
          ),
          aab.path,
        );
      }
      await verifyAndroidSignature(
        jarsignerCtx(0, 'jar verified.\n'),
        aab.path,
      );

      // `-strict` never sets bit 2 (Main.java sets only 4, 8, 16, 32, 64), so
      // an exit code carrying it is not jarsigner's verdict on the signature.
      for (final code in const [2, 6, 10, 14]) {
        await expectLater(
          verifyAndroidSignature(
            jarsignerCtx(code, 'jar verified.\n'),
            aab.path,
          ),
          throwsA(isA<ShipException>()),
          reason: 'exit $code carries bit 2',
        );
      }

      // Exit 0 without `jar verified` or with `jar is unsigned` -> REJECTED!
      for (final badCase in const <(int, String)>[
        (0, 'jar is unsigned.\n'),
        (0, 'unexpected output\n'),
        (4, 'jar is unsigned.\n'),
        (
          4,
          'jar verified, with signer errors.\n\nError:\n'
              'This jar contains entries whose signer certificate has '
              'expired. \n',
        ),
        (
          4,
          'jar verified, with signer errors.\n\nError:\n'
              'This jar contains entries whose signer certificate is not yet '
              'valid. \n',
        ),
        // Legacy algorithms are warnings that set no exit bit.
        (
          0,
          'jar verified.\n\nWarning:\nThe SHA1 digest algorithm is '
              'considered a security risk. This algorithm will be disabled in '
              'a future update.\n',
        ),
        (
          0,
          'jar verified.\n\nWarning:\nThe RSA-1024 signing key is '
              'considered a security risk. It will be disabled in a future '
              'update.\n',
        ),
        // A signature made with a disabled algorithm: the jar is treated as
        // unsigned, which jarsigner reports with exit 0.
        (
          0,
          'The jar will be treated as unsigned, because it is signed with a '
              'weak algorithm that is now disabled.\n\nRe-run jarsigner with '
              'the -verbose option for more details.\n',
        ),
        (
          16,
          'jar verified, with signer errors.\n\nError:\nThis jar contains '
              'unsigned entries which have not been integrity-checked. \n',
        ),
        (1, 'jarsigner: java.lang.SecurityException: invalid SHA-256 digest\n'),
        (32, 'jar verified.\n'),
        (64, 'jar verified.\n'),
      ]) {
        await expectLater(
          verifyAndroidSignature(
            jarsignerCtx(badCase.$1, badCase.$2),
            aab.path,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.taskFailed,
            ),
          ),
          reason:
              'should reject exit=${badCase.$1} '
              'stdout=${jsonEncode(badCase.$2)}',
        );
      }
    });

    test('finds apksigner in the highest build-tools of ANDROID_HOME or '
        'ANDROID_SDK_ROOT when it is not on PATH, and exits 3 when it is '
        'nowhere', () async {
      final apk = File(p.join(root.path, 'app.apk'))
        ..writeAsBytesSync([1, 2, 3]);
      final sdk = Directory(p.join(root.path, 'sdk'))..createSync();
      for (final version in ['33.0.2', '34.0.0', '9.0.0', '35.0.0-rc1']) {
        final dir = Directory(p.join(sdk.path, 'build-tools', version))
          ..createSync(recursive: true);
        if (version != '35.0.0-rc1') {
          File(p.join(dir.path, 'apksigner')).writeAsStringSync('');
        }
      }

      final ran = <List<String>>[];
      final ctx = makeContext(
        locateWith:
            (
              name, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
            }) => null,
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
              ran.add(argv);
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            },
      );

      for (final variable in ['ANDROID_HOME', 'ANDROID_SDK_ROOT']) {
        ran.clear();
        final envCtx = makeContext(
          env: {variable: sdk.path},
          locateWith:
              (
                name, {
                workingDirectory,
                env,
                unsetEnv,
                includeParentEnvironment = true,
              }) => null,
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
                ran.add(argv);
                return (exitCode: ExitCode.success, stdout: '', stderr: '');
              },
        );
        await verifyAndroidSignature(
          envCtx,
          apk.path,
          host: ShipHost.fake(isLinux: true),
        );
        expect(ran.single, [
          p.join(sdk.path, 'build-tools', '34.0.0', 'apksigner'),
          'verify',
          apk.path,
        ]);
      }

      expect(
        findApksignerInAndroidSdk(
          ShipHost.fake(isLinux: true, environment: {'ANDROID_HOME': sdk.path}),
        ),
        p.join(sdk.path, 'build-tools', '34.0.0', 'apksigner'),
      );

      await expectLater(
        verifyAndroidSignature(
          ctx,
          apk.path,
          host: ShipHost.fake(isLinux: true),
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
  });
}
