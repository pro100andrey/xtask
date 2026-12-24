import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/android/artifact.dart';
import 'package:xtask_ship/src/android/build.dart';
import 'package:xtask_ship/src/android/config.dart';
import 'package:xtask_ship/src/common/errors.dart';
import 'package:xtask_ship/src/common/flutter_build.dart';
import 'package:xtask_ship/src/common/platform.dart';
import 'package:xtask_ship/src/common/secret.dart';
import 'package:xtask_ship/src/common/version.dart';
import 'package:xtask_ship/src/zip/model.dart';
import 'package:xtask_ship/src/zip/reader.dart';

import 'support/verb_context.dart';
import 'support/zip_writer.dart';

typedef _RunCall = ({
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
});

void _writeFakeAab(File file) {
  writeZipFile(file, [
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
  writeZipFile(file, [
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
  }) => testContext(
    root: root.path,
    args: args,
    env: env,
    logs: logs,
    which: locateWith == null ? null : (name) => locateWith(name),
    script: answerWith(
      startWith: startWith,
      collectWith: collectWith,
    ),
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

  group('asNamedOnDisk', () {
    // A disk that ignores case answers `existsSync` for any spelling, which
    // cannot be had on Linux: the lookup is held here on its own.
    File named(String name) => File(p.join(root.path, name));

    test('answers with the spelling the directory lists', () {
      named('app-prodfree-release.aab').writeAsStringSync('x');
      expect(
        p.basename(asNamedOnDisk(named('app-prodFree-release.aab')).path),
        'app-prodfree-release.aab',
      );
    });

    test('keeps the spelling asked for when the directory lists it', () {
      for (final name in ['app-release.aab', 'absent.aab']) {
        if (name != 'absent.aab') {
          named(name).writeAsStringSync('x');
        }
        expect(p.basename(asNamedOnDisk(named(name)).path), name);
      }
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
      final bytes = writeZipBytes([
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

  // What the APK and the bundle build share must happen in one order for both:
  // what is refused before the version is looked up, before a secret is read,
  // before the build runs.
  group('the steps of a build', () {
    /// Every tool lookup and every process of a build, in order.
    late List<String> events;
    late List<_RunCall> builds;

    /// Signing files, as the environment of the build named them.
    late List<String> scratchFiles;

    /// How often a signing file was locked down to its owner.
    late int locked;

    setUp(() {
      events = [];
      builds = [];
      scratchFiles = [];
      locked = 0;
      File(
        p.join(root.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: shop\nversion: 1.2.3+4\n');
    });

    void leaveArtifacts(List<String> argv) {
      final apks = p.join(root.path, 'build/app/outputs/flutter-apk');
      if (argv.contains('apk')) {
        for (final name in [
          if (argv.contains('--split-per-abi')) ...[
            'app-arm64-v8a-release.apk',
            'app-x86_64-release.apk',
          ] else
            'app-release.apk',
        ]) {
          _writeFakeApk(File(p.join(apks, name)));
        }
      } else {
        _writeFakeAab(
          File(
            p.join(
              root.path,
              'build/app/outputs/bundle/release/app-release.aab',
            ),
          ),
        );
      }
    }

    VerbContext tracing({
      List<String> args = const [],
      int gitExit = 0,
      int buildExit = 0,
      Set<String> missing = const {},
      bool Function()? isInterrupted,
    }) => testContext(
      root: root.path,
      args: args,
      logs: logs,
      isInterrupted: isInterrupted,
      which: (name) {
        events.add('locate $name');
        return missing.contains(name) ? null : name;
      },
      script: answerWith(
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
              if (argv.first == 'chmod') {
                locked++;
                return ExitCode.success;
              }
              events.add('run ${argv.first}');
              builds.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              final keystore = env?['ANDROID_KEYSTORE_PATH'];
              if (keystore != null) {
                final props = env?[androidKeyPropertiesPathEnvVar];
                scratchFiles.addAll([keystore, ?props]);
                expect(scratchFiles.every((f) => File(f).existsSync()), isTrue);
              }
              if (buildExit == 0) {
                leaveArtifacts(argv);
              }
              return buildExit;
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
              final step = switch (argv.first) {
                'git' when argv.contains('ls-files') => 'read secret file',
                'git' => 'version',
                'keytool' => 'keytool',
                _ => '${argv.first} ${p.basename(argv.last)}',
              };
              if (events.lastOrNull != step) {
                events.add(step);
              }
              return (
                exitCode: switch (argv.first) {
                  'git' when argv.contains('ls-files') => 1,
                  'git' => gitExit,
                  _ => 0,
                },
                stdout: switch (argv.first) {
                  'jarsigner' => 'jar verified.\n',
                  'git' when argv.contains('--is-shallow-repository') =>
                    'false',
                  'git' => '42',
                  _ => '',
                },
                stderr: '',
              );
            },
      ),
    );

    AndroidKeystoreConfig signing({
      bool properties = false,
      SecretSource storePassword = const InlineSecret('store-secret'),
      String storePathEnv = AndroidKeystoreConfig.defaultStorePathEnv,
    }) => AndroidKeystoreConfig(
      keystore: const InlineSecret('ks'),
      storePassword: storePassword,
      keyAlias: const InlineSecret('upload'),
      keyPassword: const InlineSecret('key-secret'),
      storePathEnv: storePathEnv,
      writeScratchKeyProperties: properties,
    );

    AndroidApp app({
      AndroidKeystoreConfig? keystore,
      String packageName = 'com.example.shop',
      String projectDir = '.',
      String? flavor,
    }) => AndroidApp(
      packageName: packageName,
      projectDir: projectDir,
      keystore: keystore,
      flavor: flavor,
    );

    Future<AndroidBuildResult> build(
      String kind,
      VerbContext context,
      AndroidApp app, {
      AppVersion? version,
      BuildNumberSource? buildNumber,
      FlutterBuildOptions options = const FlutterBuildOptions(),
      bool splitPerAbi = false,
      bool useGradle = false,
      bool verifySignature = false,
    }) => kind == 'apk'
        ? buildAndroidApk(
            context,
            app,
            version: version,
            buildNumber: buildNumber,
            options: options,
            splitPerAbi: splitPerAbi,
            verifySignature: verifySignature,
            host: ShipHost.fake(isLinux: true),
          )
        : buildAndroidBundle(
            context,
            app,
            version: version,
            buildNumber: buildNumber,
            options: options,
            useGradle: useGradle,
            verifySignature: verifySignature,
            host: ShipHost.fake(isLinux: true),
          );

    Matcher refusal(String message, [int exitCode = ExitCode.invalidFile]) =>
        throwsA(
          isA<ShipException>()
              .having((e) => e.message, 'message', contains(message))
              .having((e) => e.exitCode, 'exitCode', exitCode),
        );

    /// The environment of the build, exactly; `scratchFiles` holds the paths.
    Map<String, String> signingEnv({required bool properties}) => {
      'ANDROID_KEYSTORE_PATH': scratchFiles.first,
      'ANDROID_KEYSTORE_PASSWORD': 'store-secret',
      'ANDROID_KEY_ALIAS': 'upload',
      'ANDROID_KEY_PASSWORD': 'key-secret',
      if (properties) ...{
        'ANDROID_KEY_PROPERTIES_PATH': scratchFiles[1],
        'ORG_GRADLE_PROJECT_keyPropertiesPath': scratchFiles[1],
      },
    };

    for (final (kind, target, extension) in const [
      ('apk', 'apk', 'apk'),
      ('aab', 'appbundle', 'aab'),
    ]) {
      test('of the $kind: version, tool, secrets, keytool, build, '
          'signature', () async {
        File(p.join(root.path, 'password')).writeAsStringSync('store-secret');
        final result = await build(
          kind,
          tracing(),
          app(
            keystore: signing(
              properties: true,
              storePassword: const FileSecret('password'),
            ),
          ),
          buildNumber: const GitCommitCountBuildNumber(),
          splitPerAbi: kind == 'apk',
          verifySignature: true,
        );

        expect(events, [
          'version',
          'locate flutter',
          'read secret file',
          'locate keytool',
          'keytool',
          'run flutter',
          if (kind == 'apk') ...[
            'locate apksigner',
            'apksigner app-arm64-v8a-release.apk',
            'locate apksigner',
            'apksigner app-x86_64-release.apk',
          ] else ...[
            'locate jarsigner',
            'jarsigner app-release.aab',
          ],
        ]);
        expect(builds.single.argv, [
          'flutter',
          'build',
          target,
          '--release',
          if (kind == 'apk') '--split-per-abi',
          '--build-name=1.2.3',
          '--build-number=42',
        ]);
        expect(builds.single.workingDirectory, root.path);
        expect(builds.single.env, signingEnv(properties: true));
        expect(result.version.toString(), '1.2.3+42');
        expect(result.verified, isTrue);
        expect(scratchFiles.where((f) => File(f).existsSync()), isEmpty);
      });

      test('of the $kind: the environment of the build is the signing '
          'session, and none without a keystore', () async {
        await build(kind, tracing(), app(keystore: signing()));
        expect(builds.single.env, signingEnv(properties: false));

        builds.clear();
        await build(kind, tracing(), app());
        expect(builds.single.env, isNull);
      });

      test('a failed $kind build leaves no signing file', () async {
        await expectLater(
          build(
            kind,
            tracing(buildExit: 7),
            app(keystore: signing(properties: true)),
          ),
          refusal(
            'Android build failed (`flutter` exited with 7)',
            ExitCode.taskFailed,
          ),
        );
        expect(scratchFiles, hasLength(2));
        expect(scratchFiles.where((f) => File(f).existsSync()), isEmpty);
        await expectLater(
          build(kind, tracing(buildExit: ExitCode.missingTool), app()),
          refusal('`flutter` was not found on PATH', ExitCode.missingTool),
        );
      });

      test('an $kind that is no archive is refused before its signature is '
          'checked, unless the check is off', () async {
        File(p.join(root.path, 'broken.$extension')).writeAsStringSync('no');
        Future<AndroidBuildResult> broken({required bool verifyArtifact}) =>
            kind == 'apk'
            ? buildAndroidApk(
                tracing(),
                app(),
                verifyArtifact: verifyArtifact,
                verifySignature: true,
                outputPath: 'broken.apk',
                host: ShipHost.fake(isLinux: true),
              )
            : buildAndroidBundle(
                tracing(),
                app(),
                verifyArtifact: verifyArtifact,
                verifySignature: true,
                outputPath: 'broken.aab',
                host: ShipHost.fake(isLinux: true),
              );

        await expectLater(
          broken(verifyArtifact: true),
          refusal('is not a valid ZIP archive'),
        );
        expect(events, ['locate flutter', 'run flutter']);

        expect((await broken(verifyArtifact: false)).verified, isFalse);
        expect(events.last, endsWith('broken.$extension'));
      });

      test('what the $kind build refuses first', () async {
        const both = AppVersion(versionName: '1.0.0', buildNumber: 1);
        const bad = FlutterBuildOptions(obfuscate: true);
        const number = GitCommitCountBuildNumber();
        final label = kind == 'apk' ? 'APK' : 'bundle';
        const noFlutter =
            'required tool `flutter` not found on PATH — install the Flutter '
            'SDK and add it to PATH';

        await expectLater(
          build(
            kind,
            tracing(isInterrupted: () => true),
            app(),
            version: both,
            buildNumber: number,
          ),
          throwsArgumentError,
        );
        await expectLater(
          build(
            kind,
            tracing(isInterrupted: () => true),
            app(packageName: 'bad'),
          ),
          refusal(
            'interrupted before Android $label build',
            ExitCode.taskFailed,
          ),
        );
        await expectLater(
          build(
            kind,
            tracing(),
            app(packageName: 'bad', flavor: 'prod-free'),
            options: bad,
          ),
          refusal('invalid Android packageName'),
        );
        await expectLater(
          build(kind, tracing(), app(flavor: 'prod-free'), options: bad),
          refusal('splitDebugInfo'),
        );
        await expectLater(
          build(
            kind,
            tracing(),
            app(flavor: 'prod-free', projectDir: 'nowhere'),
          ),
          refusal('invalid Android flavor'),
        );
        await expectLater(
          build(
            kind,
            tracing(),
            app(projectDir: 'nowhere'),
            buildNumber: number,
          ),
          refusal('project directory `nowhere` does not exist'),
        );
        expect(events, isEmpty);

        await expectLater(
          build(
            kind,
            tracing(gitExit: 1, missing: {'flutter'}),
            app(),
            buildNumber: number,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.message,
              'message',
              contains('git rev-'),
            ),
          ),
        );
        await expectLater(
          build(
            kind,
            tracing(missing: {'flutter'}),
            app(),
            version: const AppVersion(versionName: '-1', buildNumber: 1),
          ),
          refusal('invalid Android versionName'),
        );
        events.clear();
        await expectLater(
          build(
            kind,
            tracing(missing: {'flutter'}),
            app(keystore: signing(storePathEnv: '1BAD')),
          ),
          refusal(noFlutter, ExitCode.missingTool),
        );
        expect(events, ['locate flutter']);
        expect(builds, isEmpty);
      });

      test('the $kind verb answers in its own words', () async {
        final name = kind == 'apk' ? 'androidBuildApk' : 'androidBuildBundle';
        Verb verb() => kind == 'apk'
            ? androidBuildApk(app(), host: ShipHost.fake(isLinux: true))
            : androidBuildBundle(app(), host: ShipHost.fake(isLinux: true));

        expect(
          await verb()(tracing(args: const ['extra'])),
          ExitCode.invalidFile,
        );
        expect(await verb()(tracing()), ExitCode.success);
        final artifact = p.joinAll([
          root.path,
          ...p.url.split(
            kind == 'apk'
                ? 'build/app/outputs/flutter-apk/app-release.apk'
                : 'build/app/outputs/bundle/release/app-release.aab',
          ),
        ]);
        final noArguments =
            '$name takes no positional CLI arguments; configure options in '
            'xtask.dart';
        expect(logs, [
          noArguments,
          if (kind == 'apk')
            'built Android APK(s): $artifact'
          else
            'built Android App Bundle: $artifact',
        ]);
      });

      test('the $kind verb passes on the build number and both ways to '
          'verify less', () async {
        File(p.join(root.path, 'custom.$extension')).writeAsStringSync('no');
        final verb = kind == 'apk'
            ? androidBuildApk(
                app(),
                buildNumber: const GitCommitCountBuildNumber(),
                verifyArtifact: false,
                verifySignature: true,
                fallbackToJarsigner: true,
                outputPath: 'custom.apk',
                host: ShipHost.fake(isLinux: true),
              )
            : androidBuildBundle(
                app(),
                buildNumber: const GitCommitCountBuildNumber(),
                verifyArtifact: false,
                verifySignature: true,
                fallbackToJarsigner: true,
                outputPath: 'custom.aab',
                host: ShipHost.fake(isLinux: true),
              );

        expect(await verb(tracing(missing: {'apksigner'})), ExitCode.success);
        expect(builds.single.argv, contains('--build-number=42'));
        expect(events.last, 'jarsigner custom.$extension');
      });

      test('the $kind verb passes every option on', () async {
        final out = File(p.join(root.path, 'custom.$extension'));
        kind == 'apk' ? _writeFakeApk(out) : _writeFakeAab(out);
        const version = AppVersion(versionName: '9.0.0', buildNumber: 9);
        const options = FlutterBuildOptions(extraArgs: ['--no-pub']);
        final verb = kind == 'apk'
            ? androidBuildApk(
                app(keystore: signing()),
                version: version,
                options: options,
                splitPerAbi: true,
                verifyKeystore: false,
                verifySignature: true,
                outputPath: 'custom.apk',
                host: ShipHost.fake(isWindows: true),
              )
            : androidBuildBundle(
                app(keystore: signing()),
                version: version,
                options: options,
                verifyKeystore: false,
                verifySignature: true,
                outputPath: 'custom.aab',
                host: ShipHost.fake(isWindows: true),
              );

        expect(await verb(tracing()), ExitCode.success);
        expect(locked, 0);
        expect(events.where((e) => e == 'keytool'), isEmpty);
        expect(events.last, endsWith('custom.$extension'));
        expect(builds.single.argv, [
          'flutter',
          'build',
          target,
          '--release',
          if (kind == 'apk') '--split-per-abi',
          '--build-name=9.0.0',
          '--build-number=9',
          '--no-pub',
        ]);
      });
    }

    test('a bundle built with Gradle: wrapper, keytool, bundleRelease, with '
        'the signing session as its environment', () async {
      final android = Directory(p.join(root.path, 'android'))..createSync();
      File(p.join(android.path, 'gradlew')).writeAsStringSync('#!/bin/sh');

      await build(
        'aab',
        tracing(),
        app(keystore: signing(properties: true)),
        useGradle: true,
      );

      expect(events, [
        'locate ./gradlew',
        'locate keytool',
        'keytool',
        'run ./gradlew',
      ]);
      expect(builds.single.argv, [
        './gradlew',
        'bundleRelease',
        '-PkeyPropertiesPath=${scratchFiles[1]}',
      ]);
      expect(builds.single.workingDirectory, android.path);
      expect(builds.single.env, signingEnv(properties: true));

      await expectLater(
        build('aab', tracing(missing: {'./gradlew'}), app(), useGradle: true),
        refusal(
          'ensure the Gradle wrapper exists in `${android.path}`',
          ExitCode.missingTool,
        ),
      );
    });

    test('a Gradle bundle refuses the version, then the Flutter options, '
        'then the flavor', () async {
      await expectLater(
        build(
          'aab',
          tracing(),
          app(flavor: 'prod-free'),
          useGradle: true,
          version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
          options: const FlutterBuildOptions(obfuscate: true),
        ),
        refusal('local.properties'),
      );
      await expectLater(
        build(
          'aab',
          tracing(),
          app(flavor: 'prod-free'),
          useGradle: true,
          options: const FlutterBuildOptions(obfuscate: true),
        ),
        refusal('apply only to `flutter build`'),
      );
      expect(events, isEmpty);
    });
  });
}
