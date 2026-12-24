import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/android_artifact.dart';
import 'package:xtask_ship/src/android_build.dart';
import 'package:xtask_ship/src/android_config.dart';
import 'package:xtask_ship/src/flutter_build.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/version.dart';
import 'package:xtask_ship/src/zip.dart';

typedef _RunCall = ({
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
});

void _writeFakeAab(File file) {
  ZipWriter.writeFile(file, [
    ZipEntry(
      name: 'base/manifest/AndroidManifest.xml',
      bytes: Uint8List.fromList(utf8.encode('<manifest/>')),
    ),
    ZipEntry(
      name: 'BundleConfig.pb',
      bytes: Uint8List.fromList([0x08, 0x01]),
    ),
  ]);
}

void _writeFakeApk(File file) {
  ZipWriter.writeFile(file, [
    ZipEntry(
      name: 'AndroidManifest.xml',
      bytes: Uint8List.fromList(utf8.encode('<manifest/>')),
    ),
    ZipEntry(
      name: 'classes.dex',
      bytes: Uint8List.fromList([0x64, 0x65, 0x78, 0x0a]),
    ),
  ]);
}

void main() {
  late Directory root;
  late List<String> logs;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_android_build_test_');
    logs = [];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    List<String> args = const [],
    Map<String, String> env = const {},
    StartProcess? startWith,
    CaptureProcess? collectWith,
    LocateExecutable? locateWith,
  }) => VerbContext(
    args: args,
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
  );

  group('buildAndroidBundle & androidBuildBundle', () {
    test('runs flutter build appbundle with signing env, version, flavor, '
        'obfuscate, defines, and verifies .aab + signature', () async {
      final runs = <_RunCall>[];
      final captures = <List<String>>[];
      String? keystorePathDuringBuild;
      String? keyPropsPathDuringBuild;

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
              runs.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              if (argv.first == 'flutter') {
                keystorePathDuringBuild = env?['ANDROID_KEYSTORE_PATH'];
                keyPropsPathDuringBuild = env?[androidKeyPropertiesPathEnvVar];
                expect(
                  File(keystorePathDuringBuild!).existsSync(),
                  isTrue,
                );
                expect(
                  File(keyPropsPathDuringBuild!).existsSync(),
                  isTrue,
                );
                final aab = File(
                  p.join(
                    root.path,
                    'build',
                    'app',
                    'outputs',
                    'bundle',
                    'prodRelease',
                    'app-prod-release.aab',
                  ),
                );
                _writeFakeAab(aab);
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
              captures.add(argv);
              return (
                exitCode: ExitCode.success,
                stdout: argv.first == 'jarsigner'
                    ? 'jar verified.\n'
                    : 'Keystore type: PKCS12',
                stderr: '',
              );
            },
      );

      const app = AndroidApp(
        packageName: 'com.example.shop',
        flavor: 'prod',
        keystore: AndroidKeystoreConfig(
          keystore: InlineSecret('fake-ks'),
          storePassword: InlineSecret('store-secret'),
          keyAlias: InlineSecret('upload'),
          keyPassword: InlineSecret('key-secret'),
          writeScratchKeyProperties: true,
        ),
      );

      final result = await buildAndroidBundle(
        ctx,
        app,
        version: const AppVersion(versionName: '2.4.0', buildNumber: 120),
        verifySignature: true,
        host: ShipHost.fake(isLinux: true),
        options: const FlutterBuildOptions(
          obfuscate: true,
          splitDebugInfo: 'build/symbols',
          dartDefines: {'ENV': 'prod', 'API_URL': 'https://api.example'},
          dartDefineFromFile: ['config/base.json', 'config/prod.json'],
        ),
      );

      expect(result.verified, isTrue);
      expect(result.flavor, 'prod');
      expect(
        result.version,
        const AppVersion(versionName: '2.4.0', buildNumber: 120),
      );
      expect(result.artifact.path, endsWith('app-prod-release.aab'));

      // Scratch files deleted after build returns.
      expect(File(keystorePathDuringBuild!).existsSync(), isFalse);
      expect(File(keyPropsPathDuringBuild!).existsSync(), isFalse);

      final flutterCall = runs.singleWhere((r) => r.argv.first == 'flutter');
      expect(flutterCall.workingDirectory, root.path);
      expect(flutterCall.argv, [
        'flutter',
        'build',
        'appbundle',
        '--release',
        '--build-name=2.4.0',
        '--build-number=120',
        '--flavor',
        'prod',
        '--obfuscate',
        '--split-debug-info=build/symbols',
        '--dart-define=API_URL=https://api.example',
        '--dart-define=ENV=prod',
        '--dart-define-from-file=config/base.json',
        '--dart-define-from-file=config/prod.json',
      ]);
      // Secrets stay strictly in env, never argv.
      expect(flutterCall.argv.join(' '), isNot(contains('store-secret')));
      expect(flutterCall.argv.join(' '), isNot(contains('key-secret')));
      expect(flutterCall.env?['ANDROID_KEYSTORE_PASSWORD'], 'store-secret');
      expect(flutterCall.env?['ANDROID_KEY_PASSWORD'], 'key-secret');
      expect(
        flutterCall.env?[gradleKeyPropertiesProjectEnvVar],
        keyPropsPathDuringBuild,
      );

      // keytool verification + jarsigner signature check both ran.
      expect(captures.map((c) => c.first), ['keytool', 'jarsigner']);
    });

    test(
      'supports useGradle: true on POSIX (with -PkeyPropertiesPath) and '
      'Windows (omitting -PkeyPropertiesPath from gradlew.bat argv)',
      () async {
        final androidDir = Directory(p.join(root.path, 'android'))
          ..createSync();
        File(p.join(androidDir.path, 'gradlew')).writeAsStringSync('#!/bin/sh');
        File(p.join(androidDir.path, 'gradlew.bat')).writeAsStringSync('@echo');

        for (final isWindows in [false, true]) {
          final runs = <_RunCall>[];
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
                  runs.add((
                    argv: argv,
                    workingDirectory: workingDirectory,
                    env: env,
                  ));
                  if (argv.first.contains('gradlew')) {
                    final aab = File(
                      p.join(
                        androidDir.path,
                        'app',
                        'build',
                        'outputs',
                        'bundle',
                        'stagingRelease',
                        'app-staging-release.aab',
                      ),
                    );
                    _writeFakeAab(aab);
                  }
                  return ExitCode.success;
                },
          );

          const app = AndroidApp(
            packageName: 'com.example.gradle',
            flavor: 'staging',
            keystore: AndroidKeystoreConfig(
              keystore: InlineSecret('ks'),
              storePassword: InlineSecret('sp'),
              keyAlias: InlineSecret('al'),
              keyPassword: InlineSecret('kp'),
              writeScratchKeyProperties: true,
            ),
          );

          final res = await buildAndroidBundle(
            ctx,
            app,
            useGradle: true,
            verifyKeystore: false,
            host: isWindows
                ? ShipHost.fake(isWindows: true)
                : ShipHost.fake(isLinux: true),
          );

          expect(res.artifact.existsSync(), isTrue);
          final gradleCall = runs.singleWhere(
            (r) => r.argv.first.contains('gradlew'),
          );
          expect(gradleCall.workingDirectory, androidDir.path);
          expect(
            gradleCall.argv.first,
            isWindows ? r'.\gradlew.bat' : './gradlew',
          );
          expect(gradleCall.argv[1], 'bundleStagingRelease');
          expect(
            gradleCall.argv.any((a) => a.startsWith('-PversionName')),
            isFalse,
          );
          expect(
            gradleCall.argv.any((a) => a.startsWith('-PkeyPropertiesPath=')),
            isWindows ? isFalse : isTrue,
          );
          expect(
            gradleCall.env?[gradleKeyPropertiesProjectEnvVar],
            isNotNull,
          );
          expect(
            gradleCall.env?[androidKeyPropertiesPathEnvVar],
            gradleCall.env?[gradleKeyPropertiesProjectEnvVar],
          );
        }
      },
    );

    test('refuses version or buildNumber with useGradle: true before running '
        'anything, because the Flutter Gradle plugin ignores -P version '
        'arguments', () async {
      final runs = <List<String>>[];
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
              runs.add(argv);
              return ExitCode.success;
            },
      );
      const app = AndroidApp(packageName: 'com.example.gradle');
      for (final call in <Future<Object?> Function()>[
        () => buildAndroidBundle(
          ctx,
          app,
          version: const AppVersion(versionName: '1.0.0', buildNumber: 7),
          useGradle: true,
        ),
        () => buildAndroidBundle(
          ctx,
          app,
          buildNumber: const PubspecBuildNumber(),
          useGradle: true,
        ),
      ]) {
        await expectLater(
          call(),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having(
                  (e) => e.message,
                  'message',
                  contains('local.properties'),
                ),
          ),
        );
      }
      expect(runs, isEmpty);
    });

    test(
      'discovers camelCase flavor AAB artifacts (exact-case and lowercase)',
      () async {
        for (final (variantDir, fileName) in const [
          ('prodFreeRelease', 'app-prodFree-release.aab'),
          ('prodfreeRelease', 'app-prodfree-release.aab'),
        ]) {
          final bundleRoot = Directory(
            p.join(root.path, 'build', 'app', 'outputs', 'bundle'),
          );
          if (bundleRoot.existsSync()) {
            bundleRoot.deleteSync(recursive: true);
          }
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
                  _writeFakeAab(
                    File(p.join(bundleRoot.path, variantDir, fileName)),
                  );
                  return ExitCode.success;
                },
          );
          final res = await buildAndroidBundle(
            ctx,
            const AndroidApp(
              packageName: 'com.example.camel',
              flavor: 'prodFree',
            ),
            host: ShipHost.fake(isLinux: true),
          );
          expect(p.basename(res.artifact.path), fileName);
        }
      },
    );

    test('rejects conflicting version+buildNumber, newlines in dartDefines, '
        'invalid versionName, missing projectDir, and missing tool via '
        'locateWith', () async {
      const app = AndroidApp(packageName: 'com.example.app');

      // Both version and buildNumber -> ArgumentError.
      await expectLater(
        buildAndroidBundle(
          makeContext(),
          app,
          version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
          buildNumber: const FixedBuildNumber(2),
        ),
        throwsArgumentError,
      );
      await expectLater(
        buildAndroidApk(
          makeContext(),
          app,
          version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
          buildNumber: const FixedBuildNumber(2),
        ),
        throwsArgumentError,
      );

      // Newline / CR in dartDefines value -> ExitCode.invalidFile.
      for (final badVal in ['line1\nline2', 'line1\rline2']) {
        await expectLater(
          buildAndroidBundle(
            makeContext(),
            app,
            options: FlutterBuildOptions(
              dartDefines: {'KEY': badVal},
            ),
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
      }

      // Invalid androidVersionName -> ExitCode.invalidFile.
      for (final badName in [
        '',
        '   ',
        '-flag',
        '1.0\n2.0',
        '1.0\r2.0',
        '1\x00',
      ]) {
        await expectLater(
          buildAndroidBundle(
            makeContext(),
            app,
            version: AppVersion(versionName: badName, buildNumber: 1),
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
          reason: 'should reject androidVersionName=${jsonEncode(badName)}',
        );
      }

      // Non-existent projectDir -> ExitCode.invalidFile.
      await expectLater(
        buildAndroidBundle(
          makeContext(),
          const AndroidApp(
            packageName: 'com.example.app',
            projectDir: 'does_not_exist',
          ),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Missing flutter via locateWith -> ExitCode.missingTool before run.
      var runCalled = false;
      final noFlutterCtx = makeContext(
        locateWith:
            (
              _, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
            }) => null,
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
              runCalled = true;
              return ExitCode.success;
            },
      );
      await expectLater(
        buildAndroidBundle(noFlutterCtx, app),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );
      expect(runCalled, isFalse);
    });

    test('validates pre-flight options and preserves ExitCode.missingTool (3) '
        'in androidBuildBundle verb', () async {
      const app = AndroidApp(packageName: 'com.example.app');

      // obfuscate without splitDebugInfo -> exit 2.
      final verbObf = androidBuildBundle(
        app,
        options: const FlutterBuildOptions(
          obfuscate: true,
        ),
      );
      expect(await verbObf(makeContext()), ExitCode.invalidFile);

      // useGradle with Flutter-only flags -> exit 2.
      final verbGradle = androidBuildBundle(
        app,
        useGradle: true,
        options: const FlutterBuildOptions(
          dartDefines: {'A': '1'},
        ),
      );
      expect(await verbGradle(makeContext()), ExitCode.invalidFile);

      // Missing flutter -> exit 3.
      final missingCtx = makeContext(
        startWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async => ExitCode.missingTool,
      );
      expect(await androidBuildBundle(app)(missingCtx), ExitCode.missingTool);

      // Unexpected CLI args -> exit 2.
      expect(
        await androidBuildBundle(app)(makeContext(args: const ['extra'])),
        ExitCode.invalidFile,
      );
    });
  });

  group('buildAndroidApk & androidBuildApk', () {
    test(
      'builds split-per-abi APKs and verifies all generated files',
      () async {
        final runs = <_RunCall>[];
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
                runs.add((
                  argv: argv,
                  workingDirectory: workingDirectory,
                  env: env,
                ));
                final outDir = p.join(
                  root.path,
                  'build',
                  'app',
                  'outputs',
                  'flutter-apk',
                );
                for (final abi in ['armeabi-v7a', 'arm64-v8a', 'x86_64']) {
                  _writeFakeApk(File(p.join(outDir, 'app-$abi-release.apk')));
                }
                return ExitCode.success;
              },
        );

        const app = AndroidApp(packageName: 'com.example.apks');
        final res = await buildAndroidApk(
          ctx,
          app,
          version: const AppVersion(versionName: '3.1.0', buildNumber: 31),
          splitPerAbi: true,
          host: ShipHost.fake(isLinux: true),
        );

        expect(res.verified, isTrue);
        expect(res.artifacts, hasLength(3));
        expect(
          res.artifacts.map((f) => p.basename(f.path)),
          [
            'app-arm64-v8a-release.apk',
            'app-armeabi-v7a-release.apk',
            'app-x86_64-release.apk',
          ],
        );
        expect(runs.single.argv, [
          'flutter',
          'build',
          'apk',
          '--release',
          '--split-per-abi',
          '--build-name=3.1.0',
          '--build-number=31',
        ]);

        final code = await androidBuildApk(
          app,
          splitPerAbi: true,
          host: ShipHost.fake(isLinux: true),
        )(ctx);
        expect(code, ExitCode.success);
      },
    );

    test('discovers camelCase prodFree APK with stale app-dev-release.apk '
        'present and never falls back to another flavor', () async {
      final outDir = Directory(
        p.join(root.path, 'build', 'app', 'outputs', 'flutter-apk'),
      )..createSync(recursive: true);
      _writeFakeApk(File(p.join(outDir.path, 'app-dev-release.apk')));

      const app = AndroidApp(
        packageName: 'com.example.camel',
        flavor: 'prodFree',
      );

      // Only stale app-dev-release.apk present -> MUST NOT fall back to dev!
      await expectLater(
        buildAndroidApk(
          makeContext(),
          app,
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(isA<ShipException>()),
      );

      // Exact-case app-prodFree-release.apk present alongside stale dev APK.
      final exactApk = File(p.join(outDir.path, 'app-prodFree-release.apk'));
      _writeFakeApk(exactApk);
      final exactRes = await buildAndroidApk(
        makeContext(),
        app,
        host: ShipHost.fake(isLinux: true),
      );
      expect(p.basename(exactRes.artifact.path), 'app-prodFree-release.apk');

      // Lowercase app-prodfree-release.apk present alongside stale dev APK.
      exactApk.deleteSync();
      final lowerApk = File(p.join(outDir.path, 'app-prodfree-release.apk'));
      _writeFakeApk(lowerApk);
      final lowerRes = await buildAndroidApk(
        makeContext(),
        app,
        host: ShipHost.fake(isLinux: true),
      );
      expect(p.basename(lowerRes.artifact.path), 'app-prodfree-release.apk');
    });

    test(
      'splitPerAbi excludes universal APKs and stale flavored APKs',
      () async {
        final outDir = Directory(
          p.join(root.path, 'build', 'app', 'outputs', 'flutter-apk'),
        )..createSync(recursive: true);

        // Seed stale universal, dev universal, and dev split APKs. Names are
        // `app[-<abi>][-<flavor, lower case>]-<mode>.apk`, as Flutter's
        // CopyFlutterApksTask.apkFileName writes them:
        // https://github.com/flutter/flutter/blob/stable/packages/flutter_tools/gradle/src/main/kotlin/tasks/CopyFlutterApksTask.kt
        _writeFakeApk(File(p.join(outDir.path, 'app-release.apk')));
        _writeFakeApk(File(p.join(outDir.path, 'app-dev-release.apk')));
        _writeFakeApk(
          File(p.join(outDir.path, 'app-arm64-v8a-dev-release.apk')),
        );

        // Unflavored splitPerAbi with NO unflavored ABI APKs -> fails!
        const plainApp = AndroidApp(packageName: 'com.example.apks');
        await expectLater(
          buildAndroidApk(
            makeContext(),
            plainApp,
            splitPerAbi: true,
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(isA<ShipException>()),
        );

        // Add unflavored ABI APKs -> returns ONLY unflavored ABI APKs.
        _writeFakeApk(File(p.join(outDir.path, 'app-arm64-v8a-release.apk')));
        _writeFakeApk(File(p.join(outDir.path, 'app-x86_64-release.apk')));
        final plainRes = await buildAndroidApk(
          makeContext(),
          plainApp,
          splitPerAbi: true,
          host: ShipHost.fake(isLinux: true),
        );
        expect(
          plainRes.artifacts.map((f) => p.basename(f.path)),
          ['app-arm64-v8a-release.apk', 'app-x86_64-release.apk'],
        );

        // Flavored splitPerAbi excludes universal app-prodfree-release.apk and
        // other flavors; Flutter lower-cases the flavor and puts the ABI
        // before it.
        _writeFakeApk(File(p.join(outDir.path, 'app-prodfree-release.apk')));
        _writeFakeApk(
          File(p.join(outDir.path, 'app-arm64-v8a-prodfree-release.apk')),
        );
        _writeFakeApk(
          File(p.join(outDir.path, 'app-armeabi-v7a-prodfree-release.apk')),
        );
        final flavoredRes = await buildAndroidApk(
          makeContext(),
          const AndroidApp(packageName: 'com.example.apks', flavor: 'prodFree'),
          splitPerAbi: true,
          host: ShipHost.fake(isLinux: true),
        );
        expect(
          flavoredRes.artifacts.map((f) => p.basename(f.path)),
          [
            'app-arm64-v8a-prodfree-release.apk',
            'app-armeabi-v7a-prodfree-release.apk',
          ],
        );
      },
    );
  });

  group('verifyArtifact: false', () {
    const app = AndroidApp(packageName: 'com.example.shop');
    const apk = 'build/app/outputs/flutter-apk/app-release.apk';
    const splitApks = [
      'build/app/outputs/flutter-apk/app-arm64-v8a-release.apk',
      'build/app/outputs/flutter-apk/app-x86_64-release.apk',
    ];
    const aab = 'build/app/outputs/bundle/release/app-release.aab';

    final builds =
        <String, (List<String>, Future<void> Function(VerbContext, bool))>{
          'apk': (
            [apk],
            (context, verifySignature) => buildAndroidApk(
              context,
              app,
              verifyArtifact: false,
              verifySignature: verifySignature,
              host: ShipHost.fake(isLinux: true),
            ),
          ),
          'split-per-abi apk': (
            splitApks,
            (context, verifySignature) => buildAndroidApk(
              context,
              app,
              splitPerAbi: true,
              verifyArtifact: false,
              verifySignature: verifySignature,
              host: ShipHost.fake(isLinux: true),
            ),
          ),
          'aab': (
            [aab],
            (context, verifySignature) => buildAndroidBundle(
              context,
              app,
              verifyArtifact: false,
              verifySignature: verifySignature,
              host: ShipHost.fake(isLinux: true),
            ),
          ),
        };

    for (final MapEntry(key: kind, value: (paths, build)) in builds.entries) {
      /// Runs the build over artifacts that are no ZIP archives, answering the
      /// signature tool with [toolExit], and records the files it was given.
      Future<void> buildSigned(List<String> checked, {int toolExit = 0}) =>
          build(
            makeContext(
              locateWith:
                  (
                    name, {
                    workingDirectory,
                    env,
                    unsetEnv,
                    includeParentEnvironment = true,
                  }) => name,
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
                    checked.add(p.basename(argv.last));
                    return (
                      exitCode: toolExit,
                      stdout: 'jar verified.\n',
                      stderr: '',
                    );
                  },
            ),
            true,
          );

      void seed() {
        for (final path in paths) {
          File(p.join(root.path, path))
            ..createSync(recursive: true)
            ..writeAsStringSync('not a zip');
        }
      }

      test('still verifies the signature of every $kind', () async {
        seed();
        final checked = <String>[];
        await buildSigned(checked);
        expect(checked, paths.map(p.basename));

        await expectLater(
          buildSigned(<String>[], toolExit: 1),
          throwsA(isA<ShipException>()),
        );
      });

      test('still fails when the build left no $kind', () async {
        await expectLater(
          build(makeContext(), false),
          throwsA(isA<ShipException>()),
        );
      });
    }
  });

  group('packNativeDebugSymbols', () {
    test('writes <abi>/<name>.so directly at ZIP root in exact Google Play '
        'Console layout and ignores unrelated files/dirs', () {
      final libsDir = Directory(p.join(root.path, 'native_libs'))..createSync();
      File(p.join(libsDir.path, 'arm64-v8a', 'libapp.so'))
        ..createSync(recursive: true)
        ..writeAsBytesSync([0x7f, 0x45, 0x4c, 0x46, 0x02]);
      File(p.join(libsDir.path, 'arm64-v8a', 'libflutter.so'))
        ..createSync(recursive: true)
        ..writeAsBytesSync([0x7f, 0x45, 0x4c, 0x46, 0x03]);
      File(p.join(libsDir.path, 'arm64-v8a', 'README.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('ignore me');
      File(p.join(libsDir.path, 'armeabi-v7a', 'libapp.so'))
        ..createSync(recursive: true)
        ..writeAsBytesSync([0x7f, 0x45, 0x4c, 0x46, 0x01]);
      File(p.join(libsDir.path, 'mips64', 'libignored.so'))
        ..createSync(recursive: true)
        ..writeAsBytesSync([0x00]);

      final outZip = File(p.join(root.path, 'native-debug-symbols.zip'));
      final written = packNativeDebugSymbols(libsDir, outZip);
      expect(written.path, outZip.path);
      expect(outZip.existsSync(), isTrue);

      final reader = ZipReader.fromFile(outZip);
      final names = reader.listEntries().map((e) => e.name).toList();
      expect(names, [
        'arm64-v8a/libapp.so',
        'arm64-v8a/libflutter.so',
        'armeabi-v7a/libapp.so',
      ]);
      expect(
        reader.readEntry('arm64-v8a/libapp.so')!.bytes,
        Uint8List.fromList([0x7f, 0x45, 0x4c, 0x46, 0x02]),
      );
    });

    test('refuses missing directory, empty symbol output, and output inside '
        'source directory', () {
      final missingDir = Directory(p.join(root.path, 'does_not_exist'));
      final outZip = File(p.join(root.path, 'symbols.zip'));
      expect(
        () => packNativeDebugSymbols(missingDir, outZip),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      final emptyLibs = Directory(p.join(root.path, 'empty_libs'))
        ..createSync();
      Directory(p.join(emptyLibs.path, 'arm64-v8a')).createSync();
      File(
        p.join(emptyLibs.path, 'arm64-v8a', 'not-so.txt'),
      ).writeAsStringSync('hello');
      expect(
        () => packNativeDebugSymbols(emptyLibs, outZip),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
      expect(outZip.existsSync(), isFalse);

      // Output ZIP inside source directory refused.
      File(
        p.join(emptyLibs.path, 'arm64-v8a', 'libapp.so'),
      ).writeAsBytesSync([1, 2, 3]);
      expect(
        () => packNativeDebugSymbols(
          emptyLibs,
          File(p.join(emptyLibs.path, 'nested.zip')),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      if (!Platform.isWindows) {
        final symDir = Directory(p.join(root.path, 'sym_libs'))..createSync();
        final abiDir = Directory(p.join(symDir.path, 'arm64-v8a'))
          ..createSync();
        final outsideTarget = File(p.join(root.path, 'outside.so'))
          ..writeAsBytesSync([1, 2, 3]);
        Link(p.join(abiDir.path, 'libevil.so')).createSync(outsideTarget.path);
        expect(
          () => packNativeDebugSymbols(symDir, outZip),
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
  });

  group('verifyAndroidArtifact', () {
    test('accepts resource names that differ only in letter case, as resource '
        'shrinking produces them', () async {
      final bytes = ZipWriter.writeBytes([
        ZipEntry(
          name: 'AndroidManifest.xml',
          bytes: Uint8List.fromList(utf8.encode('<manifest/>')),
        ),
        ZipEntry(name: 'res/aB.xml', bytes: Uint8List.fromList([1])),
        ZipEntry(name: 'res/zz.xml', bytes: Uint8List.fromList([2])),
      ]);
      final apk = File(p.join(root.path, 'shrunk.apk'))
        ..writeAsBytesSync(
          latin1.encode(
            latin1.decode(bytes).replaceAll('res/zz.xml', 'res/ab.xml'),
          ),
        );

      await verifyAndroidArtifact(makeContext(), apk.path);
    });

    test('accepts valid .aab and .apk and rejects empty, corrupt, or missing '
        'manifest archives', () async {
      final ctx = makeContext();

      final validAab = File(p.join(root.path, 'ok.aab'));
      _writeFakeAab(validAab);
      await verifyAndroidArtifact(ctx, validAab.path);

      final validApk = File(p.join(root.path, 'ok.apk'));
      _writeFakeApk(validApk);
      await verifyAndroidArtifact(ctx, validApk.path);

      // Empty file rejected.
      final emptyAab = File(p.join(root.path, 'empty.aab'))..createSync();
      await expectLater(
        verifyAndroidArtifact(ctx, emptyAab.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Non-ZIP garbage rejected.
      final garbage = File(p.join(root.path, 'bad.aab'))
        ..writeAsStringSync('not a zip');
      await expectLater(
        verifyAndroidArtifact(ctx, garbage.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Valid ZIP missing base/manifest/AndroidManifest.xml rejected for .aab.
      final wrongLayoutAab = File(p.join(root.path, 'wrong.aab'));
      _writeFakeApk(wrongLayoutAab);
      await expectLater(
        verifyAndroidArtifact(ctx, wrongLayoutAab.path),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having(
                (e) => e.message,
                'message',
                contains('base/manifest/AndroidManifest.xml'),
              ),
        ),
      );

      // Corrupt manifest CRC-32 rejected.
      final corruptBytes = Uint8List.fromList(validAab.readAsBytesSync());
      // Flip a bit in the local file header CRC field (offset 14).
      corruptBytes[14] ^= 0xff;
      final corruptAab = File(p.join(root.path, 'corrupt.aab'))
        ..writeAsBytesSync(corruptBytes);
      await expectLater(
        verifyAndroidArtifact(ctx, corruptAab.path),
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

  group('audit regressions', () {
    test('rejects leading-dash target before starting build', () async {
      await expectLater(
        buildAndroidBundle(
          makeContext(),
          AndroidApp(projectDir: root.path, packageName: 'com.example.app'),
          options: const FlutterBuildOptions(
            target: '-evil',
          ),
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

    test(
      'packNativeDebugSymbols streams multiple ABI .so files cleanly',
      () {
        final nativeLibs = Directory(p.join(root.path, 'libs'));
        final arm64 = File(p.join(nativeLibs.path, 'arm64-v8a', 'libapp.so'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(List<int>.generate(2048, (i) => i & 0xff));
        final v7a =
            File(p.join(nativeLibs.path, 'armeabi-v7a', 'libflutter.so'))
              ..createSync(recursive: true)
              ..writeAsBytesSync(utf8.encode('v7a-symbols'));
        final outZip = File(p.join(root.path, 'symbols.zip'));

        packNativeDebugSymbols(nativeLibs, outZip);
        final reader = ZipReader.fromFile(outZip);
        expect(
          reader.readEntry('arm64-v8a/libapp.so')!.bytes,
          arm64.readAsBytesSync(),
        );
        expect(
          reader.readEntry('armeabi-v7a/libflutter.so')!.bytes,
          v7a.readAsBytesSync(),
        );
      },
    );
  });
}
