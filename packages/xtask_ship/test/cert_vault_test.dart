import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/cert_vault.dart';
import 'package:xtask_ship/src/crypto.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

typedef _RecordedCmd = ({
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
});

void main() {
  late Directory root;
  late List<String> logs;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_vault_test_');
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

  group('CertMetadata', () {
    test('round-trips toJson/fromJson and normalizes expiresAt to UTC', () {
      final original = CertMetadata(
        id: 'CERT123',
        platform: VaultPlatform.apple,
        kind: VaultEntryKind.appleCertificate,
        identifier: 'com.example.app',
        displayName: 'Apple Distribution: Example Inc.',
        serialNumber: '01AB23CD',
        sha256Fingerprint: 'deadbeef',
        expiresAt: DateTime.utc(2027, 6, 15, 12, 30),
        teamId: 'TEAM123456',
        extra: const {'certificateType': 'DISTRIBUTION'},
      );

      final encoded = original.toJson();
      final decoded = CertMetadata.fromJson(encoded);

      expect(decoded, original);
      expect(decoded.hashCode, original.hashCode);
      expect(decoded.expiresAt?.isUtc, isTrue);
      expect(decoded.extra, const {'certificateType': 'DISTRIBUTION'});
      expect(
        original.copyWith(displayName: 'Updated').displayName,
        'Updated',
      );
    });

    test('parses minimal metadata without optional fields', () {
      final decoded = CertMetadata.fromJson(const {
        'id': 'ks-1',
        'platform': 'android',
        'kind': 'androidKeystore',
        'identifier': 'com.example.android',
        'displayName': 'Upload Keystore',
      });
      expect(decoded.serialNumber, isNull);
      expect(decoded.sha256Fingerprint, isNull);
      expect(decoded.expiresAt, isNull);
      expect(decoded.teamId, isNull);
      expect(decoded.extra, isEmpty);
    });

    test('fromJson strictly rejects malformed fields', () {
      expect(
        () => CertMetadata.fromJson(const {
          'id': '',
          'platform': 'apple',
          'kind': 'appleCertificate',
          'identifier': 'com.example.app',
          'displayName': 'Cert',
        }),
        throwsFormatException,
      );
      expect(
        () => CertMetadata.fromJson(const {
          'id': '1',
          'platform': 'linux',
          'kind': 'appleCertificate',
          'identifier': 'com.example.app',
          'displayName': 'Cert',
        }),
        throwsFormatException,
      );
      expect(
        () => CertMetadata.fromJson(const {
          'id': '1',
          'platform': 'apple',
          'kind': 'bogusKind',
          'identifier': 'com.example.app',
          'displayName': 'Cert',
        }),
        throwsFormatException,
      );
      expect(
        () => CertMetadata.fromJson(const {
          'id': '1',
          'platform': 'apple',
          'kind': 'appleCertificate',
          'identifier': 'com.example.app',
          'displayName': 'Cert',
          'expiresAt': 'not-a-date',
        }),
        throwsFormatException,
      );
      expect(
        () => CertMetadata.fromJson(const {
          'id': '1',
          'platform': 'apple',
          'kind': 'appleCertificate',
          'identifier': 'com.example.app',
          'displayName': 'Cert',
          'extra': {'k': 42},
        }),
        throwsFormatException,
      );
    });
  });

  group('Path helpers & validation', () {
    test('produces deterministic 4-platform paths and idempotent metadata '
        'paths', () {
      expect(
        CertVault.appleCertPath('distribution', 'ABC123'),
        'apple/certs/distribution/ABC123.cer',
      );
      expect(
        CertVault.appleKeyPath('distribution', 'ABC123'),
        'apple/certs/distribution/ABC123.key',
      );
      expect(
        CertVault.appleP12Path('distribution', 'ABC123'),
        'apple/certs/distribution/ABC123.p12',
      );
      expect(
        CertVault.appleProfilePath('ios_app_store', 'com.example.app'),
        'apple/profiles/ios_app_store/com.example.app.mobileprovision',
      );
      expect(
        CertVault.appleProfilePath(
          'mac_app_store',
          'com.example.mac',
          extension: 'provisionprofile',
        ),
        'apple/profiles/mac_app_store/com.example.mac.provisionprofile',
      );
      expect(
        CertVault.androidKeystorePath('com.example.app'),
        'android/keystores/com.example.app/upload.jks',
      );
      expect(
        CertVault.windowsPfxPath('com.example.win'),
        'windows/certs/com.example.win/signing.pfx',
      );
      expect(
        CertVault.metadataPathFor('apple/certs/distribution/ABC123.cer'),
        'apple/certs/distribution/ABC123.cer.meta.json',
      );
      expect(
        CertVault.metadataPathFor(
          'apple/certs/distribution/ABC123.cer.meta.json',
        ),
        'apple/certs/distribution/ABC123.cer.meta.json',
      );
      expect(
        CertVault.fastlaneMatchCertPath(
          'distribution',
          'ID1',
          extension: 'p12',
        ),
        'certs/distribution/ID1.p12',
      );
      expect(
        CertVault.fastlaneMatchProfilePath(
          'appstore',
          'AppStore',
          'com.example.app',
        ),
        'profiles/appstore/AppStore_com.example.app.mobileprovision',
      );
    });

    test('rejects traversal, absolute, backslash, drive, and .git paths', () {
      const badPaths = [
        '',
        '   ',
        '/etc/passwd',
        'apple/certs/',
        '../secret.cer',
        'apple/../../secret.cer',
        './apple/cert.cer',
        '.git/config',
        'apple/.GIT/hooks',
        r'apple\certs\a.cer',
        'C:/Windows/win.ini',
        'apple//certs/a.cer',
        'apple/certs/bad\x00.cer',
      ];
      for (final bad in badPaths) {
        expect(
          () => validateVaultRelativePath(bad),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
          reason: 'should reject `$bad`',
        );
      }

      expect(
        () => CertVault.appleCertPath('../bad', 'id'),
        throwsA(isA<ShipException>()),
      );
      expect(
        () => CertVault.windowsPfxPath('app', name: '.git'),
        throwsA(isA<ShipException>()),
      );
    });
  });

  group('CertVault with MemoryVaultBackend', () {
    test(
      'AES-256-GCM round-trip, wrong passphrase, tampering, and redaction',
      () async {
        final backend = MemoryVaultBackend();
        const passphrase = 'correct-horse-battery-staple';
        final cipher = Aes256GcmCipher(iterations: 1000);
        final vault = CertVault(
          backend: backend,
          passphrase: passphrase,
          cipher: cipher,
        );

        expect('$vault', isNot(contains(passphrase)));
        expect('$vault', contains('<redacted>'));

        final path = CertVault.androidKeystorePath('com.example.app');
        final plaintext = Uint8List.fromList(
          utf8.encode('my-jks-payload-bytes'),
        );
        await vault.writeBytes(path, plaintext);

        // Stored bytes must use the XSHP envelope and never contain plaintext.
        final rawEncrypted = await backend.readEncrypted(path);
        expect(rawEncrypted, isNotNull);
        expect(rawEncrypted!.sublist(0, 4), Aes256GcmCipher.magic);
        expect(
          utf8.decode(rawEncrypted, allowMalformed: true),
          isNot(contains('my-jks-payload')),
        );

        // Round-trip decrypt matches original plaintext.
        final decrypted = await vault.readBytes(path);
        expect(decrypted, plaintext);

        // Wrong passphrase fails cleanly without leaking passphrase.
        final wrongVault = CertVault(
          backend: backend,
          passphrase: 'wrong-passphrase-value',
          cipher: cipher,
        );
        await expectLater(
          () => wrongVault.readBytes(path),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having(
                  (e) => e.message,
                  'message',
                  isNot(contains('wrong-passphrase-value')),
                ),
          ),
        );

        // Tampering with stored ciphertext fails GCM authentication.
        final tampered = Uint8List.fromList(rawEncrypted);
        tampered[tampered.length - 1] ^= 0xff;
        await backend.writeEncrypted(path, tampered);
        await expectLater(
          () => vault.readBytes(path),
          throwsA(isA<ShipException>()),
        );
      },
    );

    test('metadata CRUD, platform filtering, and deleteEntry', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'vault-pass',
        cipher: Aes256GcmCipher(iterations: 500),
      );

      final applePath = CertVault.appleCertPath('distribution', 'A1');
      final androidPath = CertVault.androidKeystorePath('com.example.droid');
      final winPath = CertVault.windowsPfxPath('com.example.win');

      await vault.writeBytes(applePath, Uint8List.fromList([1, 2, 3]));
      await vault.writeMetadata(
        applePath,
        CertMetadata(
          id: 'A1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.ios',
          displayName: 'Apple Dist',
          expiresAt: DateTime.utc(2027),
        ),
      );
      await vault.writeBytes(androidPath, Uint8List.fromList([4, 5, 6]));
      await vault.writeMetadata(
        androidPath,
        CertMetadata(
          id: 'K1',
          platform: VaultPlatform.android,
          kind: VaultEntryKind.androidKeystore,
          identifier: 'com.example.droid',
          displayName: 'Android Upload',
        ),
      );
      await vault.writeBytes(winPath, Uint8List.fromList([7, 8, 9]));
      await vault.writeMetadata(
        winPath,
        CertMetadata(
          id: 'W1',
          platform: VaultPlatform.windows,
          kind: VaultEntryKind.windowsPfx,
          identifier: 'com.example.win',
          displayName: 'Windows PFX',
        ),
      );

      expect((await vault.listMetadata()).length, 3);
      expect(
        (await vault.listMetadata(platform: VaultPlatform.apple)).keys,
        [applePath],
      );
      expect(
        (await vault.listMetadata(prefix: 'windows/')).keys,
        [winPath],
      );

      await vault.deleteEntry(applePath);
      expect(await vault.readBytes(applePath), isNull);
      expect(await vault.readMetadata(applePath), isNull);
      expect((await vault.listMetadata()).length, 2);
    });

    test('reads Fastlane match repos encrypted with PBKDF2-SHA256, base64 '
        'armor, and legacy EVP_BytesToKey MD5', () async {
      final backend = MemoryVaultBackend();
      const passphrase = 'match-password-123';

      final modernCipher = FastlaneMatchCipher();
      final armoredCipher = FastlaneMatchCipher(base64Armor: true);
      final legacyMd5Cipher = FastlaneMatchCipher(
        kdf: FastlaneMatchKdf.evpBytesToKeyMd5,
      );

      final cerPath = CertVault.fastlaneMatchCertPath('distribution', 'CERT9');
      final p12Path = CertVault.fastlaneMatchCertPath(
        'distribution',
        'CERT9',
        extension: 'p12',
      );
      final profilePath = CertVault.fastlaneMatchProfilePath(
        'appstore',
        'AppStore',
        'com.example.app',
      );

      final cerBytes = Uint8List.fromList(utf8.encode('DER-CERT-DATA'));
      final p12Bytes = Uint8List.fromList(utf8.encode('PKCS12-BINARY-DATA'));
      final profBytes = Uint8List.fromList(utf8.encode('MOBILEPROVISION-DATA'));

      await backend.writeEncrypted(
        cerPath,
        modernCipher.encrypt(cerBytes, passphrase),
      );
      await backend.writeEncrypted(
        p12Path,
        armoredCipher.encrypt(p12Bytes, passphrase),
      );
      await backend.writeEncrypted(
        profilePath,
        legacyMd5Cipher.encrypt(profBytes, passphrase),
      );

      final vault = CertVault(
        backend: backend,
        passphrase: passphrase,
        cipher: Aes256GcmCipher(iterations: 500),
      );

      expect(await vault.readFastlaneMatchEntry(cerPath), cerBytes);
      expect(await vault.readFastlaneMatchEntry(p12Path), p12Bytes);
      expect(await vault.readFastlaneMatchEntry(profilePath), profBytes);
      expect(await vault.readFastlaneMatchEntry('certs/missing.cer'), isNull);

      final wrongVault = CertVault(
        backend: backend,
        passphrase: 'wrong-match-pass',
        cipher: Aes256GcmCipher(iterations: 500),
      );
      await expectLater(
        () => wrongVault.readFastlaneMatchEntry(cerPath),
        throwsA(
          isA<ShipException>().having(
            (e) => e.message,
            'message',
            isNot(contains('wrong-match-pass')),
          ),
        ),
      );
    });

    test('auditExpirations categorizes valid, expiringSoon, expired, and '
        'formats aligned table', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'audit-pass',
        cipher: Aes256GcmCipher(iterations: 500),
      );
      final fixedNow = DateTime.utc(2026, 12);

      await vault.writeMetadata(
        CertVault.appleCertPath('distribution', 'EXPIRED'),
        CertMetadata(
          id: 'EXPIRED',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Expired Cert',
          expiresAt: DateTime.utc(2026, 11, 20),
        ),
      );
      await vault.writeMetadata(
        CertVault.appleProfilePath('ios_app_store', 'com.example.app'),
        CertMetadata(
          id: 'SOON',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'Soon Profile',
          expiresAt: DateTime.utc(2026, 12, 15),
        ),
      );
      await vault.writeMetadata(
        CertVault.windowsPfxPath('com.example.win'),
        CertMetadata(
          id: 'VALID',
          platform: VaultPlatform.windows,
          kind: VaultEntryKind.windowsPfx,
          identifier: 'com.example.win',
          displayName: 'Valid PFX',
          expiresAt: DateTime.utc(2027, 12),
        ),
      );
      await vault.writeMetadata(
        CertVault.androidKeystorePath('com.example.android'),
        CertMetadata(
          id: 'NOEXP',
          platform: VaultPlatform.android,
          kind: VaultEntryKind.androidKeystore,
          identifier: 'com.example.android',
          displayName: 'Keystore',
        ),
      );

      final report = await vault.auditExpirations(now: () => fixedNow);

      expect(report.hasIssues, isTrue);
      expect(report.expired.map((f) => f.metadata.id), ['EXPIRED']);
      expect(report.expiringSoon.map((f) => f.metadata.id), ['SOON']);
      expect(report.valid.map((f) => f.metadata.id), ['NOEXP', 'VALID']);
      // Sorted by severity: expired -> expiringSoon -> valid.
      expect(
        report.findings.map((f) => f.status).toList(),
        [
          CertHealthStatus.expired,
          CertHealthStatus.expiringSoon,
          CertHealthStatus.valid,
          CertHealthStatus.valid,
        ],
      );

      final table = report.formatTable();
      expect(table, contains('STATUS'));
      expect(table, contains('EXPIRED'));
      expect(table, contains('EXPIRING'));
      expect(table, contains('VALID'));
      expect(table, contains('com.example.app'));
      expect(table, contains('com.example.win'));
      expect(table, contains('com.example.android'));
      expect(
        CertAuditReport(const []).formatTable(),
        contains('No certificates'),
      );
    });

    test(
      'MemoryVaultBackend refuses writes and commitAndPush when readonly',
      () async {
        final backend = MemoryVaultBackend(readonly: true);
        await expectLater(
          () => backend.writeEncrypted('a.bin', Uint8List.fromList([1])),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
        await expectLater(
          () => backend.delete('a.bin'),
          throwsA(isA<ShipException>()),
        );
        await expectLater(
          () => backend.commitAndPush('msg'),
          throwsA(isA<ShipException>()),
        );
      },
    );
  });

  group('withGitVault & GitVaultBackend', () {
    test('clones with --depth=1 --branch, passes token via GIT_ASKPASS env '
        '(never URL/argv), masks token, and cleans scratch dir', () async {
      final recordedCapture = <_RecordedCmd>[];
      final recordedRun = <_RecordedCmd>[];
      String? capturedScratchRepo;
      String? capturedAskpass;

      final ctx = makeContext(
        env: const {
          'GITHUB_ACTIONS': 'true',
          'VAULT_GIT_TOKEN': 'ghp_super_secret_token_987',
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
              recordedRun.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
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
              recordedCapture.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              if (argv.length >= 2 && argv[0] == 'git' && argv[1] == 'clone') {
                final targetDir = Directory(argv.last)
                  ..createSync(recursive: true);
                // Seed a fake .git directory and one encrypted entry.
                Directory(p.join(targetDir.path, '.git')).createSync();
                File(
                  p.join(targetDir.path, '.git', 'HEAD'),
                ).writeAsStringSync('ref: refs/heads/main\n');
                final appleFile = File(
                  p.join(targetDir.path, 'apple', 'certs', 'dist', 'C1.cer'),
                );
                appleFile.parent.createSync(recursive: true);
                appleFile.writeAsBytesSync([9, 8, 7]);
                capturedAskpass = env?['GIT_ASKPASS'];
              }
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            },
      );

      final result = await withGitVault(
        ctx,
        const GitVaultConfig(
          repositoryUrl: 'https://github.com/org/cert-vault.git',
          branch: 'certs-main',
          gitToken: EnvSecret('VAULT_GIT_TOKEN'),
        ),
        (backend) async {
          capturedScratchRepo = backend.workingTreePath;
          expect(backend.readonly, isTrue);
          expect(await backend.listPaths(), ['apple/certs/dist/C1.cer']);
          expect(
            await backend.readEncrypted('apple/certs/dist/C1.cer'),
            Uint8List.fromList([9, 8, 7]),
          );

          // Readonly mode must refuse writes, deletes, and commitAndPush.
          await expectLater(
            () => backend.writeEncrypted('x.bin', Uint8List.fromList([1])),
            throwsA(
              isA<ShipException>().having(
                (e) => e.exitCode,
                'exitCode',
                ExitCode.invalidFile,
              ),
            ),
          );
          await expectLater(
            () => backend.commitAndPush('should fail'),
            throwsA(
              isA<ShipException>().having(
                (e) => e.exitCode,
                'exitCode',
                ExitCode.invalidFile,
              ),
            ),
          );
          return 'ok';
        },
        host: ShipHost.fake(isLinux: true),
      );

      expect(result, 'ok');

      // Verify CI mask was emitted for the token.
      expect(logs, contains('::add-mask::ghp_super_secret_token_987'));

      // Verify chmod 0700 ran on the askpass helper.
      expect(
        recordedRun.any(
          (cmd) =>
              cmd.argv.length == 3 &&
              cmd.argv[0] == 'chmod' &&
              cmd.argv[1] == '0700',
        ),
        isTrue,
      );

      // Verify git clone argv and env.
      expect(recordedCapture, hasLength(1));
      final clone = recordedCapture.single;
      expect(clone.argv.take(6).toList(), [
        'git',
        'clone',
        '--depth=1',
        '--branch',
        'certs-main',
        '--',
      ]);
      expect(clone.argv[6], 'https://github.com/org/cert-vault.git');
      // Token must NEVER appear in argv!
      expect(
        clone.argv.join(' '),
        isNot(contains('ghp_super_secret_token_987')),
      );
      expect(clone.env?['GIT_TERMINAL_PROMPT'], '0');
      expect(clone.env?['XTASK_GIT_TOKEN'], 'ghp_super_secret_token_987');
      expect(clone.env?['XTASK_GIT_USERNAME'], 'x-access-token');
      expect(capturedAskpass, isNotNull);

      // Scratch directory (both cloned repo & askpass script) must be cleaned.
      expect(Directory(capturedScratchRepo!).existsSync(), isFalse);
      expect(File(capturedAskpass!).existsSync(), isFalse);
    });

    test('wires SSH key via chmod 0600 + GIT_SSH_COMMAND and refuses embedded '
        'HTTPS credentials', () async {
      final recordedCapture = <_RecordedCmd>[];
      final recordedRun = <_RecordedCmd>[];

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
              recordedRun.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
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
              recordedCapture.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              if (argv[0] == 'git' && argv[1] == 'clone') {
                Directory(argv.last).createSync(recursive: true);
              }
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            },
      );

      for (final badUrl in const [
        'https://user:leaked-pass@github.com/org/vault.git',
        'HTTPS://user:leaked-pass@github.com/org/vault.git',
        'Http://token@github.com/org/vault.git',
        'ssh://user:leaked-pass@github.com/org/vault.git',
      ]) {
        await expectLater(
          () => withGitVault(
            ctx,
            GitVaultConfig(repositoryUrl: badUrl),
            (_) async {},
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(
            isA<SecretException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
          reason: 'should refuse embedded credentials in `$badUrl`',
        );
      }

      await withGitVault(
        ctx,
        const GitVaultConfig(
          repositoryUrl: 'git@github.com:org/cert-vault.git',
          sshPrivateKey: InlineSecret('-----BEGIN OPENSSH PRIVATE KEY-----\n'),
        ),
        (_) async {},
        host: ShipHost.fake(isLinux: true),
      );

      expect(
        recordedRun.any(
          (cmd) =>
              cmd.argv.length == 4 &&
              cmd.argv[0] == 'chmod' &&
              cmd.argv[1] == '0600' &&
              cmd.argv[2] == '--' &&
              cmd.argv[3].endsWith('vault_ssh_key'),
        ),
        isTrue,
      );
      final sshCmd = recordedCapture.single.env?['GIT_SSH_COMMAND'] ?? '';
      expect(sshCmd, contains('ssh -i '));
      expect(sshCmd, contains('IdentitiesOnly=yes'));
      expect(sshCmd, contains('BatchMode=yes'));
    });

    test('Windows git_askpass.cmd uses delayed expansion without parentheses '
        'or pipes so metacharacter tokens are safe', () async {
      String? askpassScript;
      final ctx = makeContext(
        env: const {'VAULT_GIT_TOKEN': 'tok&|><^%!)special'},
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
              if (argv[0] == 'git' && argv[1] == 'clone') {
                Directory(argv.last).createSync(recursive: true);
                final askpassPath = env?['GIT_ASKPASS'];
                expect(askpassPath, endsWith('git_askpass.cmd'));
                askpassScript = File(askpassPath!).readAsStringSync();
              }
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            },
      );

      await withGitVault(
        ctx,
        const GitVaultConfig(
          repositoryUrl: 'https://github.com/org/cert-vault.git',
          gitToken: EnvSecret('VAULT_GIT_TOKEN'),
        ),
        (_) async {},
        host: ShipHost.fake(isWindows: true),
      );

      expect(askpassScript, isNotNull);
      expect(askpassScript, contains('setlocal DisableDelayedExpansion'));
      expect(askpassScript, contains('setlocal EnableDelayedExpansion'));
      expect(askpassScript, contains('echo(!XTASK_GIT_TOKEN!'));
      expect(askpassScript, contains('echo(!XTASK_GIT_USERNAME!'));
      expect(askpassScript, contains('goto :user'));
      expect(askpassScript, isNot(contains('%XTASK_GIT_TOKEN%')));
      expect(askpassScript, isNot(contains('%XTASK_GIT_USERNAME%')));
      expect(askpassScript, isNot(contains('findstr')));
      expect(askpassScript, isNot(contains('if %errorlevel%')));
    });

    test('writable GitVaultBackend writes, rejects traversal & symlinks, and '
        'commits & pushes cleanly', () async {
      final gitCommands = <List<String>>[];

      final ctx = makeContext(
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
              gitCommands.add(argv);
              if (argv[0] == 'git' && argv[1] == 'clone') {
                Directory(argv.last).createSync(recursive: true);
                return (exitCode: ExitCode.success, stdout: '', stderr: '');
              }
              if (argv[0] == 'git' && argv[1] == 'status') {
                return (
                  exitCode: ExitCode.success,
                  stdout: 'A  apple/certs/dist/C1.cer\n',
                  stderr: '',
                );
              }
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            },
      );

      await withGitVault(
        ctx,
        const GitVaultConfig(
          repositoryUrl: 'https://github.com/org/cert-vault.git',
          readonly: false,
        ),
        (backend) async {
          await backend.writeEncrypted(
            'apple/certs/dist/C1.cer',
            Uint8List.fromList([1, 2, 3]),
          );
          expect(
            await backend.readEncrypted('apple/certs/dist/C1.cer'),
            Uint8List.fromList([1, 2, 3]),
          );

          // Path traversal & .git access are refused.
          await expectLater(
            () => backend.writeEncrypted(
              '../escape.cer',
              Uint8List.fromList([1]),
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
            () => backend.readEncrypted('.git/config'),
            throwsA(isA<ShipException>()),
          );

          // Symlink inside repo is refused and skipped by listPaths.
          final outside = File(p.join(root.path, 'outside.txt'))
            ..writeAsStringSync('nope');
          Link(
            p.join(backend.workingTreePath, 'escape_link.cer'),
          ).createSync(outside.path);
          expect(await backend.listPaths(), ['apple/certs/dist/C1.cer']);
          await expectLater(
            () => backend.readEncrypted('escape_link.cer'),
            throwsA(
              isA<ShipException>().having(
                (e) => e.exitCode,
                'exitCode',
                ExitCode.invalidFile,
              ),
            ),
          );

          await backend.commitAndPush('sync certs');
        },
        host: ShipHost.fake(isLinux: true),
      );

      expect(gitCommands[1], ['git', 'add', '-A']);
      expect(gitCommands[2], ['git', 'status', '--porcelain']);
      expect(gitCommands[3], [
        'git',
        '-c',
        'user.name=xtask-ship',
        '-c',
        'user.email=xtask-ship@users.noreply.github.com',
        'commit',
        '-m',
        'sync certs',
      ]);
      expect(gitCommands[4], ['git', 'push', 'origin', 'main']);
    });

    test(
      'commitAndPush skips commit and push when working tree is clean',
      () async {
        final gitCommands = <List<String>>[];
        final ctx = makeContext(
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
                gitCommands.add(argv);
                if (argv[0] == 'git' && argv[1] == 'clone') {
                  Directory(argv.last).createSync(recursive: true);
                }
                return (exitCode: ExitCode.success, stdout: '', stderr: '');
              },
        );

        await withGitVault(
          ctx,
          const GitVaultConfig(
            repositoryUrl: 'https://github.com/org/cert-vault.git',
            readonly: false,
          ),
          (backend) => backend.commitAndPush('no-op sync'),
          host: ShipHost.fake(isLinux: true),
        );

        expect(gitCommands.map((c) => c[1]).toList(), [
          'clone',
          'add',
          'status',
        ]);
      },
    );

    test('preserves ExitCode.missingTool when git is unavailable and redacts '
        'token from git stderr', () async {
      final missingGitCtx = makeContext(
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
              exitCode: ExitCode.missingTool,
              stdout: '',
              stderr: 'git: not found',
            ),
      );

      await expectLater(
        () => withGitVault(
          missingGitCtx,
          const GitVaultConfig(
            repositoryUrl: 'https://github.com/org/cert-vault.git',
          ),
          (_) async {},
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );

      final failingAuthCtx = makeContext(
        env: const {'GIT_TOK': 'secret-tok-xyz'},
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
              exitCode: 128,
              stdout: '',
              stderr: 'fatal: auth failed for secret-tok-xyz',
            ),
      );

      await expectLater(
        () => withGitVault(
          failingAuthCtx,
          const GitVaultConfig(
            repositoryUrl: 'https://github.com/org/cert-vault.git',
            gitToken: EnvSecret('GIT_TOK'),
          ),
          (_) async {},
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.message, 'message', contains('<redacted>'))
              .having(
                (e) => e.message,
                'message',
                isNot(contains('secret-tok-xyz')),
              ),
        ),
      );
    });
  });
}
