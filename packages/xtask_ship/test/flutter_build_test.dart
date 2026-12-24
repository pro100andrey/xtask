import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/android_build.dart';
import 'package:xtask_ship/src/android_config.dart';
import 'package:xtask_ship/src/apple_build.dart';
import 'package:xtask_ship/src/apple_config.dart';
import 'package:xtask_ship/src/flutter_build.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/version.dart';
import 'package:xtask_ship/src/windows_build.dart';
import 'package:xtask_ship/src/windows_config.dart';

const _version = AppVersion(versionName: '1.2.3', buildNumber: 45);

const _android = AndroidApp(packageName: 'com.example.app');
const _ios = AppleApp(
  bundleId: 'com.example.app',
  teamId: 'TEAM123456',
  platform: ApplePlatform.ios,
);
const _macos = AppleApp(
  bundleId: 'com.example.app',
  teamId: 'TEAM123456',
  platform: ApplePlatform.macos,
);
const _msix = MsixConfig(
  identityName: 'Acme.App',
  publisher: 'CN=Acme',
  displayName: 'App',
  publisherDisplayName: 'Acme',
  executable: 'app.exe',
);

final _mac = ShipHost.fake(isMacOS: true);
final _windows = ShipHost.fake(isWindows: true);

void main() {
  late Directory root;

  /// Every program a run started or looked for.
  late List<List<String>> started;
  late List<String> looked;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_flutter_build_');
    started = [];
    looked = [];
  });

  tearDown(() => root.deleteSync(recursive: true));

  VerbContext context() => VerbContext(
    args: const [],
    env: const {},
    root: root.path,
    workingDirectory: root.path,
    log: (_) {},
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
          started.add(argv);
          // The build's own exit code is what ends each run here: nothing
          // past the argv is under test.
          return ExitCode.taskFailed;
        },
    locateWith:
        (
          name, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
        }) {
          looked.add(name);
          return '/tools/$name';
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
          started.add(argv);
          return (exitCode: ExitCode.success, stdout: '1', stderr: '');
        },
  );

  Future<int> code(Future<Object?> Function() run) async {
    try {
      final result = await run();
      return result is int ? result : ExitCode.success;
    } on ShipException catch (error) {
      return error.exitCode;
    }
  }

  /// Each platform's build, as far as the first program it starts.
  final platforms = <String, Future<int> Function(FlutterBuildOptions)>{
    'android': (options) => code(
      () => buildAndroidBundle(
        context(),
        _android,
        version: _version,
        options: options,
        host: _mac,
      ),
    ),
    'apple': (options) => code(
      () => buildIosIpa(
        context(),
        _ios,
        version: _version,
        options: options,
        host: _mac,
      ),
    ),
    'windows': (options) => code(
      () => buildWindowsMsix(
        context(),
        config: _msix,
        outputPath: 'out.msix',
        version: _version,
        options: options,
        host: _windows,
        kitsRoot: root,
      ),
    ),
  };

  /// The arguments of the one `flutter` run after `--release` and whatever a
  /// platform puts in front of the shared ones.
  List<String> sharedArgs(String platform) {
    final argv = started.single;
    return argv.sublist(argv.indexOf('--build-name=1.2.3'));
  }

  const shared = ['--build-name=1.2.3', '--build-number=45'];
  final table = <String, (FlutterBuildOptions, List<String>)>{
    'nothing asked': (const FlutterBuildOptions(), shared),
    'every option': (
      const FlutterBuildOptions(
        obfuscate: true,
        splitDebugInfo: ' build/symbols ',
        dartDefines: {'B': 'two words', 'A': ''},
        dartDefineFromFile: ['config/base.json', 'config/prod.json '],
        target: 'lib/main_prod.dart',
        flavor: 'prod',
        extraArgs: ['--no-pub', '--dart-define=A=again'],
      ),
      [
        ...shared,
        '--flavor',
        'prod',
        '--obfuscate',
        '--split-debug-info=build/symbols',
        '--dart-define=A=',
        '--dart-define=B=two words',
        '--dart-define-from-file=config/base.json',
        '--dart-define-from-file=config/prod.json',
        '--target',
        'lib/main_prod.dart',
        '--no-pub',
        '--dart-define=A=again',
      ],
    ),
  };

  group('one argv for every platform', () {
    for (final MapEntry(key: platform, value: build) in platforms.entries) {
      for (final MapEntry(key: name, value: (options, args)) in table.entries) {
        test('$platform: $name', () async {
          expect(await build(options), ExitCode.taskFailed);
          expect(sharedArgs(platform), args);
        });
      }
    }
  });

  final refusals = <String, FlutterBuildOptions>{
    'obfuscate without splitDebugInfo': const FlutterBuildOptions(
      obfuscate: true,
    ),
    'blank splitDebugInfo': const FlutterBuildOptions(splitDebugInfo: ' '),
    'NUL in splitDebugInfo': const FlutterBuildOptions(splitDebugInfo: 'a\x00'),
    'empty define key': const FlutterBuildOptions(dartDefines: {' ': 'a'}),
    '= in a define key': const FlutterBuildOptions(dartDefines: {'A=B': 'a'}),
    'CR in a define key': const FlutterBuildOptions(dartDefines: {'A\r': 'a'}),
    'newline in a define value': const FlutterBuildOptions(
      dartDefines: {'A': 'a\nb'},
    ),
    'blank define file': const FlutterBuildOptions(dartDefineFromFile: [' ']),
    'newline after a define file': const FlutterBuildOptions(
      dartDefineFromFile: ['a.json\n'],
    ),
    'flag as target': const FlutterBuildOptions(target: '-x'),
    'blank target': const FlutterBuildOptions(target: ''),
    'empty flavor': const FlutterBuildOptions(flavor: ''),
    'padded flavor': const FlutterBuildOptions(flavor: ' prod'),
    'flag as flavor': const FlutterBuildOptions(flavor: '-x'),
    'path as flavor': const FlutterBuildOptions(flavor: '../x'),
    'separator in flavor': const FlutterBuildOptions(flavor: r'a\b'),
    'dot as flavor': const FlutterBuildOptions(flavor: '.'),
    'line break in flavor': const FlutterBuildOptions(flavor: 'a\nb'),
  };

  group('refused alike, before anything is looked for or started', () {
    for (final MapEntry(key: platform, value: build) in platforms.entries) {
      for (final MapEntry(key: name, value: options) in refusals.entries) {
        test('$platform: $name', () async {
          expect(await build(options), ExitCode.invalidFile);
          expect(started, isEmpty);
          expect(looked, isEmpty);
        });
      }
    }
  });

  group('a hyphenated flavor', () {
    const options = FlutterBuildOptions(flavor: 'prod-free');

    for (final platform in ['apple', 'windows']) {
      test('is built by $platform', () async {
        expect(await platforms[platform]!(options), ExitCode.taskFailed);
        expect(started.single, containsAllInOrder(['--flavor', 'prod-free']));
      });
    }

    test('is built by macOS', () async {
      expect(
        await code(
          () => buildMacosMasPkg(
            context(),
            _macos,
            outputPkgPath: 'o.pkg',
            installerIdentity: 'Installer: A',
            options: options,
            host: _mac,
          ),
        ),
        ExitCode.taskFailed,
      );
      expect(started.single, containsAllInOrder(['--flavor', 'prod-free']));
    });

    test('names the Xcode scheme of an xcodebuild build', () async {
      expect(
        await code(
          () => buildIosIpa(
            context(),
            _ios,
            options: options,
            buildMethod: const XcodebuildArchive(),
            host: _mac,
          ),
        ),
        ExitCode.taskFailed,
      );
      expect(started.single, containsAllInOrder(['--flavor', 'prod-free']));
    });

    for (final (name, build) in [
      (
        'bundle',
        (VerbContext context) => buildAndroidBundle(
          context,
          _android,
          buildNumber: const GitCommitCountBuildNumber(),
          options: options,
          host: _mac,
        ),
      ),
      (
        'APK',
        (VerbContext context) => buildAndroidApk(
          context,
          _android,
          buildNumber: const GitCommitCountBuildNumber(),
          options: options,
          host: _mac,
        ),
      ),
    ]) {
      test('is no Gradle name, so an Android $name is refused before anything '
          'is looked for or started', () async {
        File(
          p.join(root.path, 'pubspec.yaml'),
        ).writeAsStringSync('name: a\nversion: 1.0.0\n');
        expect(await code(() => build(context())), ExitCode.invalidFile);
        expect(started, isEmpty);
        expect(looked, isEmpty);
      });
    }
  });

  group('an Xcode scheme is held to the rule of a flavor:', () {
    for (final scheme in ['', ' Prod', 'Prod ', '-x', '../x', 'a\nb']) {
      test('refuses `${Uri.encodeComponent(scheme)}`', () async {
        final app = AppleApp(
          bundleId: 'com.example.app',
          teamId: 'TEAM123456',
          platform: ApplePlatform.ios,
          scheme: scheme,
        );
        expect(
          await code(
            () => buildIosIpa(
              context(),
              app,
              buildMethod: const XcodebuildArchive(),
              host: _mac,
            ),
          ),
          ExitCode.invalidFile,
        );
        expect(started, isEmpty);
      });
    }
  });

  test("the app's flavor stands where the options name none, and is held to "
      'the same rule', () async {
    AndroidApp app(String flavor) =>
        AndroidApp(packageName: 'com.example.app', flavor: flavor);
    Future<int> build(String appFlavor, {String? flavor}) => code(
      () => buildAndroidApk(
        context(),
        app(appFlavor),
        options: FlutterBuildOptions(flavor: flavor),
        host: _mac,
      ),
    );

    expect(await build('prod-free'), ExitCode.invalidFile);
    expect(started, isEmpty);
    await build('prod');
    expect(started.single, containsAllInOrder(['--flavor', 'prod']));
    started.clear();
    await build('prod', flavor: 'dev');
    expect(started.single, containsAllInOrder(['--flavor', 'dev']));
  });

  test('a build number is not looked up for refused options', () async {
    File(
      p.join(root.path, 'pubspec.yaml'),
    ).writeAsStringSync('name: a\nversion: 1.0.0\n');
    expect(
      await code(
        () => buildAndroidBundle(
          context(),
          _android,
          buildNumber: const GitCommitCountBuildNumber(),
          options: const FlutterBuildOptions(target: '-x'),
          host: _mac,
        ),
      ),
      ExitCode.invalidFile,
    );
    expect(started, isEmpty);
  });

  test('skipBuild does not let bad options through', () async {
    Directory(p.join(root.path, 'A.app')).createSync();
    expect(
      await code(
        () => buildMacosArchive(
          context(),
          _macos,
          outputPath: 'o.dmg',
          options: const FlutterBuildOptions(dartDefines: {'a=b': '1'}),
          host: _mac,
          sign: const MacosSignOptions(
            appBundlePath: 'A.app',
            skipBuild: true,
            signingIdentity: 'Developer ID Application: A',
          ),
        ),
      ),
      ExitCode.invalidFile,
    );
    expect(started, isEmpty);
  });

  test('a path with a line break is refused before the build', () async {
    expect(
      await code(
        () => buildMacosMasPkg(
          context(),
          _macos,
          outputPkgPath: 'o\nx.pkg',
          installerIdentity: 'Installer: A',
          host: _mac,
        ),
      ),
      ExitCode.invalidFile,
    );
    expect(started, isEmpty);
  });

  group('Windows', () {
    Future<int> msix(
      FlutterBuildOptions options, {
      MsixPackagingTool tool = MsixPackagingTool.makeAppx,
    }) => code(
      () => buildWindowsMsix(
        context(),
        config: _msix,
        outputPath: 'out.msix',
        version: _version,
        options: options,
        packagingTool: tool,
        runFlutterBuild: false,
        host: _windows,
      ),
    );

    test('packs the build directory of the flavor', () async {
      final messages = <String>[];
      try {
        await buildWindowsMsix(
          context(),
          config: _msix,
          outputPath: 'out.msix',
          version: _version,
          options: const FlutterBuildOptions(flavor: 'prod'),
          runFlutterBuild: false,
          host: _windows,
        );
      } on ShipException catch (error) {
        messages.add(error.message);
      }
      expect(
        messages.single,
        contains(p.join('windows', 'x64', 'prod', 'runner', 'Release')),
      );
    });

    test('dart msix cannot pack a flavored build', () async {
      expect(
        await msix(
          const FlutterBuildOptions(flavor: 'prod'),
          tool: MsixPackagingTool.dartMsix,
        ),
        ExitCode.invalidFile,
      );
      expect(started, isEmpty);
    });
  });
}
