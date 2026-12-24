import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xtask/testing.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/crypto/rsa.dart' show RsaPrivateKey;
import 'package:xtask_ship/src/vault/backend.dart' show MemoryVaultBackend;
import 'package:xtask_ship/src/zip/model.dart' show ZipException;
import 'package:xtask_ship/src/zip/reader.dart' show ZipReader;
import 'package:xtask_ship/xtask_ship.dart';

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_verb_');
  });

  tearDown(() => root.deleteSync(recursive: true));

  group('shipVerb', () {
    test('answers 0 when the body returns', () async {
      final recording = RecordingVerbContext(root: root.path);
      var ran = false;
      final verb = shipVerb('mine', (_) async => ran = true);

      expect(await verb(recording.context), ExitCode.success);
      expect(ran, isTrue);
      expect(recording.logged, isEmpty);
    });

    for (final code in [
      ExitCode.taskFailed,
      ExitCode.invalidFile,
      ExitCode.missingTool,
      ExitCode.continuationFailed,
    ]) {
      test('logs a ShipException and answers its exit code $code', () async {
        final recording = RecordingVerbContext(root: root.path);
        final verb = shipVerb(
          'mine',
          (_) async => throw ShipException('no', exitCode: code),
        );

        expect(await verb(recording.context), code);
        expect(recording.logged, ['no']);
      });
    }

    for (final (what, read, message) in [
      (
        'a key',
        () => RsaPrivateKey.fromPem('not a key'),
        isA<CryptoException>(),
      ),
      (
        'an archive',
        () => ZipReader.fromBytes(Uint8List(3)),
        isA<ZipException>(),
      ),
    ]) {
      test('reports $what that cannot be read as an invalid file', () async {
        final recording = RecordingVerbContext(root: root.path);
        final verb = shipVerb('mine', (_) async => read());

        expect(read, throwsA(message));
        expect(await verb(recording.context), ExitCode.invalidFile);
        expect(recording.logged, hasLength(1));
      });
    }

    test('lets any other error out, so a bug stays visible', () async {
      final recording = RecordingVerbContext(root: root.path);
      final verb = shipVerb('mine', (_) async => throw StateError('broken'));

      await expectLater(verb(recording.context), throwsStateError);
      expect(recording.logged, isEmpty);
    });

    test('hands the body the arguments it may take', () async {
      final recording = RecordingVerbContext(root: root.path, args: ['a']);
      List<String>? read;
      final verb = shipVerb(
        'mine',
        maxArguments: 1,
        (context) async => read = context.args,
      );

      expect(await verb(recording.context), ExitCode.success);
      expect(read, ['a']);
    });

    test('refuses more arguments than the verb may take', () async {
      final recording = RecordingVerbContext(root: root.path, args: ['a', 'b']);
      var ran = false;
      final verb = shipVerb('mine', maxArguments: 1, (_) async => ran = true);

      expect(await verb(recording.context), ExitCode.invalidFile);
      expect(ran, isFalse);
      expect(
        recording.logged.single,
        'mine takes at most 1 positional CLI argument, got 2',
      );
    });
  });

  group('an argument a verb does not take', () {
    final mac = ShipHost.fake(isMacOS: true);
    final windows = ShipHost.fake(isWindows: true);
    const ios = AppleApp(
      bundleId: 'com.example.app',
      teamId: 'TEAM123456',
      platform: ApplePlatform.ios,
    );
    const macos = AppleApp(
      bundleId: 'com.example.app',
      teamId: 'TEAM123456',
      platform: ApplePlatform.macos,
    );
    const android = AndroidApp(packageName: 'com.example.app');

    const ascKey = AscApiKey.env();
    final certs = CertSyncConfig.backend(
      backend: MemoryVaultBackend(),
      passphrase: const InlineSecret('pass'),
    );
    final verbs = <String, Verb>{
      'certsSync': certsSync(certs),
      'certsCheck': certsCheck(
        CertCheckConfig.backend(
          backend: MemoryVaultBackend(),
          passphrase: const InlineSecret('pass'),
        ),
      ),
      'appStoreUpload': appStoreUpload(
        ios,
        artifactPath: 'app.ipa',
        ascApiKey: ascKey,
        host: mac,
      ),
      'appleBuildIpa': appleBuildIpa(ios, host: mac),
      'appleBuildMacosPkg': appleBuildMacosPkg(
        macos,
        outputPkgPath: 'app.pkg',
        installerIdentity: 'Installer',
        host: mac,
      ),
      'appleBuildMacosArchive': appleBuildMacosArchive(
        macos,
        outputPath: 'app.zip',
        sign: const MacosSignOptions(signingIdentity: 'Developer ID'),
        host: mac,
      ),
      'appleNotarize': appleNotarize(
        'app.dmg',
        const NotarizationOptions(keychainProfile: 'p'),
        host: mac,
      ),
      'androidBuildBundle': androidBuildBundle(android),
      'androidBuildApk': androidBuildApk(android),
      'googlePlayUpload': googlePlayUpload(
        target: const GooglePlayTarget(
          packageName: 'com.example.app',
          auth: OAuthTokenPlayAuth(InlineSecret('token')),
        ),
        bundlePath: 'app.aab',
      ),
      'windowsBuildMsix': windowsBuildMsix(
        config: const MsixConfig(
          identityName: 'Example.App',
          publisher: 'CN=Example',
          publisherDisplayName: 'Example',
          displayName: 'Example',
          executable: 'app.exe',
        ),
        outputPath: 'app.msix',
        host: windows,
      ),
      'windowsBuildInstaller': windowsBuildInstaller(
        installer: const InnoSetupConfig(
          scriptPath: 'app.iss',
          outputPath: 'setup.exe',
        ),
        host: windows,
      ),
      'microsoftStoreUpload': microsoftStoreUpload(
        target: const MicrosoftStoreTarget(
          applicationId: '9APP',
          auth: MicrosoftStoreAuth(
            tenantId: InlineSecret('tenant'),
            clientId: InlineSecret('client'),
            clientSecret: InlineSecret('secret'),
          ),
        ),
        packagePath: 'app.msix',
      ),
      'microsoftStoreCliUpload': microsoftStoreCliUpload(inputPath: 'a.msix'),
      'directReleaseUpload': directReleaseUpload(
        const DirectReleaseConfig(tag: 'v1', assets: ['app.exe']),
      ),
    };

    for (final MapEntry(key: name, value: verb) in verbs.entries) {
      test('is refused with 2 by $name before anything is started', () async {
        final recording = RecordingVerbContext(
          root: root.path,
          args: ['other.msix'],
        );

        expect(await verb(recording.context), ExitCode.invalidFile);
        expect(recording.logged, hasLength(1));
        expect(recording.logged.single, contains(name));
        expect(recording.logged.single, contains('positional CLI argument'));
        expect(recording.calls, isEmpty);
      });
    }

    test('is refused with 2 by appleDevicesRegister past its one', () async {
      final recording = RecordingVerbContext(
        root: root.path,
        args: ['devices.txt', 'other.txt'],
      );
      final verb = appleDevicesRegister(
        const AppleDevicesRegisterConfig(ascApiKey: ascKey),
      );

      expect(await verb(recording.context), ExitCode.invalidFile);
      expect(recording.logged, [
        'appleDevicesRegister takes at most 1 positional CLI argument, got 2',
      ]);
      expect(recording.calls, isEmpty);
    });
  });
}
