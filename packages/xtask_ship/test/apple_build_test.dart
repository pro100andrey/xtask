import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/apple_build.dart';
import 'package:xtask_ship/src/apple_config.dart';
import 'package:xtask_ship/src/asc_auth.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/version.dart';
import 'package:xtask_ship/src/zip.dart';

typedef _RecordedCmd = ({
  String kind,
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
  Duration? timeout,
});

String _infoPlistXml({
  String bundleId = 'com.example.app',
  String shortVersion = '1.2.3',
  String bundleVersion = '42',
}) =>
    '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>$bundleId</string>
  <key>CFBundleShortVersionString</key>
  <string>$shortVersion</string>
  <key>CFBundleVersion</key>
  <string>$bundleVersion</string>
</dict>
</plist>
''';

void _writeFakeIpa(
  File file, {
  String appName = 'Runner.app',
  Uint8List? infoPlistBytes,
  bool includeProfile = true,
  bool includeInfoPlist = true,
}) {
  final entries = <ZipEntry>[
    if (includeInfoPlist)
      ZipEntry(
        name: 'Payload/$appName/Info.plist',
        bytes:
            infoPlistBytes ?? Uint8List.fromList(utf8.encode(_infoPlistXml())),
      ),
    if (includeProfile)
      ZipEntry(
        name: 'Payload/$appName/embedded.mobileprovision',
        bytes: Uint8List.fromList(utf8.encode('FAKE-PROFILE')),
      ),
  ];
  ZipWriter.writeFile(file, entries);
}

void main() {
  late Directory tempRoot;
  late Directory fakeHome;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('xtask_apple_build_test_');
    fakeHome = Directory(p.join(tempRoot.path, 'home'))..createSync();
  });

  tearDown(() {
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    Map<String, String> env = const {},
    List<String>? logs,
    List<_RecordedCmd>? commands,
    Future<int> Function(List<String> argv, {String? workingDirectory})? onRun,
    Future<Captured> Function(
      List<String> argv, {
      String? workingDirectory,
      Duration? timeout,
      String? stdin,
    })?
    onCapture,
    bool Function()? isInterrupted,
  }) => VerbContext(
    args: const [],
    env: env,
    root: tempRoot.path,
    workingDirectory: tempRoot.path,
    log: (logs ?? <String>[]).add,
    isInterrupted: isInterrupted,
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
          commands?.add((
            kind: 'run',
            argv: List<String>.from(argv),
            workingDirectory: workingDirectory,
            env: env,
            timeout: timeout,
          ));
          if (onRun != null) {
            return onRun(argv, workingDirectory: workingDirectory);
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
          commands?.add((
            kind: 'capture',
            argv: List<String>.from(argv),
            workingDirectory: workingDirectory,
            env: env,
            timeout: timeout,
          ));
          if (onCapture != null) {
            return onCapture(
              argv,
              workingDirectory: workingDirectory,
              timeout: timeout,
              stdin: stdin,
            );
          }
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
    relayWith:
        (
          argv, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
          timeout,
          stdin,
        }) async => (exitCode: ExitCode.success, stdout: '', stderr: ''),
    locateWith:
        (
          name, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
        }) => '/usr/bin/$name',
  );

  group('buildIosIpa & appleBuildIpa', () {
    test('refuses off macOS and refuses macOS AppleApp', () async {
      final logs = <String>[];
      final ctx = makeContext(logs: logs);
      const iosApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
      );

      expect(
        await buildIosIpa(ctx, iosApp, host: ShipHost.fake(isLinux: true)),
        ExitCode.taskFailed,
      );

      const macApp = AppleApp(
        bundleId: 'com.example.mac',
        teamId: 'TEAM123456',
        platform: ApplePlatform.macos,
      );
      expect(
        await buildIosIpa(ctx, macApp, host: ShipHost.fake(isMacOS: true)),
        ExitCode.invalidFile,
      );
    });

    test('runs flutter build ipa inside withAppleSigning with generated '
        'ExportOptions.plist and full build flags', () async {
      final commands = <_RecordedCmd>[];
      String? capturedPlistXml;
      final ctx = makeContext(
        commands: commands,
        onRun: (argv, {workingDirectory}) async {
          if (argv.first == 'flutter') {
            final plistArg = argv.firstWhere(
              (a) => a.startsWith('--export-options-plist='),
            );
            final plistPath = plistArg.substring(
              '--export-options-plist='.length,
            );
            capturedPlistXml = File(plistPath).readAsStringSync();
          }
          return ExitCode.success;
        },
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          if (argv[0] == 'security' && argv[1] == 'cms') {
            return (exitCode: 0, stdout: '<plist/>', stderr: '');
          }
          if (argv[0] == 'plutil') {
            return (
              exitCode: 0,
              stdout: jsonEncode({
                'UUID': 'AAAA-BBBB',
                'Name': 'AppStore Profile',
                'TeamIdentifier': ['TEAM123456'],
                'ExpirationDate': '2029-01-01T00:00:00Z',
                'Entitlements': {
                  'application-identifier': 'TEAM123456.com.example.app',
                },
              }),
              stderr: '',
            );
          }
          if (argv[0] == 'security' &&
              argv[1] == 'list-keychains' &&
              !argv.contains('-s')) {
            return (
              exitCode: 0,
              stdout: '    "/Users/ci/Library/Keychains/login.keychain-db"\n',
              stderr: '',
            );
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );

      const app = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        signing: AppleSigningConfig(
          certificateP12: InlineSecret('p12'),
          certificatePassword: InlineSecret('secret-pw'),
          provisioningProfiles: [InlineSecret('profile')],
          signingIdentity: 'Apple Distribution',
        ),
      );

      final verb = appleBuildIpa(
        app,
        version: const AppVersion(versionName: '2.3.4-rc.1', buildNumber: 99),
        flavor: 'prod',
        obfuscate: true,
        splitDebugInfo: 'build/symbols',
        dartDefines: const {'ENV': 'prod', 'API': 'https://api.example.com'},
        dartDefineFromFile: const ['config/prod.json'],
        host: ShipHost.fake(isMacOS: true),
        homeDirectory: fakeHome,
        now: () => DateTime.utc(2026, 12, 2),
      );

      expect(await verb(ctx), ExitCode.success);

      final flutterCmd = commands.singleWhere((c) => c.argv.first == 'flutter');
      expect(
        flutterCmd.argv,
        containsAllInOrder([
          'flutter',
          'build',
          'ipa',
          '--release',
          '--build-name=2.3.4',
          '--build-number=99',
          '--flavor',
          'prod',
          '--obfuscate',
          '--split-debug-info=build/symbols',
          '--dart-define=API=https://api.example.com',
          '--dart-define=ENV=prod',
          '--dart-define-from-file=config/prod.json',
        ]),
      );

      expect(capturedPlistXml, isNotNull);
      expect(capturedPlistXml, contains('<string>app-store-connect</string>'));
      expect(capturedPlistXml, contains('<key>teamID</key>'));
      expect(capturedPlistXml, contains('<string>TEAM123456</string>'));
      expect(capturedPlistXml, contains('<key>com.example.app</key>'));
      expect(capturedPlistXml, contains('<string>AppStore Profile</string>'));
      expect(capturedPlistXml, contains('<string>manual</string>'));

      // Ephemeral keychain deleted in finally after flutter finishes.
      expect(
        commands.any(
          (c) => c.argv.first == 'security' && c.argv[1] == 'delete-keychain',
        ),
        isTrue,
      );
    });

    test('supports native xcodebuild archive + -exportArchive and preserves '
        'ExitCode.missingTool', () async {
      final commands = <_RecordedCmd>[];
      final ctx = makeContext(commands: commands);
      const app = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        scheme: 'MyApp',
        workspace: 'ios/MyApp.xcworkspace',
      );

      final code = await buildIosIpa(
        ctx,
        app,
        useXcodebuild: true,
        version: const AppVersion(versionName: '1.0.0', buildNumber: 7),
        host: ShipHost.fake(isMacOS: true),
      );
      expect(code, ExitCode.success);

      final xcodeCmds = commands
          .where((c) => c.argv.first == 'xcodebuild')
          .map((c) => c.argv)
          .toList();
      expect(xcodeCmds, hasLength(2));
      expect(
        xcodeCmds[0],
        containsAllInOrder([
          'xcodebuild',
          '-workspace',
          'ios/MyApp.xcworkspace',
          '-scheme',
          'MyApp',
          '-configuration',
          'Release',
          '-destination',
          'generic/platform=iOS',
          'MARKETING_VERSION=1.0.0',
          'CURRENT_PROJECT_VERSION=7',
          'archive',
        ]),
      );
      expect(
        xcodeCmds[1],
        containsAllInOrder(['xcodebuild', '-exportArchive']),
      );

      // Missing tool exit 3 preserved.
      final missingCtx = makeContext(
        onRun: (argv, {workingDirectory}) async => ExitCode.missingTool,
      );
      expect(
        await buildIosIpa(
          missingCtx,
          app,
          host: ShipHost.fake(isMacOS: true),
        ),
        ExitCode.missingTool,
      );
    });

    test('rejects obfuscate without splitDebugInfo', () async {
      final ctx = makeContext();
      const app = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
      );
      expect(
        await buildIosIpa(
          ctx,
          app,
          obfuscate: true,
          host: ShipHost.fake(isMacOS: true),
        ),
        ExitCode.invalidFile,
      );
    });
  });

  group('codesignInsideOut', () {
    test('signs deepest nested binaries and bundles inside-out before .app '
        'and NEVER passes --deep', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'MyApp.app'));
      void touch(String rel) {
        final f = File(p.join(appBundle.path, rel));
        f.parent.createSync(recursive: true);
        f.writeAsStringSync('bin');
      }

      // Build nested macOS .app structure
      touch('Contents/Info.plist');
      touch('Contents/MacOS/MyApp');
      touch('Contents/MacOS/crashpad_handler');
      touch('Contents/Helpers/cli-helper');
      touch('Contents/Helpers/SubHelper.app/Contents/MacOS/SubHelper');
      touch(
        'Contents/Frameworks/Outer.framework/Versions/A/Frameworks/'
        'Inner.framework/Versions/A/Libraries/libdeep.dylib',
      );
      touch('Contents/Frameworks/plugin.so');
      touch(
        'Contents/PlugIns/Widget.appex/Contents/Frameworks/libwidget.dylib',
      );
      touch('Contents/XPCServices/Worker.xpc/Contents/MacOS/Worker');

      // Add a macOS framework symlink (Versions/Current -> A) to verify
      // followLinks: false prevents duplicates/loops.
      final versionsDir = p.join(
        appBundle.path,
        'Contents',
        'Frameworks',
        'Outer.framework',
        'Versions',
      );
      Link(p.join(versionsDir, 'Current')).createSync('A');

      final entitlements = File(p.join(tempRoot.path, 'Release.entitlements'))
        ..writeAsStringSync('<plist/>');

      final commands = <_RecordedCmd>[];
      final ctx = makeContext(commands: commands);

      await codesignInsideOut(
        ctx,
        appBundle,
        identity: 'Developer ID Application: Example Inc (TEAM123456)',
        keychainPath: '/tmp/ephemeral.keychain-db',
        entitlementsPath: entitlements.path,
        host: ShipHost.fake(isMacOS: true),
      );

      final signCalls = commands
          .where((c) => c.argv.first == 'codesign')
          .map((c) => c.argv)
          .toList();
      expect(signCalls, isNotEmpty);

      // NEVER --deep!
      for (final argv in signCalls) {
        expect(argv, isNot(contains('--deep')));
        expect(argv, contains('--force'));
        expect(argv, contains('--timestamp'));
        expect(argv, containsAllInOrder(['--options', 'runtime']));
        expect(
          argv,
          containsAllInOrder(['--keychain', '/tmp/ephemeral.keychain-db']),
        );
      }

      final signedRelPaths = signCalls.map((argv) {
        final target = argv.last;
        return target == appBundle.path
            ? 'MyApp.app'
            : p.posix.joinAll(
                p.split(p.relative(target, from: appBundle.path)),
              );
      }).toList();

      // Main executable and Info.plist are not individually signed.
      expect(signedRelPaths, isNot(contains('Contents/Info.plist')));
      expect(signedRelPaths, isNot(contains('Contents/MacOS/MyApp')));

      // Strictly deepest-first inside-out ordering checks:
      final libDeepIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/Outer.framework/Versions/A/Frameworks/'
        'Inner.framework/Versions/A/Libraries/libdeep.dylib',
      );
      final innerFwIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/Outer.framework/Versions/A/Frameworks/'
        'Inner.framework',
      );
      final outerFwIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/Outer.framework',
      );
      final libWidgetIdx = signedRelPaths.indexOf(
        'Contents/PlugIns/Widget.appex/Contents/Frameworks/libwidget.dylib',
      );
      final widgetAppexIdx = signedRelPaths.indexOf(
        'Contents/PlugIns/Widget.appex',
      );
      final xpcIdx = signedRelPaths.indexOf('Contents/XPCServices/Worker.xpc');
      final subHelperAppIdx = signedRelPaths.indexOf(
        'Contents/Helpers/SubHelper.app',
      );
      final cliHelperIdx = signedRelPaths.indexOf(
        'Contents/Helpers/cli-helper',
      );
      final crashpadIdx = signedRelPaths.indexOf(
        'Contents/MacOS/crashpad_handler',
      );
      final pluginSoIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/plugin.so',
      );
      final appIdx = signedRelPaths.indexOf('MyApp.app');

      expect(libDeepIdx, greaterThanOrEqualTo(0));
      expect(innerFwIdx, greaterThan(libDeepIdx));
      expect(outerFwIdx, greaterThan(innerFwIdx));
      expect(libWidgetIdx, greaterThanOrEqualTo(0));
      expect(widgetAppexIdx, greaterThan(libWidgetIdx));
      expect(xpcIdx, greaterThanOrEqualTo(0));
      expect(subHelperAppIdx, greaterThanOrEqualTo(0));
      expect(cliHelperIdx, greaterThanOrEqualTo(0));
      expect(crashpadIdx, greaterThanOrEqualTo(0));
      expect(pluginSoIdx, greaterThanOrEqualTo(0));

      // Outer .app MUST be signed LAST, and ONLY it gets --entitlements!
      expect(appIdx, signedRelPaths.length - 1);
      for (var i = 0; i < signCalls.length - 1; i++) {
        expect(signCalls[i], isNot(contains('--entitlements')));
      }
      expect(
        signCalls.last,
        containsAllInOrder(['--entitlements', entitlements.path]),
      );
    });

    test('omits --options runtime when hardenedRuntime is false', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'Plain.app'))
        ..createSync();
      final commands = <_RecordedCmd>[];
      await codesignInsideOut(
        makeContext(commands: commands),
        appBundle,
        identity: 'Apple Development',
        hardenedRuntime: false,
        host: ShipHost.fake(isMacOS: true),
      );
      expect(commands, hasLength(1));
      expect(commands.single.argv, isNot(contains('--options')));
      expect(commands.single.argv, isNot(contains('runtime')));
      expect(commands.single.argv, isNot(contains('--deep')));
    });

    test('refuses off macOS and preserves ExitCode.missingTool', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'MyApp.app'))
        ..createSync();
      await expectLater(
        codesignInsideOut(
          makeContext(),
          appBundle,
          identity: 'Dev ID',
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.taskFailed,
          ),
        ),
      );

      final missingCtx = makeContext(
        onCapture: (argv, {workingDirectory, timeout, stdin}) async =>
            (exitCode: ExitCode.missingTool, stdout: '', stderr: ''),
      );
      await expectLater(
        codesignInsideOut(
          missingCtx,
          appBundle,
          identity: 'Dev ID',
          host: ShipHost.fake(isMacOS: true),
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

  group('buildMacosMasPkg & buildMacosDmg', () {
    Directory createBuiltMacApp() {
      final appDir = Directory(
        p.join(
          tempRoot.path,
          'build',
          'macos',
          'Build',
          'Products',
          'Release',
          'MyApp.app',
        ),
      );
      File(p.join(appDir.path, 'Contents', 'Frameworks', 'liba.dylib'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('dylib');
      return appDir;
    }

    test('buildMacosMasPkg runs flutter build macos, codesignInsideOut, and '
        'productbuild', () async {
      final appBundle = createBuiltMacApp();
      final commands = <_RecordedCmd>[];
      final ctx = makeContext(commands: commands);

      const app = AppleApp(
        bundleId: 'com.example.mac',
        teamId: 'TEAM123456',
        platform: ApplePlatform.macos,
      );

      final code = await appleBuildMacosPkg(
        app,
        outputPkgPath: 'dist/MyApp.pkg',
        installerIdentity: '3rd Party Mac Developer Installer: Example',
        signingIdentity: '3rd Party Mac Developer Application: Example',
        version: const AppVersion(versionName: '1.4.0', buildNumber: 12),
        host: ShipHost.fake(isMacOS: true),
      )(ctx);

      expect(code, ExitCode.success);
      expect(
        commands.any(
          (c) =>
              c.argv.first == 'flutter' &&
              c.argv.contains('macos') &&
              c.argv.contains('--build-name=1.4.0') &&
              c.argv.contains('--build-number=12'),
        ),
        isTrue,
      );
      expect(commands.any((c) => c.argv.first == 'codesign'), isTrue);
      final pkgCmd = commands.singleWhere(
        (c) => c.argv.first == 'productbuild',
      );
      expect(pkgCmd.argv, [
        'productbuild',
        '--component',
        appBundle.path,
        '/Applications',
        '--sign',
        '3rd Party Mac Developer Installer: Example',
        p.join(tempRoot.path, 'dist', 'MyApp.pkg'),
      ]);
    });

    test('buildMacosDmg creates signed .dmg or .zip via ditto', () async {
      final appBundle = createBuiltMacApp();
      const app = AppleApp(
        bundleId: 'com.example.mac',
        teamId: 'TEAM123456',
        platform: ApplePlatform.macos,
        exportMethod: AppleExportMethod.developerId,
      );

      // DMG flow
      final dmgCmds = <_RecordedCmd>[];
      final dmgCode = await appleBuildMacosDmg(
        app,
        outputPath: 'dist/MyApp.dmg',
        volumeName: 'MyApp Installer',
        skipBuild: true,
        signingIdentity: 'Developer ID Application: Example',
        host: ShipHost.fake(isMacOS: true),
      )(makeContext(commands: dmgCmds));
      expect(dmgCode, ExitCode.success);
      final hdiutilCmd = dmgCmds.singleWhere((c) => c.argv.first == 'hdiutil');
      expect(
        hdiutilCmd.argv,
        containsAllInOrder([
          'hdiutil',
          'create',
          '-volname',
          'MyApp Installer',
          '-ov',
          '-format',
          'UDZO',
          p.join(tempRoot.path, 'dist', 'MyApp.dmg'),
        ]),
      );
      // Last command signs the .dmg itself
      expect(dmgCmds.last.argv.first, 'codesign');
      expect(
        dmgCmds.last.argv.last,
        p.join(tempRoot.path, 'dist', 'MyApp.dmg'),
      );

      // ZIP flow
      final zipCmds = <_RecordedCmd>[];
      final zipCode = await buildMacosDmg(
        makeContext(commands: zipCmds),
        app,
        outputPath: 'dist/MyApp.zip',
        skipBuild: true,
        signingIdentity: 'Developer ID Application: Example',
        host: ShipHost.fake(isMacOS: true),
      );
      expect(zipCode, ExitCode.success);
      expect(zipCmds.where((c) => c.argv.first == 'hdiutil'), isEmpty);
      expect(zipCmds.last.argv, [
        'ditto',
        '-c',
        '-k',
        '--keepParent',
        appBundle.path,
        p.join(tempRoot.path, 'dist', 'MyApp.zip'),
      ]);
    });
  });

  group('notarizeMacos & appleNotarize', () {
    const apiKey = AscApiKey(
      keyId: InlineSecret('KEY1234567'),
      issuerId: InlineSecret('issuer-uuid-abc'),
      privateKey: InlineSecret(
        '-----BEGIN PRIVATE KEY-----\nP8DATA\n-----END PRIVATE KEY-----',
      ),
    );

    test('Accepted flow submits with materialized .p8, staples, validates, '
        'and assesses via spctl', () async {
      final dmg = File(p.join(tempRoot.path, 'MyApp.dmg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final commands = <_RecordedCmd>[];
      String? p8PathDuringSubmit;
      var p8ExistedDuringSubmit = false;

      final ctx = makeContext(
        commands: commands,
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          if (argv[0] == 'xcrun' && argv[1] == 'notarytool') {
            final keyIdx = argv.indexOf('--key');
            p8PathDuringSubmit = argv[keyIdx + 1];
            p8ExistedDuringSubmit = File(p8PathDuringSubmit!).existsSync();
            return (
              exitCode: 0,
              stdout: jsonEncode({
                'id': 'sub-1111-2222',
                'status': 'Accepted',
                'message': 'Processing complete',
              }),
              stderr: '',
            );
          }
          return (exitCode: 0, stdout: 'accepted', stderr: '');
        },
      );

      final code = await appleNotarize(
        dmg.path,
        const NotarizationOptions(
          ascApiKey: apiKey,
          assess: true,
          timeout: Duration(minutes: 15),
        ),
        host: ShipHost.fake(isMacOS: true),
      )(ctx);

      expect(code, ExitCode.success);
      expect(p8ExistedDuringSubmit, isTrue);
      expect(File(p8PathDuringSubmit!).existsSync(), isFalse);
      expect(p.basename(p8PathDuringSubmit!), 'AuthKey_KEY1234567.p8');

      final submitCmd = commands.singleWhere(
        (c) => c.argv.length >= 3 && c.argv[1] == 'notarytool',
      );
      expect(
        submitCmd.argv,
        containsAllInOrder([
          'xcrun',
          'notarytool',
          'submit',
          dmg.path,
          '--key',
          p8PathDuringSubmit,
          '--key-id',
          'KEY1234567',
          '--issuer',
          'issuer-uuid-abc',
          '--wait',
          '--timeout',
          '900s',
          '--output-format',
          'json',
        ]),
      );

      expect(
        commands.any(
          (c) =>
              c.argv.length == 4 &&
              c.argv[0] == 'xcrun' &&
              c.argv[1] == 'stapler' &&
              c.argv[2] == 'staple' &&
              c.argv[3] == dmg.path,
        ),
        isTrue,
      );
      expect(
        commands.any(
          (c) =>
              c.argv.length == 4 &&
              c.argv[0] == 'xcrun' &&
              c.argv[1] == 'stapler' &&
              c.argv[2] == 'validate' &&
              c.argv[3] == dmg.path,
        ),
        isTrue,
      );
      expect(
        commands.any(
          (c) =>
              c.argv.first == 'spctl' &&
              c.argv.contains('--assess') &&
              c.argv.contains('open'),
        ),
        isTrue,
      );
    });

    test('Invalid status fetches notarytool log diagnostic and returns '
        'ExitCode.taskFailed without stapling', () async {
      final dmg = File(p.join(tempRoot.path, 'MyApp.dmg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final logs = <String>[];
      final commands = <_RecordedCmd>[];

      final ctx = makeContext(
        logs: logs,
        commands: commands,
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          if (argv[0] == 'xcrun' &&
              argv[1] == 'notarytool' &&
              argv[2] == 'submit') {
            return (
              exitCode: 0,
              stdout: jsonEncode({
                'id': 'bad-sub-999',
                'status': 'Invalid',
                'message': 'Processing complete',
              }),
              stderr: '',
            );
          }
          if (argv[0] == 'xcrun' &&
              argv[1] == 'notarytool' &&
              argv[2] == 'log') {
            return (
              exitCode: 0,
              stdout: jsonEncode({
                'issues': [
                  {
                    'severity': 'error',
                    'path': 'MyApp.dmg/MyApp.app/Contents/MacOS/MyApp',
                    'message': 'The executable does not have hardened runtime.',
                  },
                ],
              }),
              stderr: '',
            );
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );

      final code = await notarizeMacos(
        ctx,
        dmg.path,
        const NotarizationOptions(keychainProfile: 'AC_NOTARY_PROFILE'),
        host: ShipHost.fake(isMacOS: true),
      );

      expect(code, ExitCode.taskFailed);
      expect(
        commands.any(
          (c) =>
              c.argv.length >= 4 &&
              c.argv[0] == 'xcrun' &&
              c.argv[1] == 'notarytool' &&
              c.argv[2] == 'log' &&
              c.argv[3] == 'bad-sub-999',
        ),
        isTrue,
      );
      expect(commands.where((c) => c.argv.contains('stapler')), isEmpty);
      expect(
        logs.join('\n'),
        contains('The executable does not have hardened runtime.'),
      );
    });

    test('returns ExitCode.continuationFailed (4) when Accepted and stapler '
        'or spctl fails', () async {
      final dmg = File(p.join(tempRoot.path, 'MyApp.dmg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final ctx = makeContext(
        onCapture: (argv, {workingDirectory, timeout, stdin}) async => (
          exitCode: 0,
          stdout: jsonEncode({'id': 'acc-123', 'status': 'Accepted'}),
          stderr: '',
        ),
        onRun: (argv, {workingDirectory}) async {
          if (argv[0] == 'xcrun' && argv[1] == 'stapler') {
            return 65; // stapler ticket not yet propagated
          }
          return ExitCode.success;
        },
      );

      final code = await notarizeMacos(
        ctx,
        dmg.path,
        const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
        host: ShipHost.fake(isMacOS: true),
      );
      expect(code, ExitCode.continuationFailed);

      // Also verify spctl --assess failure after Accepted + staple returns 4.
      final assessFailCtx = makeContext(
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          if (argv.first == 'xcrun') {
            return (
              exitCode: 0,
              stdout: jsonEncode({'id': 'acc-456', 'status': 'Accepted'}),
              stderr: '',
            );
          }
          if (argv.first == 'spctl') {
            return (exitCode: 3, stdout: '', stderr: 'rejected');
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );
      expect(
        await notarizeMacos(
          assessFailCtx,
          dmg.path,
          const NotarizationOptions(keychainProfile: 'AC_NOTARY', assess: true),
          host: ShipHost.fake(isMacOS: true),
        ),
        ExitCode.continuationFailed,
      );
    });

    test('omits --options runtime when hardenedRuntime is false', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'Plain.app'))
        ..createSync();
      final commands = <_RecordedCmd>[];
      await codesignInsideOut(
        makeContext(commands: commands),
        appBundle,
        identity: 'Apple Development',
        hardenedRuntime: false,
        host: ShipHost.fake(isMacOS: true),
      );
      expect(commands, hasLength(1));
      expect(commands.single.argv, isNot(contains('--options')));
      expect(commands.single.argv, isNot(contains('runtime')));
      expect(commands.single.argv, isNot(contains('--deep')));
    });

    test('rounds positive sub-second timeout up to at least 1s', () async {
      final dmg = File(p.join(tempRoot.path, 'SubSec.dmg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      for (final timeout in const [
        Duration(microseconds: 1),
        Duration(milliseconds: 500),
      ]) {
        final commands = <_RecordedCmd>[];
        final ctx = makeContext(
          commands: commands,
          onCapture: (argv, {workingDirectory, timeout, stdin}) async => (
            exitCode: 0,
            stdout: jsonEncode({'id': 'sub-fast', 'status': 'Accepted'}),
            stderr: '',
          ),
        );
        expect(
          await notarizeMacos(
            ctx,
            dmg.path,
            NotarizationOptions(
              keychainProfile: 'AC_NOTARY',
              staple: false,
              timeout: timeout,
            ),
            host: ShipHost.fake(isMacOS: true),
          ),
          ExitCode.success,
        );
        final submitCmd = commands.singleWhere(
          (c) => c.argv.length >= 3 && c.argv[1] == 'notarytool',
        );
        expect(submitCmd.argv, containsAllInOrder(['--timeout', '1s']));
      }
    });

    test('refuses off macOS and preserves ExitCode.missingTool', () async {
      final dmg = File(p.join(tempRoot.path, 'MyApp.dmg'))
        ..writeAsBytesSync(const [1]);
      expect(
        await notarizeMacos(
          makeContext(),
          dmg.path,
          const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
          host: ShipHost.fake(isLinux: true),
        ),
        ExitCode.taskFailed,
      );

      final missingCtx = makeContext(
        onCapture: (argv, {workingDirectory, timeout, stdin}) async =>
            (exitCode: ExitCode.missingTool, stdout: '', stderr: ''),
      );
      expect(
        await notarizeMacos(
          missingCtx,
          dmg.path,
          const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
          host: ShipHost.fake(isMacOS: true),
        ),
        ExitCode.missingTool,
      );
    });
  });

  group('verifyAppleArtifact', () {
    test(
      'verifies valid .ipa with XML Info.plist and embedded.mobileprovision',
      () async {
        final ipa = File(p.join(tempRoot.path, 'app.ipa'));
        _writeFakeIpa(
          ipa,
          infoPlistBytes: Uint8List.fromList(
            utf8.encode(
              _infoPlistXml(shortVersion: '2.1.0', bundleVersion: '55'),
            ),
          ),
        );

        final result = await verifyAppleArtifact(
          makeContext(),
          ipa.path,
          expectedBundleId: 'com.example.app',
          expectedVersion: const AppVersion(
            versionName: '2.1.0',
            buildNumber: 55,
          ),
          host: ShipHost.fake(isLinux: true),
        );

        expect(result.appBundleName, 'Runner.app');
        expect(result.bundleId, 'com.example.app');
        expect(result.shortVersion, '2.1.0');
        expect(result.bundleVersion, '55');
        expect(result.hasEmbeddedProvisioningProfile, isTrue);
        expect(result.codesignVerified, isFalse);
      },
    );

    test('tolerates binary bplist00 Info.plist while still enforcing profile '
        'presence', () async {
      final ipa = File(p.join(tempRoot.path, 'binary.ipa'));
      _writeFakeIpa(
        ipa,
        infoPlistBytes: Uint8List.fromList(utf8.encode('bplist00BINARY')),
      );
      final result = await verifyAppleArtifact(
        makeContext(),
        ipa.path,
        expectedBundleId: 'com.example.app',
        expectedVersion: const AppVersion(versionName: '1.0.0', buildNumber: 1),
      );
      expect(result.hasEmbeddedProvisioningProfile, isTrue);
      expect(result.bundleId, isNull);
    });

    test('rejects missing Info.plist, missing embedded.mobileprovision, and '
        'mismatched bundleId/version', () async {
      final missingProfile = File(p.join(tempRoot.path, 'no_profile.ipa'));
      _writeFakeIpa(missingProfile, includeProfile: false);
      await expectLater(
        verifyAppleArtifact(makeContext(), missingProfile.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      final missingInfo = File(p.join(tempRoot.path, 'no_info.ipa'));
      _writeFakeIpa(missingInfo, includeInfoPlist: false);
      await expectLater(
        verifyAppleArtifact(makeContext(), missingInfo.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      final wrongBundle = File(p.join(tempRoot.path, 'wrong_bundle.ipa'));
      _writeFakeIpa(wrongBundle);
      await expectLater(
        verifyAppleArtifact(
          makeContext(),
          wrongBundle.path,
          expectedBundleId: 'com.other.app',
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
        verifyAppleArtifact(
          makeContext(),
          wrongBundle.path,
          expectedVersion: const AppVersion(
            versionName: '9.9.9',
            buildNumber: 42,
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

    test('checkCodesign invokes pkgutil for .pkg and codesign for .dmg on '
        'macOS', () async {
      final pkg = File(p.join(tempRoot.path, 'app.pkg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final commands = <_RecordedCmd>[];
      final res = await verifyAppleArtifact(
        makeContext(commands: commands),
        pkg.path,
        checkCodesign: true,
        host: ShipHost.fake(isMacOS: true),
      );
      expect(res.codesignVerified, isTrue);
      expect(commands.single.argv, ['pkgutil', '--check-signature', pkg.path]);

      // .ipa extracts via ditto -x -k then runs codesign --verify --strict
      final ipa = File(p.join(tempRoot.path, 'signed.ipa'));
      _writeFakeIpa(ipa);
      final ipaCmds = <_RecordedCmd>[];
      final ipaRes = await verifyAppleArtifact(
        makeContext(commands: ipaCmds),
        ipa.path,
        checkCodesign: true,
        host: ShipHost.fake(isMacOS: true),
      );
      expect(ipaRes.codesignVerified, isTrue);
      expect(ipaCmds, hasLength(2));
      expect(ipaCmds[0].argv.take(4), ['ditto', '-x', '-k', ipa.path]);
      expect(ipaCmds[1].argv.take(4), [
        'codesign',
        '--verify',
        '--strict',
        '--verbose=2',
      ]);
      expect(ipaCmds[1].argv.last, endsWith(p.join('Payload', 'Runner.app')));
    });

    test('wraps corrupt Info.plist CRC mismatch and invalid expectedVersion '
        'as ShipException(ExitCode.invalidFile)', () async {
      // Build an uncompressed IPA and corrupt a byte in Info.plist so
      // ZipReader.fromFile succeeds while reader.readEntry fails CRC-32.
      final corruptIpa = File(p.join(tempRoot.path, 'corrupt_crc.ipa'));
      final rawBytes = Uint8List.fromList(
        ZipWriter.writeBytes([
          ZipEntry(
            name: 'Payload/Runner.app/Info.plist',
            bytes: Uint8List.fromList(utf8.encode(_infoPlistXml())),
            compressionMethod: ZipCompressionMethod.store,
          ),
          ZipEntry(
            name: 'Payload/Runner.app/embedded.mobileprovision',
            bytes: Uint8List.fromList(utf8.encode('FAKE-PROFILE')),
            compressionMethod: ZipCompressionMethod.store,
          ),
        ]),
      );
      final marker = utf8.encode('com.example.app');
      var offset = -1;
      for (var i = 0; i <= rawBytes.length - marker.length; i++) {
        var matched = true;
        for (var j = 0; j < marker.length; j++) {
          if (rawBytes[i + j] != marker[j]) {
            matched = false;
            break;
          }
        }
        if (matched) {
          offset = i;
          break;
        }
      }
      expect(offset, greaterThanOrEqualTo(0));
      rawBytes[offset] ^= 0xff;
      corruptIpa.writeAsBytesSync(rawBytes, flush: true);

      await expectLater(
        verifyAppleArtifact(makeContext(), corruptIpa.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Invalid expectedVersion (buildNumber == 0 or non-semver versionName)
      final validIpa = File(p.join(tempRoot.path, 'valid_for_ver.ipa'));
      _writeFakeIpa(validIpa);
      for (final badVersion in const [
        AppVersion(versionName: '1.2.3', buildNumber: 0),
        AppVersion(versionName: 'not-a-semver', buildNumber: 1),
      ]) {
        await expectLater(
          verifyAppleArtifact(
            makeContext(),
            validIpa.path,
            expectedVersion: badVersion,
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
    });
  });
}
