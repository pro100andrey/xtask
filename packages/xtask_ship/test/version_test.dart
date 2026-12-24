import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/common/errors.dart';
import 'package:xtask_ship/src/common/platform.dart';
import 'package:xtask_ship/src/common/version.dart';

import 'support/verb_context.dart';

void main() {
  late Directory root;
  late List<String> logs;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_version_');
    logs = [];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    Map<String, String> env = const {},
    Future<Captured> Function(
      List<String> argv, {
      String? workingDirectory,
      Duration? timeout,
    })?
    collect,
    bool Function()? isInterrupted,
  }) => testContext(
    root: root.path,
    env: env,
    logs: logs,
    isInterrupted: isInterrupted,
    script: collect == null
        ? null
        : (call) => collect(
            call.argv,
            workingDirectory: call.workingDirectory,
            timeout: call.timeout,
          ),
  );

  void writePubspec(String version, {String dir = '.'}) {
    final target = dir == '.' ? root.path : p.join(root.path, dir);
    File(p.join(target, 'pubspec.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('name: demo_app\nversion: $version\n');
  }

  group('AppVersion.parse & platform formatters', () {
    test('parses version with and without build number', () {
      final full = AppVersion.parse('1.2.3+45');
      expect(full.versionName, '1.2.3');
      expect(full.buildNumber, 45);
      expect('$full', '1.2.3+45');

      final noBuild = AppVersion.parse('2.0.1');
      expect(noBuild, const AppVersion(versionName: '2.0.1', buildNumber: 1));

      final customDefault = AppVersion.parse('2.0.1', defaultBuildNumber: 7);
      expect(customDefault.buildNumber, 7);

      final prerelease = AppVersion.parse('1.4.0-rc.2+99');
      expect(prerelease.versionName, '1.4.0-rc.2');
      expect(prerelease.buildNumber, 99);
      expect(prerelease.iosShortVersion, '1.4.0');
      expect(prerelease.iosBundleVersion, '99');
      expect(prerelease.androidVersionName, '1.4.0-rc.2');
      expect(prerelease.androidVersionCode, 99);
    });

    test('rejects invalid pubspec versions including hex build metadata', () {
      expect(() => AppVersion.parse(''), throwsFormatException);
      expect(() => AppVersion.parse('not-a-version'), throwsFormatException);
      expect(() => AppVersion.parse('1.2.3+abc'), throwsFormatException);
      expect(() => AppVersion.parse('1.2.3+0x10'), throwsFormatException);
      expect(() => AppVersion.parse('1.2.3+-5'), throwsFormatException);
      expect(() => AppVersion.parse('1.2.3+1.2'), throwsFormatException);
      expect(
        () => AppVersion.parse('1.2.3', defaultBuildNumber: -1),
        throwsArgumentError,
      );
    });

    test(
      'formats MSIX store and sideload versions with 0..65535 validation',
      () {
        const v = AppVersion(versionName: '1.2.3', buildNumber: 45);
        expect(v.iosShortVersion, '1.2.3');
        expect(v.iosBundleVersion, '45');
        expect(v.androidVersionName, '1.2.3');
        expect(v.androidVersionCode, 45);
        expect(v.msixStoreVersion, '1.2.3.0');
        expect(v.msixSideloadVersion, '1.2.3.45');

        const maxStore = AppVersion(
          versionName: '65535.65535.65535',
          buildNumber: 65535,
        );
        expect(maxStore.msixStoreVersion, '65535.65535.65535.0');
        expect(maxStore.msixSideloadVersion, '65535.65535.65535.65535');

        const highBuild = AppVersion(versionName: '1.2.3', buildNumber: 70000);
        expect(
          highBuild.msixStoreVersion,
          '1.2.3.0',
          reason: 'Store version ignores buildNumber and enforces 4th=0',
        );
        expect(() => highBuild.msixSideloadVersion, throwsFormatException);

        for (final bad in ['65536.0.0', '0.65536.0', '0.0.65536']) {
          final invalid = AppVersion(versionName: bad, buildNumber: 1);
          expect(() => invalid.msixStoreVersion, throwsFormatException);
          expect(() => invalid.msixSideloadVersion, throwsFormatException);
        }
      },
    );

    test('validates iOS bundle version and Android versionCode ranges', () {
      const zero = AppVersion(versionName: '1.0.0', buildNumber: 0);
      expect(() => zero.iosBundleVersion, throwsFormatException);
      expect(() => zero.androidVersionCode, throwsFormatException);
      expect(zero.msixSideloadVersion, '1.0.0.0');

      const maxAndroid = AppVersion(
        versionName: '1.0.0',
        buildNumber: androidMaxVersionCode,
      );
      expect(maxAndroid.androidVersionCode, androidMaxVersionCode);

      const overAndroid = AppVersion(
        versionName: '1.0.0',
        buildNumber: androidMaxVersionCode + 1,
      );
      expect(() => overAndroid.androidVersionCode, throwsFormatException);
    });
  });

  group('AppVersion.fromPubspec & resolveAppVersion', () {
    test('reads pubspec from root and subdirectories', () {
      writePubspec('3.1.4+159');
      writePubspec('0.9.0', dir: 'apps/mobile');

      final ctx = makeContext();
      expect(
        AppVersion.fromPubspec(ctx),
        const AppVersion(versionName: '3.1.4', buildNumber: 159),
      );
      expect(
        AppVersion.fromPubspec(ctx, directory: 'apps/mobile'),
        const AppVersion(versionName: '0.9.0', buildNumber: 1),
      );
    });

    test('refuses missing pubspec, missing version, or root escape', () {
      final ctx = makeContext();
      expect(
        () => AppVersion.fromPubspec(ctx),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
      expect(
        () => AppVersion.fromPubspec(ctx, directory: '../outside'),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
      expect(
        () => AppVersion.fromPubspec(ctx),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      if (!Platform.isWindows) {
        final outside = Directory.systemTemp.createTempSync(
          'xtask_version_out_',
        );
        addTearDown(() => outside.deleteSync(recursive: true));
        final extPubspec = File(p.join(outside.path, 'pubspec.yaml'))
          ..writeAsStringSync('name: ext\nversion: 9.9.9+1\n');

        File(p.join(root.path, 'pubspec.yaml')).deleteSync();
        Link(p.join(root.path, 'pubspec.yaml')).createSync(extPubspec.path);
        expect(
          () => AppVersion.fromPubspec(ctx),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );

        final sub = Directory(p.join(root.path, 'apps', 'mobile'))
          ..createSync(recursive: true);
        Link(p.join(sub.path, 'pubspec.yaml')).createSync(extPubspec.path);
        expect(
          () => AppVersion.fromPubspec(ctx, directory: 'apps/mobile'),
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

    test('resolves EnvBuildNumber and FixedBuildNumber', () async {
      writePubspec('1.5.0+hotfix');
      final ctx = makeContext(env: {'github_run_number': '42'});

      final fromEnv = await resolveAppVersion(
        ctx,
        buildNumber: const EnvBuildNumber('GITHUB_RUN_NUMBER', offset: 100),
        host: ShipHost.fake(isWindows: true),
      );
      expect(fromEnv, const AppVersion(versionName: '1.5.0', buildNumber: 142));

      final fromFixed = await resolveAppVersion(
        ctx,
        buildNumber: const FixedBuildNumber(999),
      );
      expect(
        fromFixed,
        const AppVersion(versionName: '1.5.0', buildNumber: 999),
      );

      await expectLater(
        resolveAppVersion(
          ctx,
          buildNumber: const EnvBuildNumber('MISSING_VAR'),
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'message', contains('MISSING_VAR')),
        ),
      );

      await expectLater(
        resolveAppVersion(
          makeContext(env: {'HEX_BUILD': '0x10'}),
          buildNumber: const EnvBuildNumber('HEX_BUILD'),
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

    test('preserves ExitCode.missingTool when git is missing', () async {
      writePubspec('1.0.0');
      final missingGitCtx = makeContext(
        collect: (_, {workingDirectory, timeout}) async => (
          exitCode: ExitCode.missingTool,
          stdout: '',
          stderr: 'git not found',
        ),
      );
      await expectLater(
        resolveAppVersion(
          missingGitCtx,
          buildNumber: const GitCommitCountBuildNumber(),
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
      'resolves GitCommitCountBuildNumber against a real git repo',
      () async {
        void git(List<String> args) {
          final r = Process.runSync('git', args, workingDirectory: root.path);
          if (r.exitCode != 0) {
            fail('git ${args.join(' ')}: ${r.stderr}');
          }
        }

        git(['init', '-q']);
        git(['config', 'user.name', 't']);
        git(['config', 'user.email', 't@t']);
        writePubspec('2.1.0');
        git(['add', 'pubspec.yaml']);
        git(['commit', '-q', '-m', 'c1']);
        File(p.join(root.path, 'a.txt')).writeAsStringSync('a');
        git(['add', 'a.txt']);
        git(['commit', '-q', '-m', 'c2']);
        File(p.join(root.path, 'b.txt')).writeAsStringSync('b');
        git(['add', 'b.txt']);
        git(['commit', '-q', '-m', 'c3']);

        final ctx = makeContext(
          collect: (argv, {workingDirectory, timeout}) async {
            final r = await Process.run(
              argv.first,
              argv.skip(1).toList(),
              workingDirectory: workingDirectory ?? root.path,
              stdoutEncoding: utf8,
              stderrEncoding: utf8,
            );
            return (
              exitCode: r.exitCode,
              stdout: r.stdout as String,
              stderr: r.stderr as String,
            );
          },
        );

        final resolved = await resolveAppVersion(
          ctx,
          buildNumber: const GitCommitCountBuildNumber(offset: 10),
        );
        expect(
          resolved,
          const AppVersion(versionName: '2.1.0', buildNumber: 13),
        );

        await expectLater(
          resolveAppVersion(
            ctx,
            buildNumber: const GitCommitCountBuildNumber(ref: '--all'),
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
      },
    );
  });
}
