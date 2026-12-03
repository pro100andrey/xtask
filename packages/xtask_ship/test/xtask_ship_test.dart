import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

void main() {
  group('xtask_ship barrel exports & cross-module integration', () {
    test('registers all release verbs cleanly from barrel import', () {
      const appleApp = AppleApp(
        bundleId: 'com.example.demo',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        ascApiKey: AscApiKey.env(),
      );
      const androidApp = AndroidApp(
        packageName: 'com.example.demo',
        keystore: AndroidKeystoreConfig.env(),
      );
      const playTarget = GooglePlayTarget(
        packageName: 'com.example.demo',
        auth: ServiceAccountPlayAuth.env(),
      );
      const msixConfig = MsixConfig(
        identityName: 'Example.Demo',
        publisher: 'CN=00000000-0000-0000-0000-000000000000',
        displayName: 'Demo',
        publisherDisplayName: 'Example',
        executable: 'demo.exe',
      );
      const storeTarget = MicrosoftStoreTarget(applicationId: '9NBLGGH4R315');
      const directConfig = DirectReleaseConfig(
        tag: 'v1.0.0',
        assets: ['dist/demo.zip'],
      );
      final backend = MemoryVaultBackend();
      final syncConfig = CertSyncConfig.backend(
        backend: backend,
        passphrase: const InlineSecret('vault-passphrase'),
      );
      final checkConfig = CertCheckConfig.backend(
        backend: backend,
        passphrase: const InlineSecret('vault-passphrase'),
      );

      const sharedDefines = <String, String>{'ENV': 'prod', 'FLAVOR': 'main'};
      const sharedDefineFiles = <String>['config/prod.json'];

      final verbs = <String, Verb>{
        'apple-ipa': appleBuildIpa(
          appleApp,
          dartDefines: sharedDefines,
          dartDefineFromFile: sharedDefineFiles,
        ),
        'apple-pkg': appleBuildMacosPkg(
          appleApp,
          outputPkgPath: 'build/demo.pkg',
        ),
        'apple-dmg': appleBuildMacosDmg(appleApp, outputPath: 'build/demo.dmg'),
        'apple-notarize': appleNotarize(
          'build/demo.dmg',
          const NotarizationOptions(ascApiKey: AscApiKey.env()),
        ),
        'apple-upload': appStoreUpload(
          appleApp,
          artifactPath: 'build/demo.ipa',
        ),
        'android-aab': androidBuildBundle(
          androidApp,
          dartDefines: sharedDefines,
          dartDefineFromFile: sharedDefineFiles,
        ),
        'android-apk': androidBuildApk(
          androidApp,
          dartDefines: sharedDefines,
          dartDefineFromFile: sharedDefineFiles,
        ),
        'play-upload': googlePlayUpload(
          target: playTarget,
          bundlePath: 'build/demo.aab',
        ),
        'windows-msix': windowsBuildMsix(
          config: msixConfig,
          outputPath: 'build/demo.msix',
          dartDefines: sharedDefines,
          dartDefineFromFile: sharedDefineFiles,
        ),
        'windows-installer': windowsBuildInstaller(
          installer: const InnoSetupConfig(
            scriptPath: 'windows/setup.iss',
            outputPath: 'build/setup.exe',
          ),
        ),
        'ms-store-upload': microsoftStoreUpload(
          target: storeTarget,
          packagePath: 'build/demo.msix',
        ),
        'ms-store-cli': microsoftStoreCliUpload(inputPath: 'build/demo.msix'),
        'direct-release': directReleaseUpload(directConfig),
        'certs-sync': certsSync(syncConfig),
        'certs-check': certsCheck(checkConfig),
        'devices-register': appleDevicesRegister(
          const AppleDevicesRegisterConfig(ascApiKey: AscApiKey.env()),
        ),
      };

      expect(verbs, hasLength(16));
    });

    test('chains version, release notes, ZIP, crypto vault, and MSIX manifest '
        'end-to-end', () async {
      final root = Directory.systemTemp.createTempSync('xtask_ship_barrel_');
      addTearDown(() => root.deleteSync(recursive: true));

      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('''
name: demo_app
version: 2.3.4+56
''');
      File(p.join(root.path, 'CHANGELOG.md')).writeAsStringSync('''
# Changelog

## 2.3.4

- Unified release pipeline.
''');

      final ctx = VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: (_) {},
        start: (_, {workingDirectory}) async => ExitCode.success,
      );

      final appVersion = await resolveAppVersion(ctx);
      expect(appVersion.iosShortVersion, '2.3.4');
      expect(appVersion.iosBundleVersion, '56');
      expect(appVersion.androidVersionCode, 56);
      expect(appVersion.msixStoreVersion, '2.3.4.0');
      expect(appVersion.msixSideloadVersion, '2.3.4.56');

      final notes = await loadReleaseNotes(
        ctx,
        const ChangelogReleaseNotes(),
        version: '$appVersion',
      );
      expect(
        validateReleaseNotes(
          notes,
          maxChars: googlePlayReleaseNotesMaxChars,
          storeName: 'Google Play',
        ),
        isEmpty,
      );
      expect(googlePlayReleaseNotesMaxChars, 500);
      expect(appStoreReleaseNotesMaxChars, 4000);
      expect(microsoftStoreReleaseNotesMaxChars, 1500);
      expect(maxRetryAfterSeconds, 365 * 86400);
      expect(defaultMaxEntryUncompressedBytes, 256 * 1024 * 1024);
      expect(defaultMaxTotalUncompressedBytes, 1024 * 1024 * 1024);

      // Parse XML plist & provisioning profile via barrel exports.
      const profileXml = '''
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>UUID</key><string>11111111-2222-3333-4444-555555555555</string>
  <key>Name</key><string>Demo AppStore</string>
  <key>TeamIdentifier</key><array><string>TEAM123456</string></array>
  <key>ExpirationDate</key><date>2099-01-01T00:00:00Z</date>
  <key>Entitlements</key>
  <dict>
    <key>application-identifier</key>
    <string>TEAM123456.com.example.demo</string>
  </dict>
</dict>
</plist>
''';
      final parsedPlist =
          parsePlistBytes(Uint8List.fromList(utf8.encode(profileXml)))!
              as Map<String, Object?>;
      expect(parsedPlist['Name'], 'Demo AppStore');
      expect(
        (parsePlistXml(profileXml)! as Map<String, Object?>)['UUID'],
        '11111111-2222-3333-4444-555555555555',
      );
      final profileInfo = parseProvisioningProfilePlist(profileXml);
      expect(profileInfo.uuid, '11111111-2222-3333-4444-555555555555');
      expect(profileInfo.matchesBundleId('com.example.demo'), isTrue);

      // Binary bplist00 minimal single-boolean fixture via barrel export.
      final bplistTrailer = Uint8List(32)
        ..[6] = 1
        ..[7] = 1;
      ByteData.sublistView(bplistTrailer)
        ..setUint64(8, 1)
        ..setUint64(16, 0)
        ..setUint64(24, 9);
      final minimalBplist = Uint8List.fromList([
        ...ascii.encode('bplist00'),
        0x09, // true at offset 8
        0x08, // offset table entry 0 -> 8
        ...bplistTrailer,
      ]);
      expect(parseBinaryPlist(minimalBplist), isTrue);
      expect(parsePlistBytes(minimalBplist), isTrue);

      // FastlaneMatchV2Cipher & const FastlaneMatchCipher.legacyV1() round-trip
      // via barrel exports.
      final v2Cipher = FastlaneMatchV2Cipher(iterations: 200);
      final v2Sealed = v2Cipher.encrypt(
        Uint8List.fromList(utf8.encode('match-v2-cert')),
        'match-pass',
      );
      expect(
        utf8.decode(v2Cipher.decrypt(v2Sealed, 'match-pass')),
        'match-v2-cert',
      );
      const v1Cipher = FastlaneMatchCipher.legacyV1();
      final v1Sealed = v1Cipher.encrypt(
        Uint8List.fromList(utf8.encode('match-v1-cert')),
        'match-pass',
      );
      expect(
        utf8.decode(v1Cipher.decrypt(v1Sealed, 'match-pass')),
        'match-v1-cert',
      );

      // Build a minimal MSIX ZIP via ZipWriter and verify via
      // verifyWindowsArtifact.
      const msixConfig = MsixConfig(
        identityName: 'Example.Demo',
        publisher: 'CN=11111111-2222-3333-4444-555555555555',
        displayName: 'Demo App',
        publisherDisplayName: 'Example Corp',
        executable: 'demo.exe',
      );
      final manifestXml = generateAppxManifestXml(msixConfig, appVersion);
      final msixFile = File(p.join(root.path, 'demo.msix'));
      writeZipFile(msixFile, [
        ZipEntry(
          name: 'AppxManifest.xml',
          bytes: Uint8List.fromList(utf8.encode(manifestXml)),
        ),
      ]);
      final info = await verifyWindowsArtifact(
        ctx,
        'demo.msix',
        expectedMsix: msixConfig,
        expectedVersion: appVersion,
      );
      expect(info.identityName, 'Example.Demo');
      expect(info.version, '2.3.4.0');

      // Store and audit an encrypted entry in CertVault with Aes256GcmCipher.
      final backend = MemoryVaultBackend();
      final passphrase = generateSecurePassword();
      final vault = CertVault(
        backend: backend,
        passphrase: passphrase,
        cipher: Aes256GcmCipher(iterations: 1000),
      );
      final entryPath = CertVault.appleP12Path('distribution', 'dist-key');
      final secretBytes = Uint8List.fromList(utf8.encode('p12-payload'));
      await vault.writeBytes(entryPath, secretBytes);
      await vault.writeMetadata(
        entryPath,
        CertMetadata(
          id: 'dist-key',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.applePrivateKey,
          identifier: 'com.example.demo',
          displayName: 'Demo Distribution Key',
          expiresAt: DateTime.utc(2099),
        ),
      );
      final roundTripped = await vault.readBytes(entryPath);
      expect(roundTripped, secretBytes);

      final audit = await vault.auditExpirations(
        now: () => DateTime.utc(2026, 12, 2),
      );
      expect(audit.hasIssues, isFalse);
      expect(audit.valid, hasLength(1));
      expect(audit.invalid, isEmpty);

      // Verify CertHealthStatus.invalid reporting via CertAuditReport.
      final invalidReport = CertAuditReport([
        ...audit.findings,
        CertAuditFinding(
          path: 'asc://profiles/PROF_INVALID',
          metadata: CertMetadata(
            id: 'PROF_INVALID',
            platform: VaultPlatform.apple,
            kind: VaultEntryKind.appleProfile,
            identifier: 'com.example.demo',
            displayName: 'Invalid Profile',
            expiresAt: DateTime.utc(2099),
          ),
          status: CertHealthStatus.invalid,
          remaining: const Duration(days: 300),
        ),
      ]);
      expect(invalidReport.hasIssues, isTrue);
      expect(invalidReport.valid, hasLength(1));
      expect(invalidReport.invalid, hasLength(1));
      expect(invalidReport.formatTable(), contains('INVALID'));
    });
  });
}
