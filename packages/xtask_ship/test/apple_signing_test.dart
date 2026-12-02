import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/apple_config.dart';
import 'package:xtask_ship/src/apple_signing.dart';
import 'package:xtask_ship/src/asc_auth.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

typedef _RecordedCmd = ({
  String kind,
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
  String? stdin,
});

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
    bool Function()? isInterrupted,
    Future<void>? interrupted,
  }) => VerbContext(
    args: const [],
    env: env,
    root: tempRoot.path,
    workingDirectory: tempRoot.path,
    log: (logs ?? <String>[]).add,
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
        }) => '/usr/bin/$name',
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

  group('inspectProvisioningProfile', () {
    test(
      'pipes security cms -D stdout into plutil stdin without a shell',
      () async {
        final profileFile = File(p.join(tempRoot.path, 'app.mobileprovision'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        final commands = <_RecordedCmd>[];
        const fakePlistXml = '<plist><dict><key>UUID</key></dict></plist>';
        final ctx = makeContext(
          commands: commands,
          onCapture: (argv, {workingDirectory, env, stdin}) async {
            if (argv.first == 'security') {
              return (exitCode: 0, stdout: fakePlistXml, stderr: '');
            }
            if (argv.first == 'plutil') {
              expect(stdin, fakePlistXml);
              return (exitCode: 0, stdout: _profileJson(), stderr: '');
            }
            return (exitCode: 1, stdout: '', stderr: 'unexpected');
          },
        );

        final info = await inspectProvisioningProfile(ctx, profileFile);
        expect(info.uuid, '11111111-2222-3333-4444-555555555555');
        expect(commands, hasLength(2));
        expect(commands[0].argv, [
          'security',
          'cms',
          '-D',
          '-i',
          profileFile.path,
        ]);
        expect(commands[1].argv, [
          'plutil',
          '-convert',
          'json',
          '-o',
          '-',
          '-',
        ]);
        expect(commands[1].stdin, fakePlistXml);
      },
    );

    test(
      'preserves ExitCode.missingTool when security or plutil is absent',
      () async {
        final profileFile = File(p.join(tempRoot.path, 'app.mobileprovision'))
          ..writeAsBytesSync(const [1, 2, 3]);
        final missingSecurity = makeContext(
          onCapture: (argv, {workingDirectory, env, stdin}) async =>
              (exitCode: ExitCode.missingTool, stdout: '', stderr: 'not found'),
        );
        await expectLater(
          inspectProvisioningProfile(missingSecurity, profileFile),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.missingTool,
            ),
          ),
        );

        final missingPlutil = makeContext(
          onCapture: (argv, {workingDirectory, env, stdin}) async {
            if (argv.first == 'security') {
              return (exitCode: 0, stdout: '<plist/>', stderr: '');
            }
            return (
              exitCode: ExitCode.missingTool,
              stdout: '',
              stderr: 'not found',
            );
          },
        );
        await expectLater(
          inspectProvisioningProfile(missingPlutil, profileFile),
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
    test('parses indented quoted macOS keychain list', () {
      const output = '''
    "/Users/ci/Library/Keychains/login.keychain-db"
    "/Library/Keychains/System.keychain"
    "/Users/ci/Library/Keychains/login.keychain-db"
''';
      expect(parseKeychainSearchList(output), [
        '/Users/ci/Library/Keychains/login.keychain-db',
        '/Library/Keychains/System.keychain',
      ]);
    });

    test('maps every AppleExportMethod to Xcode 15.4+ plist strings and '
        'strictly escapes XML entities', () {
      final expectedMethods = {
        AppleExportMethod.appStoreConnect: 'app-store-connect',
        AppleExportMethod.adHoc: 'ad-hoc',
        AppleExportMethod.development: 'development',
        AppleExportMethod.enterprise: 'enterprise',
        AppleExportMethod.developerId: 'developer-id',
        AppleExportMethod.macApplication: 'mac-application',
      };

      for (final MapEntry(key: method, value: expected)
          in expectedMethods.entries) {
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
        ),
        throwsArgumentError,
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
              ExitCode.taskFailed,
            ),
          ),
        );
      }
      expect(commands, isEmpty);
    });

    test('creates ephemeral keychain, imports p12+WWDR, installs profiles to '
        'Xcode 16+ & legacy dirs preserving pre-existing profiles, writes '
        'p8, masks secrets, and cleans up completely', () async {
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
            return (exitCode: 0, stdout: '<plist/>', stderr: '');
          }
          if (argv[0] == 'plutil') {
            return (
              exitCode: 0,
              stdout: _profileJson(uuid: profileUuid),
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
      const apiKey = AscApiKey(
        keyId: InlineSecret('2X9R4HXF34'),
        issuerId: InlineSecret('issuer-uuid-1'),
        privateKey: InlineSecret(
          '-----BEGIN PRIVATE KEY-----\n'
          'SECRET_LINE_ABC\n'
          '-----END PRIVATE KEY-----',
        ),
      );

      late String capturedKeychainPath;
      late String capturedP8Path;
      late String scratchDirPath;

      final value = await withAppleSigning(
        ctx,
        config,
        (session) async {
          capturedKeychainPath = session.keychainPath;
          scratchDirPath = p.dirname(session.keychainPath);
          capturedP8Path = session.p8KeyFile!.path;

          expect(session.teamId, 'TEAM123456');
          expect(session.signingIdentity, config.signingIdentity);
          expect(session.installerIdentity, config.installerIdentity);
          expect(session.profiles, hasLength(1));
          expect(session.profiles.single.uuid, profileUuid);
          expect(session.p8KeyFile!.existsSync(), isTrue);
          expect(p.basename(capturedP8Path), 'AuthKey_2X9R4HXF34.p8');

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
        ascApiKey: apiKey,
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
      expect(File(capturedP8Path).existsSync(), isFalse);

      // CI masks emitted for p12 password, .p8 key, and ephemeral keychain.
      expect(logs, contains('::add-mask::p12-secret-password'));
      expect(logs, contains('::add-mask::SECRET_LINE_ABC'));
      final maskCount = logs
          .where((line) => line.startsWith('::add-mask::'))
          .length;
      expect(maskCount, greaterThanOrEqualTo(3));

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

      // Verify p12 import flags
      final p12Import = securityCmds[4];
      expect(p12Import, containsAllInOrder(['-f', 'pkcs12']));
      expect(p12Import, containsAllInOrder(['-T', '/usr/bin/codesign']));
      expect(p12Import, containsAllInOrder(['-T', '/usr/bin/security']));
      expect(p12Import, containsAllInOrder(['-T', '/usr/bin/productsign']));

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

    test('always cleans up keychain, search list, and newly installed profiles '
        'when body throws or is interrupted', () async {
      const profileUuid = '99999999-8888-7777-6666-555555555555';
      final commands = <_RecordedCmd>[];
      var interrupted = false;
      final interruptCompleter = Completer<void>();

      final ctx = makeContext(
        commands: commands,
        isInterrupted: () => interrupted,
        interrupted: interruptCompleter.future,
        onCapture: (argv, {workingDirectory, env, stdin}) async {
          if (argv[0] == 'security' && argv[1] == 'cms') {
            return (exitCode: 0, stdout: '<plist/>', stderr: '');
          }
          if (argv[0] == 'plutil') {
            return (
              exitCode: 0,
              stdout: _profileJson(uuid: profileUuid),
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
          ctx,
          config,
          (session) {
            installedPaths = session.installedProfilePaths;
            kcPath = session.keychainPath;
            expect(installedPaths, hasLength(2));
            for (final path in installedPaths) {
              expect(File(path).existsSync(), isTrue);
            }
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

      // Both newly installed profile files (Xcode 16+ and legacy) removed.
      for (final path in installedPaths) {
        expect(File(path).existsSync(), isFalse);
      }

      // Search list restored and keychain deleted even after interrupt + throw.
      final securityCmds = commands
          .where((c) => c.argv.first == 'security')
          .map((c) => c.argv)
          .toList();
      expect(securityCmds[securityCmds.length - 2], [
        'security',
        'list-keychains',
        '-d',
        'user',
        '-s',
        '/Users/ci/Library/Keychains/login.keychain-db',
      ]);
      expect(securityCmds.last, ['security', 'delete-keychain', kcPath]);
    });

    test(
      'refuses expired provisioning profiles before modifying keychains',
      () async {
        final commands = <_RecordedCmd>[];
        final ctx = makeContext(
          commands: commands,
          onCapture: (argv, {workingDirectory, env, stdin}) async {
            if (argv[0] == 'security' && argv[1] == 'cms') {
              return (exitCode: 0, stdout: '<plist/>', stderr: '');
            }
            if (argv[0] == 'plutil') {
              return (
                exitCode: 0,
                stdout: _profileJson(expirationDate: '2026-01-15T00:00:00Z'),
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
