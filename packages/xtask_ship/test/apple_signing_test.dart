import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/apple_config.dart';
import 'package:xtask_ship/src/apple_signing.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

typedef _RecordedCmd = ({
  String kind,
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
  String? stdin,
});

String _profilePlistXml({
  String uuid = '11111111-2222-3333-4444-555555555555',
  String name = 'Example App Store Profile',
  List<String> teamIds = const ['TEAM123456'],
  List<String> appIdPrefixes = const ['TEAM123456'],
  String creationDate = '2026-01-01T00:00:00Z',
  String expirationDate = '2028-06-01T12:00:00Z',
  String appIdKey = 'application-identifier',
  String appIdValue = 'TEAM123456.com.example.app',
  List<String>? platforms,
}) {
  final certBase64 = base64.encode(const [0x30, 0x82, 0x01, 0x0a, 0xde, 0xad]);
  final platformBlock = platforms == null
      ? ''
      : '''
  <key>Platform</key>
  <array>
${platforms.map((item) => '    <string>$item</string>').join('\n')}
  </array>
''';
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>ApplicationIdentifierPrefix</key>
  <array>
${appIdPrefixes.map((id) => '    <string>$id</string>').join('\n')}
  </array>
  <key>CreationDate</key>
  <date>$creationDate</date>
  <key>DeveloperCertificates</key>
  <array>
    <data>
      $certBase64
    </data>
  </array>
  <key>Entitlements</key>
  <dict>
    <key>$appIdKey</key>
    <string>$appIdValue</string>
    <key>get-task-allow</key>
    <false/>
  </dict>
  <key>ExpirationDate</key>
  <date>$expirationDate</date>
  <key>Name</key>
  <string>$name</string>
$platformBlock  <key>TeamIdentifier</key>
  <array>
${teamIds.map((id) => '    <string>$id</string>').join('\n')}
  </array>
  <key>UUID</key>
  <string>$uuid</string>
</dict>
</plist>
''';
}

String _profileJson({
  String uuid = '11111111-2222-3333-4444-555555555555',
  String name = 'Example App Store Profile',
  List<String> teamIds = const ['TEAM123456'],
  List<String> appIdPrefixes = const ['TEAM123456'],
  String expirationDate = '2028-06-01T12:00:00Z',
  Map<String, Object?>? entitlements,
  List<String>? platforms,
}) => jsonEncode({
  'UUID': uuid,
  'Name': name,
  'TeamIdentifier': teamIds,
  'ApplicationIdentifierPrefix': appIdPrefixes,
  'ExpirationDate': expirationDate,
  'Entitlements':
      entitlements ??
      const <String, Object?>{
        'application-identifier': 'TEAM123456.com.example.app',
        'get-task-allow': false,
      },
  'Platform': ?platforms,
});

void main() {
  late Directory tempRoot;
  late Directory fakeHome;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('xtask_apple_sign_test_');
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
    Future<int> Function(
      List<String> argv, {
      String? workingDirectory,
      Map<String, String>? env,
      String? stdin,
    })?
    onRun,
    Future<Captured> Function(
      List<String> argv, {
      String? workingDirectory,
      Map<String, String>? env,
      String? stdin,
    })?
    onCapture,
    String? Function(String name)? onLocate,
    Future<Captured> Function(List<String> argv)? onCleanup,
    bool Function()? isInterrupted,
    Future<void>? interrupted,
  }) => VerbContext(
    args: const [],
    env: env,
    root: tempRoot.path,
    workingDirectory: tempRoot.path,
    log: (logs ?? <String>[]).add,
    // Without one, `cleanup` goes where `capture` goes, as on any context
    // built by hand.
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
          }) => onCleanup(List<String>.from(argv)),
    isInterrupted: isInterrupted,
    interrupted: interrupted,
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
            stdin: stdin,
          ));
          if (onRun != null) {
            return onRun(
              argv,
              workingDirectory: workingDirectory,
              env: env,
              stdin: stdin,
            );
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
            stdin: stdin,
          ));
          if (onCapture != null) {
            return onCapture(
              argv,
              workingDirectory: workingDirectory,
              env: env,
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
        }) => onLocate != null ? onLocate(name) : '/usr/bin/$name',
  );

  group('ProvisioningProfileInfo & parseProvisioningProfileJson', () {
    test('parses iOS profile JSON and strips TeamID prefix', () {
      final info = parseProvisioningProfileJson(_profileJson());
      expect(info.uuid, '11111111-2222-3333-4444-555555555555');
      expect(info.name, 'Example App Store Profile');
      expect(info.teamIds, ['TEAM123456']);
      expect(info.bundleIdPattern, 'com.example.app');
      expect(info.expirationDate, DateTime.utc(2028, 6, 1, 12));
      expect(info.entitlements['get-task-allow'], isFalse);
      expect(info.fileExtension, 'mobileprovision');
      expect(info.matchesBundleId('com.example.app'), isTrue);
      expect(info.matchesBundleId('com.example.other'), isFalse);
      expect(info.isExpiredAt(DateTime.utc(2028, 6, 1, 11, 59)), isFalse);
      expect(info.isExpiredAt(DateTime.utc(2028, 6, 1, 12)), isTrue);
      expect(info.isExpiredAt(DateTime.utc(2028, 6, 2)), isTrue);
    });

    test('parses macOS profile with wildcard bundle ID and provisionprofile '
        'extension', () {
      final info = parseProvisioningProfileJson(
        _profileJson(
          platforms: const ['OSX'],
          entitlements: const {
            'com.apple.application-identifier': 'TEAM123456.com.example.*',
          },
        ),
      );
      expect(info.fileExtension, 'provisionprofile');
      expect(info.bundleIdPattern, 'com.example.*');
      expect(info.matchesBundleId('com.example.desktop'), isTrue);
      expect(info.matchesBundleId('com.example.desktop.helper'), isTrue);
      expect(info.matchesBundleId('org.other.app'), isFalse);
    });

    test('rejects malformed JSON or missing required keys', () {
      expect(
        () => parseProvisioningProfileJson('not-json'),
        throwsFormatException,
      );
      expect(() => parseProvisioningProfileJson('[]'), throwsFormatException);
      expect(
        () => parseProvisioningProfileJson('{"Name":"A"}'),
        throwsFormatException,
      );
      expect(
        () => parseProvisioningProfileJson(
          '{"UUID":"1","Name":"A","ExpirationDate":"bad-date"}',
        ),
        throwsFormatException,
      );
    });
  });

  group('parseProvisioningProfilePlist', () {
    test(
      'parses real Apple XML provisioning profile containing <date> and '
      '<data>',
      () {
        final info = parseProvisioningProfilePlist(
          _profilePlistXml(
            name: 'Acme &amp; Co &lt;Prod&gt;',
            platforms: const ['OSX'],
            appIdKey: 'com.apple.application-identifier',
            appIdValue: 'TEAM123456.com.example.*',
          ),
        );
        expect(info.uuid, '11111111-2222-3333-4444-555555555555');
        expect(info.name, 'Acme & Co <Prod>');
        expect(info.teamIds, ['TEAM123456']);
        expect(info.bundleIdPattern, 'com.example.*');
        expect(info.expirationDate, DateTime.utc(2028, 6, 1, 12));
        expect(info.entitlements['get-task-allow'], isFalse);
        expect(info.fileExtension, 'provisionprofile');
      },
    );

    test('rejects malformed XML, non-dict plist, or missing fields', () {
      expect(
        () => parseProvisioningProfilePlist('not-xml'),
        throwsFormatException,
      );
      expect(
        () => parseProvisioningProfilePlist('<plist><array/></plist>'),
        throwsFormatException,
      );
      expect(
        () => parseProvisioningProfilePlist(
          '<plist><dict><key>UUID</key><string>1</string></dict></plist>',
        ),
        throwsFormatException,
      );
    });
  });

  group('inspectProvisioningProfile', () {
    test(
      'parses security cms -D XML stdout directly without invoking plutil',
      () async {
        final profileFile = File(p.join(tempRoot.path, 'app.mobileprovision'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        final commands = <_RecordedCmd>[];
        final plistXml = _profilePlistXml();
        final ctx = makeContext(
          commands: commands,
          onCapture: (argv, {workingDirectory, env, stdin}) async {
            if (argv.first == 'security') {
              return (exitCode: 0, stdout: plistXml, stderr: '');
            }
            fail('must not invoke ${argv.first}');
          },
        );

        final info = await inspectProvisioningProfile(ctx, profileFile);
        expect(info.uuid, '11111111-2222-3333-4444-555555555555');
        expect(info.name, 'Example App Store Profile');
        expect(info.expirationDate, DateTime.utc(2028, 6, 1, 12));
        expect(info.bundleIdPattern, 'com.example.app');
        expect(commands, hasLength(1));
        expect(commands.single.argv, [
          'security',
          'cms',
          '-D',
          '-i',
          profileFile.path,
        ]);
      },
    );

    test(
      'preserves ExitCode.missingTool when security is absent from PATH or '
      'capture',
      () async {
        final profileFile = File(p.join(tempRoot.path, 'app.mobileprovision'))
          ..writeAsBytesSync(const [1, 2, 3]);
        final missingViaWhich = makeContext(onLocate: (_) => null);
        await expectLater(
          inspectProvisioningProfile(missingViaWhich, profileFile),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.missingTool,
            ),
          ),
        );

        final missingViaCapture = makeContext(
          onCapture: (argv, {workingDirectory, env, stdin}) async =>
              (exitCode: ExitCode.missingTool, stdout: '', stderr: 'not found'),
        );
        await expectLater(
          inspectProvisioningProfile(missingViaCapture, profileFile),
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

  group('parseKeychainSearchList & buildExportOptionsPlist', () {
    test('parses indented quoted macOS keychain list and preserves spaces '
        'inside quotes', () {
      const output = '''
    "/Users/ci/Library/Keychains/login.keychain-db"
    "/Library/Keychains/System.keychain"
    "/Users/ci/Library/Keychains/login.keychain-db"
    " /Users/ci/ spaced dir /custom.keychain-db "
''';
      expect(parseKeychainSearchList(output), [
        '/Users/ci/Library/Keychains/login.keychain-db',
        '/Library/Keychains/System.keychain',
        ' /Users/ci/ spaced dir /custom.keychain-db ',
      ]);
    });

    test('maps every AppleExportMethod to Xcode 15.4+ plist strings, emits '
        'destination=export, and strictly escapes XML entities', () {
      final expectedMethods = {
        AppleExportMethod.appStoreConnect: 'app-store-connect',
        // Xcode 15.4 renamed ad-hoc -> release-testing and development ->
        // debugging; flutter_tools applies the same mapping for Xcode >= 15.4
        // (build_ios.dart `_getVersionAppropriateExportMethod`).
        AppleExportMethod.adHoc: 'release-testing',
        AppleExportMethod.development: 'debugging',
        AppleExportMethod.enterprise: 'enterprise',
        AppleExportMethod.developerId: 'developer-id',
        AppleExportMethod.macApplication: 'mac-application',
      };

      for (final MapEntry(key: method, value: expected)
          in expectedMethods.entries) {
        // One name per method: the enum is what the plist writes.
        expect(method.plistValue, expected);
        final plist = buildExportOptionsPlist(
          method: method,
          teamId: 'TEAM&1<2>"3\'',
          provisioningProfiles: const {
            'com.example.z': 'Profile <Z> & "Friends"',
            'com.example.a': "O'Brien's Profile",
          },
          signingCertificate: 'Apple Distribution: A & B <Co>',
          stripSwiftSymbols: false,
          manageAppVersionAndBuildNumber: true,
        );
        expect(
          plist,
          contains('<key>destination</key>\n  <string>export</string>'),
        );
        expect(plist, contains('<string>$expected</string>'));
        expect(plist, contains('<key>teamID</key>'));
        expect(
          plist,
          contains('<string>TEAM&amp;1&lt;2&gt;&quot;3&apos;</string>'),
        );
        expect(
          plist,
          contains(
            '<string>Profile &lt;Z&gt; &amp; &quot;Friends&quot;</string>',
          ),
        );
        expect(
          plist,
          contains('<string>O&apos;Brien&apos;s Profile</string>'),
        );
        expect(
          plist,
          contains(
            '<string>Apple Distribution: A &amp; B &lt;Co&gt;</string>',
          ),
        );
        // Sorted profile keys: com.example.a appears before com.example.z
        expect(
          plist.indexOf('com.example.a'),
          lessThan(plist.indexOf('com.example.z')),
        );
        expect(
          plist,
          contains('<key>manageAppVersionAndBuildNumber</key>\n  <true/>'),
        );
        expect(plist, contains('<key>stripSwiftSymbols</key>\n  <false/>'));
        expect(plist, contains('<key>uploadSymbols</key>\n  <true/>'));
      }
    });

    test('omits manual-only keys when signingStyle is automatic and rejects '
        'empty provisioningProfiles for manual signingStyle', () {
      final autoPlist = buildExportOptionsPlist(
        method: AppleExportMethod.appStoreConnect,
        teamId: 'TEAM123456',
        signingStyle: 'automatic',
        provisioningProfiles: const {'com.example.app': 'Ignored'},
        signingCertificate: 'Apple Distribution',
      );
      expect(
        autoPlist,
        contains('<key>destination</key>\n  <string>export</string>'),
      );
      expect(
        autoPlist,
        contains('<key>signingStyle</key>\n  <string>automatic</string>'),
      );
      expect(autoPlist, isNot(contains('<key>provisioningProfiles</key>')));
      expect(autoPlist, isNot(contains('<key>signingCertificate</key>')));

      expect(
        () => buildExportOptionsPlist(
          method: AppleExportMethod.appStoreConnect,
          teamId: 'TEAM123456',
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

    test('rejects empty teamId and illegal XML control characters', () {
      expect(
        () => buildExportOptionsPlist(
          method: AppleExportMethod.appStoreConnect,
          teamId: '   ',
        ),
        throwsArgumentError,
      );
      expect(
        () => buildExportOptionsPlist(
          method: AppleExportMethod.appStoreConnect,
          teamId: 'TEAM\x001',
          signingStyle: 'automatic',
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
  });

  group('withAppleSigning', () {
    test('refuses immediately off macOS without executing commands', () async {
      final commands = <_RecordedCmd>[];
      final ctx = makeContext(commands: commands);
      const config = AppleSigningConfig(
        certificateP12: InlineSecret('dummy-p12'),
        certificatePassword: InlineSecret('super-secret-pass'),
      );

      for (final offMac in [
        ShipHost.fake(isLinux: true),
        ShipHost.fake(isWindows: true),
      ]) {
        await expectLater(
          withAppleSigning(ctx, config, (_) async => 'ok', host: offMac),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
      }
      expect(commands, isEmpty);
    });

    test('creates ephemeral keychain, imports p12+WWDR, installs profiles to '
        'Xcode 16+ & legacy dirs preserving pre-existing profiles, masks '
        'secrets, and cleans up completely', () async {
      const profileUuid = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';
      final legacyDir = Directory(
        p.join(
          fakeHome.path,
          'Library',
          'MobileDevice',
          'Provisioning Profiles',
        ),
      )..createSync(recursive: true);
      final preExistingLegacyProfile = File(
        p.join(legacyDir.path, '$profileUuid.mobileprovision'),
      )..writeAsStringSync('PRE-EXISTING-DEV-PROFILE');

      final xcode16ExpectedPath = p.join(
        fakeHome.path,
        'Library',
        'Developer',
        'Xcode',
        'UserData',
        'Provisioning Profiles',
        '$profileUuid.mobileprovision',
      );

      final logs = <String>[];
      final commands = <_RecordedCmd>[];
      final ctx = makeContext(
        env: const {'GITHUB_ACTIONS': 'true'},
        logs: logs,
        commands: commands,
        onCapture: (argv, {workingDirectory, env, stdin}) async {
          if (argv[0] == 'security' && argv[1] == 'cms') {
            return (
              exitCode: 0,
              stdout: _profilePlistXml(uuid: profileUuid),
              stderr: '',
            );
          }
          if (argv[0] == 'security' &&
              argv[1] == 'list-keychains' &&
              !argv.contains('-s')) {
            return (
              exitCode: 0,
              stdout:
                  '    "/Users/dev/Library/Keychains/login.keychain-db"\n'
                  '    "/Library/Keychains/System.keychain"\n',
              stderr: '',
            );
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );

      const config = AppleSigningConfig(
        certificateP12: InlineSecret('FAKE-P12-BYTES'),
        certificatePassword: InlineSecret('p12-secret-password'),
        wwdrCertificates: [InlineSecret('FAKE-WWDR-DER')],
        provisioningProfiles: [InlineSecret('NEW-PROFILE-BYTES')],
        signingIdentity: 'Apple Distribution: Example Inc (TEAM123456)',
        installerIdentity: '3rd Party Mac Developer Installer: Example Inc',
      );
      late String capturedKeychainPath;
      late String scratchDirPath;

      final value = await withAppleSigning(
        ctx,
        config,
        (session) async {
          capturedKeychainPath = session.keychainPath;
          scratchDirPath = p.dirname(session.keychainPath);

          expect(session.teamId, 'TEAM123456');
          expect(session.signingIdentity, config.signingIdentity);
          expect(session.installerIdentity, config.installerIdentity);
          expect(session.profiles, hasLength(1));
          expect(session.profiles.single.uuid, profileUuid);

          // Only Xcode 16+ path was newly created; legacy file pre-existed.
          expect(session.installedProfilePaths, [xcode16ExpectedPath]);
          expect(File(xcode16ExpectedPath).existsSync(), isTrue);
          expect(
            File(xcode16ExpectedPath).readAsStringSync(),
            'NEW-PROFILE-BYTES',
          );
          expect(
            preExistingLegacyProfile.readAsStringSync(),
            'PRE-EXISTING-DEV-PROFILE',
          );
          return 42;
        },
        host: ShipHost.fake(isMacOS: true),
        homeDirectory: fakeHome,
        now: () => DateTime.utc(2026, 12, 2),
      );

      expect(value, 42);

      // Post-session cleanup checks:
      expect(File(xcode16ExpectedPath).existsSync(), isFalse);
      expect(
        preExistingLegacyProfile.existsSync(),
        isTrue,
        reason: 'pre-existing developer profile must NEVER be deleted',
      );
      expect(
        preExistingLegacyProfile.readAsStringSync(),
        'PRE-EXISTING-DEV-PROFILE',
      );
      expect(Directory(scratchDirPath).existsSync(), isFalse);

      // CI masks emitted for the p12 password and the ephemeral keychain.
      expect(logs, contains('::add-mask::p12-secret-password'));
      final maskCount = logs
          .where((line) => line.startsWith('::add-mask::'))
          .length;
      expect(maskCount, greaterThanOrEqualTo(2));

      // Verify security command order and flags:
      final securityCmds = commands
          .where((c) => c.argv.first == 'security')
          .map((c) => c.argv)
          .toList();
      final subcommands = securityCmds.map((argv) => argv[1]).toList();
      expect(subcommands, [
        'cms',
        'create-keychain',
        'set-keychain-settings',
        'unlock-keychain',
        'import', // .p12
        'import', // WWDR
        'set-key-partition-list',
        'list-keychains', // read original
        'list-keychains', // prepend ephemeral
        'list-keychains', // restore original in finally
        'delete-keychain', // delete ephemeral in finally
      ]);

      // Verify p12 import flags (including productbuild and pkgbuild)
      final p12Import = securityCmds[4];
      expect(p12Import, containsAllInOrder(['-f', 'pkcs12']));
      expect(p12Import, containsAllInOrder(['-T', '/usr/bin/codesign']));
      expect(p12Import, containsAllInOrder(['-T', '/usr/bin/security']));
      expect(p12Import, containsAllInOrder(['-T', '/usr/bin/productsign']));
      expect(p12Import, containsAllInOrder(['-T', '/usr/bin/productbuild']));
      expect(p12Import, containsAllInOrder(['-T', '/usr/bin/pkgbuild']));

      // Verify partition list flags
      final partitionCmd = securityCmds[6];
      expect(
        partitionCmd,
        containsAllInOrder(['-S', 'apple-tool:,apple:,codesign:', '-s']),
      );

      // Verify prepend & restore search list
      expect(securityCmds[8], [
        'security',
        'list-keychains',
        '-d',
        'user',
        '-s',
        capturedKeychainPath,
        '/Users/dev/Library/Keychains/login.keychain-db',
        '/Library/Keychains/System.keychain',
      ]);
      expect(securityCmds[9], [
        'security',
        'list-keychains',
        '-d',
        'user',
        '-s',
        '/Users/dev/Library/Keychains/login.keychain-db',
        '/Library/Keychains/System.keychain',
      ]);
      expect(securityCmds[10], [
        'security',
        'delete-keychain',
        capturedKeychainPath,
      ]);
    });

    test('imports optional installerCertificateP12 for Mac App Store .pkg '
        'signing and validates paired password', () async {
      final commands = <_RecordedCmd>[];
      final logs = <String>[];
      final ctx = makeContext(
        env: const {'GITHUB_ACTIONS': 'true'},
        logs: logs,
        commands: commands,
        onCapture: (argv, {workingDirectory, env, stdin}) async {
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

      // Missing installerCertificatePassword fails pre-flight.
      await expectLater(
        withAppleSigning(
          ctx,
          const AppleSigningConfig(
            certificateP12: InlineSecret('app-p12'),
            certificatePassword: InlineSecret('app-pass-1234'),
            installerCertificateP12: InlineSecret('inst-p12'),
          ),
          (_) async {},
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
      expect(commands, isEmpty);

      // Paired installerCertificateP12 + installerCertificatePassword imports
      // both .p12s with -T /usr/bin/productbuild and /usr/bin/pkgbuild.
      await withAppleSigning(
        ctx,
        const AppleSigningConfig(
          certificateP12: InlineSecret('app-p12'),
          certificatePassword: InlineSecret('app-pass-1234'),
          installerCertificateP12: InlineSecret('inst-p12'),
          installerCertificatePassword: InlineSecret('inst-pass-5678'),
          signingIdentity: 'Apple Distribution: Example',
          installerIdentity: '3rd Party Mac Developer Installer: Example',
        ),
        (_) async {},
        host: ShipHost.fake(isMacOS: true),
      );

      final importCmds = commands
          .where((c) => c.argv[0] == 'security' && c.argv[1] == 'import')
          .map((c) => c.argv)
          .toList();
      expect(importCmds, hasLength(2));
      expect(p.basename(importCmds[0][2]), 'signing_cert.p12');
      expect(p.basename(importCmds[1][2]), 'installer_cert.p12');
      expect(importCmds[1], containsAllInOrder(['-P', 'inst-pass-5678']));
      expect(importCmds[1], containsAllInOrder(['-f', 'pkcs12']));
      expect(
        importCmds[1],
        containsAllInOrder(['-T', '/usr/bin/productbuild']),
      );
      expect(importCmds[1], containsAllInOrder(['-T', '/usr/bin/pkgbuild']));
      expect(logs, contains('::add-mask::inst-pass-5678'));
    });

    test('always cleans up keychain, search list, and newly installed profiles '
        'when body throws or on Ctrl-C interrupt', () async {
      const profileUuid = '99999999-8888-7777-6666-555555555555';

      // 1. Normal exception (not interrupted).
      final normalCmds = <_RecordedCmd>[];
      final normalCtx = makeContext(
        commands: normalCmds,
        onCapture: (argv, {workingDirectory, env, stdin}) async {
          if (argv[0] == 'security' && argv[1] == 'cms') {
            return (
              exitCode: 0,
              stdout: _profilePlistXml(uuid: profileUuid),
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

      const config = AppleSigningConfig(
        certificateP12: InlineSecret('p12'),
        certificatePassword: InlineSecret('pass1234'),
        provisioningProfiles: [InlineSecret('profile-bytes')],
      );

      late List<String> installedPaths;
      late String kcPath;
      await expectLater(
        withAppleSigning<void>(
          normalCtx,
          config,
          (session) {
            installedPaths = session.installedProfilePaths;
            kcPath = session.keychainPath;
            expect(installedPaths, hasLength(2));
            for (final path in installedPaths) {
              expect(File(path).existsSync(), isTrue);
            }
            throw StateError('simulated build crash');
          },
          host: ShipHost.fake(isMacOS: true),
          homeDirectory: fakeHome,
          now: () => DateTime.utc(2026, 12, 2),
        ),
        throwsStateError,
      );
      for (final path in installedPaths) {
        expect(File(path).existsSync(), isFalse);
      }
      final normalSecurity = normalCmds
          .where((c) => c.argv.first == 'security')
          .map((c) => c.argv)
          .toList();
      expect(normalSecurity[normalSecurity.length - 2], [
        'security',
        'list-keychains',
        '-d',
        'user',
        '-s',
        '/Users/ci/Library/Keychains/login.keychain-db',
      ]);
      expect(normalSecurity.last, ['security', 'delete-keychain', kcPath]);

      // 2. Ctrl-C interrupt -> teardown goes through `cleanup`, since the
      //    engine's `capture` starts nothing by then.
      final interruptCmds = <_RecordedCmd>[];
      final teardownArgvs = <List<String>>[];
      var interrupted = false;
      final interruptCompleter = Completer<void>();

      final interruptCtx = makeContext(
        commands: interruptCmds,
        isInterrupted: () => interrupted,
        interrupted: interruptCompleter.future,
        onCleanup: (argv) async {
          teardownArgvs.add(argv);
          return (exitCode: 0, stdout: '', stderr: '');
        },
        onCapture: (argv, {workingDirectory, env, stdin}) async {
          if (interrupted) {
            fail('xtask short-circuits context.capture after interrupt');
          }
          if (argv[0] == 'security' && argv[1] == 'cms') {
            return (
              exitCode: 0,
              stdout: _profilePlistXml(uuid: profileUuid),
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

      late String interruptKcPath;
      await expectLater(
        withAppleSigning<void>(
          interruptCtx,
          config,
          (session) {
            interruptKcPath = session.keychainPath;
            interrupted = true;
            interruptCompleter.complete();
            throw StateError('simulated build crash after Ctrl-C');
          },
          host: ShipHost.fake(isMacOS: true),
          homeDirectory: fakeHome,
          now: () => DateTime.utc(2026, 12, 2),
        ),
        throwsStateError,
      );

      expect(teardownArgvs, [
        [
          'security',
          'list-keychains',
          '-d',
          'user',
          '-s',
          '/Users/ci/Library/Keychains/login.keychain-db',
        ],
        ['security', 'delete-keychain', interruptKcPath],
      ]);

      // 3. Interrupted mid-call during `security list-keychains -d user -s`
      //    still restores original keychains because searchListModified is set
      //    BEFORE invoking list-keychains -s.
      final midCallTeardowns = <List<String>>[];
      var midInterrupted = false;
      final midCtx = makeContext(
        isInterrupted: () => midInterrupted,
        onCleanup: (argv) async {
          midCallTeardowns.add(argv);
          return (exitCode: 0, stdout: '', stderr: '');
        },
        onCapture: (argv, {workingDirectory, env, stdin}) async {
          if (argv[0] == 'security' &&
              argv[1] == 'list-keychains' &&
              !argv.contains('-s')) {
            return (
              exitCode: 0,
              stdout: '    "/Users/ci/Library/Keychains/login.keychain-db"\n',
              stderr: '',
            );
          }
          if (argv[0] == 'security' &&
              argv[1] == 'list-keychains' &&
              argv.contains('-s')) {
            midInterrupted = true;
            return (exitCode: 130, stdout: '', stderr: 'interrupted');
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );

      await expectLater(
        withAppleSigning<void>(
          midCtx,
          const AppleSigningConfig(
            certificateP12: InlineSecret('p12'),
            certificatePassword: InlineSecret('pass1234'),
          ),
          (_) async => fail('body must not run after interrupt'),
          host: ShipHost.fake(isMacOS: true),
        ),
        throwsA(isA<ShipException>()),
      );

      expect(midCallTeardowns, hasLength(2));
      expect(midCallTeardowns[0], [
        'security',
        'list-keychains',
        '-d',
        'user',
        '-s',
        '/Users/ci/Library/Keychains/login.keychain-db',
      ]);
      expect(midCallTeardowns[1].take(2), ['security', 'delete-keychain']);
    });

    group('a teardown command that does not go through', () {
      const config = AppleSigningConfig(
        certificateP12: InlineSecret('p12'),
        certificatePassword: InlineSecret('p12-secret-password'),
      );
      const loginKeychain = "/Users/o'neil/Library/My Keys/login.keychain-db";

      Future<(int, List<String>, String)> run(
        Future<Captured> Function(List<String> argv) teardown,
      ) async {
        final logs = <String>[];
        var bodyDone = false;
        late String keychainPath;
        final ctx = makeContext(
          logs: logs,
          onCapture: (argv, {workingDirectory, env, stdin}) async {
            if (bodyDone) {
              return teardown(argv);
            }
            if (argv[1] == 'list-keychains' && !argv.contains('-s')) {
              return (exitCode: 0, stdout: '"$loginKeychain"\n', stderr: '');
            }
            return (exitCode: 0, stdout: '', stderr: '');
          },
        );
        final value = await withAppleSigning(ctx, config, (session) async {
          keychainPath = session.keychainPath;
          bodyDone = true;
          return 7;
        }, host: ShipHost.fake(isMacOS: true));
        final warnings = logs.where((l) => l.startsWith('warning:')).toList();
        return (value, warnings, keychainPath);
      }

      void expectCommands(List<String> warnings, String keychainPath) {
        expect(warnings, hasLength(2));
        expect(
          warnings[0],
          contains(
            'security list-keychains -d user -s '
            r"'/Users/o'\''neil/Library/My Keys/login.keychain-db'",
          ),
        );
        expect(
          warnings[1],
          contains('security delete-keychain $keychainPath'),
        );
      }

      test('warns with the command to run by hand when it fails', () async {
        final (value, warnings, keychainPath) = await run(
          (argv) async => (exitCode: 1, stdout: '', stderr: 'denied'),
        );
        expect(value, 7);
        expectCommands(warnings, keychainPath);
        expect(warnings[0], contains('denied'));
        expect(warnings.join(), isNot(contains('p12-secret-password')));
      });

      test('warns after Ctrl-C too, where the answer says so', () async {
        final logs = <String>[];
        var interrupted = false;
        final ctx = makeContext(
          logs: logs,
          isInterrupted: () => interrupted,
          onCleanup: (argv) async => (
            exitCode: ExitCode.missingTool,
            stdout: '',
            stderr: '`security` is not on PATH',
          ),
          onCapture: (argv, {workingDirectory, env, stdin}) async => (
            exitCode: 0,
            stdout: argv[1] == 'list-keychains' && !argv.contains('-s')
                ? '"$loginKeychain"\n'
                : '',
            stderr: '',
          ),
        );
        late String keychainPath;
        await withAppleSigning(ctx, config, (session) async {
          keychainPath = session.keychainPath;
          interrupted = true;
        }, host: ShipHost.fake(isMacOS: true));

        final warnings = logs.where((l) => l.startsWith('warning:')).toList();
        expectCommands(warnings, keychainPath);
        expect(warnings[0], contains('not on PATH'));
      });

      test('warns the same way when it throws', () async {
        final (value, warnings, keychainPath) = await run(
          (argv) => throw TimeoutException('security did not answer'),
        );
        expect(value, 7);
        expectCommands(warnings, keychainPath);
      });
    });

    test(
      'refuses expired provisioning profiles before modifying keychains',
      () async {
        final commands = <_RecordedCmd>[];
        final ctx = makeContext(
          commands: commands,
          onCapture: (argv, {workingDirectory, env, stdin}) async {
            if (argv[0] == 'security' && argv[1] == 'cms') {
              return (
                exitCode: 0,
                stdout: _profilePlistXml(
                  expirationDate: '2026-01-15T00:00:00Z',
                ),
                stderr: '',
              );
            }
            return (exitCode: 0, stdout: '', stderr: '');
          },
        );

        const config = AppleSigningConfig(
          certificateP12: InlineSecret('p12'),
          certificatePassword: InlineSecret('pass1234'),
          provisioningProfiles: [InlineSecret('expired-profile')],
        );

        await expectLater(
          withAppleSigning(
            ctx,
            config,
            (_) async => fail('body must not run for expired profile'),
            host: ShipHost.fake(isMacOS: true),
            homeDirectory: fakeHome,
            now: () => DateTime.utc(2026, 12, 2),
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having(
                  (e) => e.message,
                  'message includes expiry date',
                  contains('2026-01-15T00:00:00.000Z'),
                ),
          ),
        );

        // Must NOT have called create-keychain at all.
        expect(
          commands.where((c) => c.argv.contains('create-keychain')),
          isEmpty,
        );
      },
    );

    test('preserves ExitCode.missingTool and redacts secrets from security '
        'errors', () async {
      final missingCtx = makeContext(
        onCapture: (argv, {workingDirectory, env, stdin}) async =>
            (exitCode: ExitCode.missingTool, stdout: '', stderr: 'no security'),
      );
      const config = AppleSigningConfig(
        certificateP12: InlineSecret('p12'),
        certificatePassword: InlineSecret('TOP_SECRET_P12_PW'),
      );
      await expectLater(
        withAppleSigning(
          missingCtx,
          config,
          (_) async {},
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

      final failCmds = <_RecordedCmd>[];
      final failImportCtx = makeContext(
        commands: failCmds,
        onCapture: (argv, {workingDirectory, env, stdin}) async {
          if (argv[0] == 'security' && argv[1] == 'import') {
            return (
              exitCode: 1,
              stdout: '',
              stderr: 'MAC verification failed for password TOP_SECRET_P12_PW',
            );
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );
      await expectLater(
        withAppleSigning(
          failImportCtx,
          config,
          (_) async {},
          host: ShipHost.fake(isMacOS: true),
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
              .having(
                (e) => e.message,
                'redacts p12 password',
                isNot(contains('TOP_SECRET_P12_PW')),
              )
              .having(
                (e) => e.message,
                'includes <redacted>',
                contains('<redacted>'),
              ),
        ),
      );
      // Keychain was created before import failed, so delete-keychain must run
      // in finally while list-keychains -s was never modified.
      expect(
        failCmds.any(
          (c) => c.argv.first == 'security' && c.argv[1] == 'delete-keychain',
        ),
        isTrue,
      );
      expect(
        failCmds.where(
          (c) =>
              c.argv.first == 'security' &&
              c.argv[1] == 'list-keychains' &&
              c.argv.contains('-s'),
        ),
        isEmpty,
      );
    });
  });
}
