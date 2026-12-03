import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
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

      for (final bad in ['../evil', 'a/b', r'a\b', 'bad track', 'a..b', '-x']) {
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
                stdout: 'Keystore type: PKCS12',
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

      // chmod 0600 -- called on staged keystore inside private staging dir.
      expect(ran, hasLength(1));
      expect(ran.single.argv, [
        'chmod',
        '0600',
        '--',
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
        },
        verifyKeystore: false,
        host: ShipHost.fake(isWindows: true),
      );

      expect(ran, isEmpty);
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

      // Wrong password -> SecretException (2) with password redacted.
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
              stderr: 'keystore password $secretPass was incorrect',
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
              .having((e) => e.message, 'redacted', contains('<redacted>')),
        ),
      );
    });

    test('refuses unsafe keyAlias and colliding env var names', () async {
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
              return (exitCode: ExitCode.success, stdout: 'ok', stderr: '');
            },
      );

      await verifyAndroidSignature(okCtx, 'app-release.apk');
      await verifyAndroidSignature(okCtx, 'app-release.aab');
      expect(ran, [
        ['apksigner', 'verify', apk.path],
        ['jarsigner', '-verify', '-strict', aab.path],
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
                stderr: 'DOES NOT VERIFY',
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
  });
}
