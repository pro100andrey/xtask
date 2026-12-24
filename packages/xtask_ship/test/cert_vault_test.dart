import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/common/errors.dart';
import 'package:xtask_ship/src/common/platform.dart';
import 'package:xtask_ship/src/common/secret.dart';
import 'package:xtask_ship/src/crypto/kdf.dart';
import 'package:xtask_ship/src/crypto/vault_cipher.dart';
import 'package:xtask_ship/src/vault/audit.dart';
import 'package:xtask_ship/src/vault/backend.dart';
import 'package:xtask_ship/src/vault/git_backend.dart';
import 'package:xtask_ship/src/vault/metadata.dart';
import 'package:xtask_ship/src/vault/paths.dart';
import 'package:xtask_ship/src/vault/vault.dart';

import 'support/verb_context.dart';

typedef _RecordedCmd = ({
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
});

/// The fake of the machine the test runs on, for what touches its disk: paths
/// there are its own.
ShipHost thisHost() => ShipHost.fake(
  isWindows: Platform.isWindows,
  isLinux: !Platform.isWindows,
);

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
  }) => testContext(
    root: root.path,
    env: env,
    logs: logs,
    isInterrupted: isInterrupted,
    script: answerWith(
      startWith: startWith,
      collectWith: collectWith,
    ),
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
    });

    test('rejects traversal, absolute, backslash, drive, .git, NTFS trailing '
        'dot/space, and Windows 8.3 git~1 paths', () {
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
        '.git./config',
        'apple/.git /hooks',
        'git~1/config',
        'apple/GIT~1/hooks',
        'apple/certs/foo.',
        'apple/certs/foo ',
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
      expect(
        () => CertVault.windowsPfxPath('app', name: 'git~1'),
        throwsA(isA<ShipException>()),
      );
      expect(
        () => CertVault.windowsPfxPath('app', name: 'cert.'),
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
        final format = VaultFormat(iterations: 1000);
        final vault = CertVault(
          backend: backend,
          passphrase: passphrase,
          format: format,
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
        expect(rawEncrypted!.sublist(0, 4), VaultFormat.fileMagic);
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
          format: format,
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
          () => CertVault(
            backend: backend,
            passphrase: passphrase,
            format: format,
          ).readBytes(path),
          throwsA(isA<ShipException>()),
        );
      },
    );

    test('one PBKDF2 for a vault, however many files and calls', () async {
      var derivations = 0;
      VaultFormat counting() => VaultFormat(
        iterations: 1,
        deriveMasterKey:
            (password, salt, {required iterations, required keyLength}) {
              derivations++;
              return pbkdf2HmacSha256(
                password,
                salt,
                iterations: iterations,
                keyLength: keyLength,
              );
            },
      );
      final backend = MemoryVaultBackend();
      final paths = [for (var i = 0; i < 10; i++) 'apple/certs/d/$i.cer'];
      final writer = CertVault(
        backend: backend,
        passphrase: 'p',
        format: counting(),
      );
      // At once, into a vault without a header yet.
      await Future.wait([
        for (final path in paths)
          writer.writeBytes(path, Uint8List.fromList([1])),
      ]);
      expect(derivations, 1);

      derivations = 0;
      final reader = CertVault(
        backend: backend,
        passphrase: 'p',
        format: counting(),
      );
      await reader.verifyPassphrase();
      await Future.wait([for (final path in paths) reader.readBytes(path)]);
      await reader.writeBytes(paths.first, Uint8List.fromList([2]));
      expect(derivations, 1);
    });

    test('swapped files are refused, and so are swapped metadata', () async {
      final backend = MemoryVaultBackend();
      CertVault open() => CertVault(
        backend: backend,
        passphrase: 'p',
        format: VaultFormat(iterations: 1),
      );
      final writer = open();
      const a = 'apple/certs/d/a.cer';
      const b = 'apple/certs/d/b.cer';
      for (final path in [a, b]) {
        await writer.writeBytes(path, Uint8List.fromList(utf8.encode(path)));
        await writer.writeBytes(
          '$path.meta.json',
          Uint8List.fromList(utf8.encode(path)),
        );
      }
      for (final suffix in ['', '.meta.json']) {
        await backend.writeEncrypted(
          '$a$suffix',
          (await backend.readEncrypted('$b$suffix'))!,
        );
        await expectLater(
          () => open().readBytes('$a$suffix'),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having((e) => e.message, 'message', contains('another path')),
          ),
        );
      }
    });

    test('an altered, weakened or missing header is refused for reads and '
        'writes alike', () async {
      final backend = MemoryVaultBackend();
      CertVault open([String passphrase = 'p']) => CertVault(
        backend: backend,
        passphrase: passphrase,
        format: VaultFormat(iterations: 500),
      );
      const path = 'apple/certs/d/a.cer';
      await open().writeBytes(path, Uint8List.fromList([1]));
      final header = (await backend.readEncrypted(VaultFormat.headerPath))!;
      final stored = backend.entries;

      Future<void> refused(String text, [String passphrase = 'p']) async {
        final matcher = throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'message', contains(text)),
        );
        await expectLater(open(passphrase).verifyPassphrase, matcher);
        await expectLater(() => open(passphrase).readBytes(path), matcher);
        await expectLater(
          () => open(passphrase).writeBytes(
            'apple/certs/d/new.cer',
            Uint8List.fromList([2]),
          ),
          matcher,
        );
        await expectLater(open(passphrase).listMetadata(), completes);
      }

      await refused('wrong passphrase', 'not-p');
      // Salt.
      await backend.writeEncrypted(
        VaultFormat.headerPath,
        Uint8List.fromList(header)..[9] ^= 1,
      );
      await refused('header was altered');
      await backend.writeEncrypted(
        VaultFormat.headerPath,
        Uint8List.fromList(header)..buffer.asByteData().setUint32(5, 499),
      );
      await refused('499 PBKDF2 iterations');
      await backend.writeEncrypted(
        VaultFormat.headerPath,
        Uint8List.fromList(header)..[4] = 3,
      );
      await refused('vault format 3');
      await backend.delete(VaultFormat.headerPath);
      await refused('is missing');
      expect(backend.entries.keys, [path]);
      expect(backend.entries[path], stored[path]);
    });

    test('a format 1 vault is named, and nothing is written into it', () async {
      // One file of format 1: magic, version, iterations, salt, nonce, data.
      final old = Uint8List(60)
        ..setRange(0, 4, VaultFormat.fileMagic)
        ..[4] = 1;
      const path = 'apple/certs/d/a.cer';
      final backend = MemoryVaultBackend(initialEntries: {path: old});
      CertVault open() => CertVault(backend: backend, passphrase: 'p');
      final matcher = throwsA(
        isA<ShipException>()
            .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
            .having((e) => e.message, 'message', contains('vault format 1'))
            .having((e) => e.message, 'message', isNot(contains('damaged'))),
      );
      await expectLater(() => open().readBytes(path), matcher);
      await expectLater(open().verifyPassphrase, matcher);
      await expectLater(
        () => open().writeBytes('b', Uint8List.fromList([1])),
        matcher,
      );
      expect(backend.entries.keys, [path]);
    });

    test('what was decrypted or written is not read again, and follows '
        'writes and deletes', () async {
      final backend = MemoryVaultBackend();
      CertVault open() => CertVault(
        backend: backend,
        passphrase: 'p',
        format: VaultFormat(iterations: 1),
      );
      final vault = open();
      final source = Uint8List.fromList([1]);
      await vault.writeBytes('a', source);
      await open().readBytes('a');
      final reader = open();
      (await reader.readBytes('a'))![0] = 9;
      source[0] = 9;
      await backend.delete('a');
      expect(await reader.readBytes('a'), [1]);
      expect(await vault.readBytes('a'), [1]);

      await vault.writeBytes('a', Uint8List.fromList([2]));
      expect(await vault.readBytes('a'), [2]);
      await vault.deleteEntry('a');
      expect(await vault.readBytes('a'), isNull);
    });

    test('the header is not an entry', () async {
      final vault = CertVault(backend: MemoryVaultBackend(), passphrase: 'p');
      for (final act in <Future<void> Function()>[
        () => vault.writeBytes(VaultFormat.headerPath, Uint8List(1)),
        () => vault.deleteEntry('XTASK_VAULT.HEADER'),
      ]) {
        await expectLater(act, throwsA(isA<ShipException>()));
      }
    });

    test('metadata CRUD, platform filtering, and deleteEntry', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'vault-pass',
        format: VaultFormat(iterations: 500),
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

    test('an entry that expires now is expired, one at the edge of the '
        'warning window is expiring soon, and findings are listed by severity '
        'then path', () async {
      final vault = CertVault(
        backend: MemoryVaultBackend(),
        passphrase: 'audit-pass',
        format: VaultFormat(iterations: 500),
      );
      final now = DateTime.utc(2026, 12);
      for (final (id, expiresAt) in [
        ('c-edge', now.add(const Duration(days: 30))),
        ('b-now', now),
        ('a-valid', now.add(const Duration(days: 31))),
        ('a-edge', now.add(const Duration(days: 30))),
      ]) {
        await vault.writeMetadata(
          CertVault.appleCertPath('distribution', id),
          CertMetadata(
            id: id,
            platform: VaultPlatform.apple,
            kind: VaultEntryKind.appleCertificate,
            identifier: 'com.example.app',
            displayName: id,
            expiresAt: expiresAt,
          ),
        );
      }

      final report = await vault.auditExpirations(now: () => now);

      expect(
        [for (final f in report.findings) (f.metadata.id, f.status)],
        [
          ('b-now', CertHealthStatus.expired),
          ('a-edge', CertHealthStatus.expiringSoon),
          ('c-edge', CertHealthStatus.expiringSoon),
          ('a-valid', CertHealthStatus.valid),
        ],
      );
    });

    test('auditExpirations categorizes valid, expiringSoon, expired, and '
        'formats aligned table', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'audit-pass',
        format: VaultFormat(iterations: 500),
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

      // Verify CertHealthStatus.invalid sits between expiringSoon and expired
      // and renders INVALID with positive remaining duration.
      expect(CertHealthStatus.values, const [
        CertHealthStatus.valid,
        CertHealthStatus.expiringSoon,
        CertHealthStatus.invalid,
        CertHealthStatus.expired,
      ]);
      final invalidReport = CertAuditReport([
        CertAuditFinding(
          path: 'asc://profiles/P_INVALID',
          metadata: CertMetadata(
            id: 'P_INVALID',
            platform: VaultPlatform.apple,
            kind: VaultEntryKind.appleProfile,
            identifier: 'Broken Profile',
            displayName: 'Broken Profile',
            expiresAt: DateTime.utc(2027, 10),
          ),
          status: CertHealthStatus.invalid,
          remaining: const Duration(days: 304),
        ),
      ]);
      expect(invalidReport.hasIssues, isTrue);
      expect(invalidReport.invalid, hasLength(1));
      expect(invalidReport.expired, isEmpty);
      final invalidTable = invalidReport.formatTable();
      expect(invalidTable, contains('INVALID'));
      expect(invalidTable, contains('304d'));
      expect(invalidTable, isNot(contains('-304d')));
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

  group('a push that answers non-zero, against a real remote', () {
    late String bare;
    late String url;
    late File gitConfig;

    Future<String> git(List<String> args, {String? directory}) async {
      final result = await Process.run(
        'git',
        args,
        workingDirectory: directory ?? root.path,
        environment: {
          'GIT_CONFIG_GLOBAL': gitConfig.path,
          'GIT_CONFIG_NOSYSTEM': '1',
        },
      );
      expect(result.exitCode, 0, reason: 'git $args: ${result.stderr}');
      return (result.stdout as String).trim();
    }

    /// Commits [file] to the remote the way another sync would.
    Future<void> pushElsewhere(String file) async {
      final other = p.join(root.path, 'other_$file');
      await git(['clone', url, other]);
      File(p.join(other, file)).writeAsStringSync(file);
      await git(['add', '-A'], directory: other);
      await git(['commit', '-m', file], directory: other);
      await git(['push', 'origin', 'HEAD:main'], directory: other);
    }

    setUp(() async {
      gitConfig = File(
        p.join(root.path, 'gitconfig'),
      )..writeAsStringSync('[user]\n\tname = t\n\temail = t@example.invalid\n');
      bare = p.join(root.path, 'remote.git');
      url = Uri.directory(bare).toString();
      await git(['init', '--bare', '-b', 'main', bare]);
      await pushElsewhere('seed');
    });

    /// Commits one file and pushes it. [onPush] stands where `git push` does:
    /// it runs the real one or not, and says what the caller gets to see.
    /// Returns the git commands run, with their environment.
    Future<List<_RecordedCmd>> push(
      Future<Captured> Function(Future<Captured> Function() real) onPush, {
      String? failing,
      Future<void> Function()? beforePush,
    }) async {
      final commands = <_RecordedCmd>[];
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
              commands.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              Future<Captured> real() async {
                final result = await Process.run(
                  argv.first,
                  argv.sublist(1),
                  workingDirectory: workingDirectory,
                  environment: {
                    ...?env,
                    'GIT_CONFIG_GLOBAL': gitConfig.path,
                    'GIT_CONFIG_NOSYSTEM': '1',
                  },
                );
                return (
                  exitCode: result.exitCode,
                  stdout: result.stdout as String,
                  stderr: result.stderr as String,
                );
              }

              if (argv.contains(failing)) {
                return (exitCode: 128, stdout: '', stderr: 'fatal: no');
              }
              return argv.contains('push') ? onPush(real) : real();
            },
      );
      await withGitVault(
        ctx,
        GitVaultConfig(
          repositoryUrl: url,
          readonly: false,
          gitToken: const InlineSecret('vault-token-value'),
        ),
        (backend) async {
          await backend.writeEncrypted('ours', Uint8List.fromList([1]));
          await beforePush?.call();
          await backend.commitAndPush('ours');
        },
        host: ShipHost.fake(isLinux: true),
      );
      return commands;
    }

    const dropped = (
      exitCode: 128,
      stdout: '',
      stderr: 'fatal: the remote end hung up unexpectedly (vault-token-value)',
    );

    Matcher failedPush({required bool unknown}) => throwsA(
      isA<ShipException>()
          .having(
            (e) => e is VaultPushOutcomeUnknownException,
            'outcome unknown',
            unknown,
          )
          .having(
            (e) => e.message,
            'message',
            isNot(contains('vault-token-value')),
          ),
    );

    test('of two machines that create the vault at once, one is refused, and '
        'its next run uses the header that won', () async {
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
              final result = await Process.run(
                argv.first,
                argv.sublist(1),
                workingDirectory: workingDirectory,
                environment: {
                  ...?env,
                  'GIT_CONFIG_GLOBAL': gitConfig.path,
                  'GIT_CONFIG_NOSYSTEM': '1',
                },
              );
              return (
                exitCode: result.exitCode,
                stdout: result.stdout as String,
                stderr: result.stderr as String,
              );
            },
      );
      Future<List<int>> onMachine(
        String file, {
        Future<void> Function()? meanwhile,
      }) => withGitVault(
        ctx,
        GitVaultConfig(repositoryUrl: url, readonly: false),
        (backend) async {
          final vault = CertVault(
            backend: backend,
            passphrase: 'p',
            format: VaultFormat(iterations: 1),
          );
          await vault.writeBytes(file, Uint8List.fromList(utf8.encode(file)));
          await meanwhile?.call();
          await vault.backend.commitAndPush(file);
          return (await backend.readEncrypted(VaultFormat.headerPath))!;
        },
        host: ShipHost.fake(isLinux: true),
      );

      late List<int> winner;
      await expectLater(
        () => onMachine(
          'second',
          meanwhile: () async => winner = await onMachine('first'),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.message,
            'message',
            contains('concurrent push conflict'),
          ),
        ),
      );
      expect(await onMachine('second'), winner);
      await withGitVault(
        ctx,
        GitVaultConfig(repositoryUrl: url),
        (backend) async {
          final vault = CertVault(
            backend: backend,
            passphrase: 'p',
            format: VaultFormat(iterations: 1),
          );
          expect(await vault.readBytes('first'), utf8.encode('first'));
          expect(await vault.readBytes('second'), utf8.encode('second'));
        },
        host: ShipHost.fake(isLinux: true),
      );
    });

    test('takes it for pushed when the remote has the commit', () async {
      final commands = await push((real) async {
        await real();
        return dropped;
      });

      expect(
        await git(['log', '-1', '--format=%s', 'main'], directory: bare),
        'ours',
      );
      final pushed = commands.firstWhere((c) => c.argv.contains('push'));
      final asked = commands.firstWhere((c) => c.argv.contains('ls-remote'));
      expect(asked.argv, ['git', 'ls-remote', 'origin', 'refs/heads/main']);
      expect(asked.env, pushed.env);
      expect(logs.join('\n'), isNot(contains('vault-token-value\n')));
    });

    test('takes it for pushed when somebody pushed on top of it', () async {
      await push((real) async {
        await real();
        await pushElsewhere('later');
        return dropped;
      });

      expect(
        await git(['log', '--format=%s', 'main'], directory: bare),
        'later\nours\nseed',
      );
    });

    test('takes it for not pushed when the branch is where it was', () async {
      await expectLater(
        push((real) async => dropped),
        failedPush(unknown: false),
      );
    });

    test('takes it for not pushed when somebody else got there first, and '
        'says to run again', () async {
      await expectLater(
        push((real) => real(), beforePush: () => pushElsewhere('first')),
        throwsA(
          isA<ShipException>().having(
            (e) => e.message,
            'message',
            contains('concurrent push conflict'),
          ),
        ),
      );
    });

    test(
      'takes it for not pushed when the remote has no such branch',
      () async {
        await expectLater(
          push((real) async {
            await git(['update-ref', '-d', 'refs/heads/main'], directory: bare);
            return dropped;
          }),
          failedPush(unknown: false),
        );
      },
    );

    for (final command in ['ls-remote', 'fetch', 'merge-base']) {
      test('does not know the outcome when `git $command` fails', () async {
        await expectLater(
          push((real) async {
            await real();
            // Moves the branch off our commit, so that all three are needed.
            await pushElsewhere('later');
            return dropped;
          }, failing: command),
          failedPush(unknown: true),
        );
      });
    }
  });

  test('a report lists the worst first and those of one status by path, and an '
      'inactive artifact is invalid until it has expired', () {
    final now = DateTime.utc(2026, 12);
    CertAuditFinding finding(String path, int days, {bool active = true}) =>
        CertAuditFinding.evaluate(
          path: path,
          metadata: CertMetadata(
            id: path,
            platform: VaultPlatform.apple,
            kind: VaultEntryKind.appleProfile,
            identifier: 'com.example.app',
            displayName: path,
            expiresAt: now.add(Duration(days: days)),
          ),
          now: now,
          warnBefore: const Duration(days: 30),
          active: active,
        );

    final report = CertAuditReport([
      finding('valid', 90),
      finding('soon', 10),
      finding('invalid-b', 10, active: false),
      finding('expired', -1, active: false),
      finding('invalid-a', 90, active: false),
    ]);

    expect(
      [for (final f in report.findings) (f.path, f.status)],
      [
        ('expired', CertHealthStatus.expired),
        ('invalid-a', CertHealthStatus.invalid),
        ('invalid-b', CertHealthStatus.invalid),
        ('soon', CertHealthStatus.expiringSoon),
        ('valid', CertHealthStatus.valid),
      ],
    );
  });

  group('a token does not travel unencrypted', () {
    Future<void> open(
      String url, {
      required List<_RecordedCmd> commands,
      SecretSource? token = const InlineSecret('vault-token-value'),
    }) => withGitVault(
      makeContext(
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
              commands.add((
                argv: argv,
                workingDirectory: workingDirectory,
                env: env,
              ));
              return (exitCode: 0, stdout: '', stderr: '');
            },
      ),
      GitVaultConfig(repositoryUrl: url, gitToken: token),
      (_) async {},
      host: ShipHost.fake(isLinux: true),
    );

    test('an `http://` address is refused before git starts', () async {
      for (final url in [
        'http://example.invalid/vault.git',
        'HTTP://example.invalid/vault.git',
      ]) {
        final commands = <_RecordedCmd>[];
        await expectLater(
          () => open(url, commands: commands),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having((e) => e.message, 'message', contains('https://')),
          ),
          reason: url,
        );
        expect(commands, isEmpty, reason: url);
      }
    });

    test(
      'git may not fall back to http with a token, and may without',
      () async {
        final withToken = <_RecordedCmd>[];
        await open('https://example.invalid/vault.git', commands: withToken);
        expect(
          withToken.single.env?['GIT_ALLOW_PROTOCOL'],
          'https:ssh:git:file',
        );

        final without = <_RecordedCmd>[];
        await open(
          'http://example.invalid/vault.git',
          token: null,
          commands: without,
        );
        expect(
          without.single.env?['GIT_ALLOW_PROTOCOL'],
          'https:http:ssh:git:file',
        );
      },
    );

    // git's own rewriting of an address is past what ship can read in the
    // configuration, so this asks a real git and a real server.
    test('an `insteadOf` of the machine cannot send it over http', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <String?>[];
      server.listen((request) async {
        received.add(request.headers.value('authorization'));
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.headers.set('www-authenticate', 'Basic realm="v"');
        await request.response.close();
      });
      final gitConfig = File(p.join(root.path, 'gitconfig'))
        ..writeAsStringSync(
          '[url "http://127.0.0.1:${server.port}/"]\n'
          '\tinsteadOf = https://vault.invalid/\n',
        );

      Future<Captured> real(
        List<String> argv, {
        String? workingDirectory,
        Map<String, String>? env,
      }) async {
        final result = await Process.run(
          argv.first,
          argv.sublist(1),
          workingDirectory: workingDirectory,
          environment: {
            ...?env,
            'GIT_CONFIG_GLOBAL': gitConfig.path,
            'GIT_CONFIG_NOSYSTEM': '1',
            'no_proxy': '127.0.0.1',
          },
        );
        return (
          exitCode: result.exitCode,
          stdout: result.stdout as String,
          stderr: result.stderr as String,
        );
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
            }) async =>
                (await real(argv, workingDirectory: workingDirectory)).exitCode,
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) => real(argv, workingDirectory: workingDirectory, env: env),
      );

      await expectLater(
        withGitVault(
          ctx,
          const GitVaultConfig(
            repositoryUrl: 'https://vault.invalid/vault.git',
            gitToken: InlineSecret('vault-token-value'),
          ),
          (_) async {},
          host: thisHost(),
        ),
        throwsA(isA<ShipException>()),
      );
      expect(received, isEmpty);
    });
  });

  group('the askpass helper', () {
    const token = 'vault-token-value';

    /// Opens the vault at [url] on this platform and hands [ask] the
    /// environment git is given, while the helper is there.
    Future<void> withHelper(
      String url,
      Future<void> Function(Map<String, String> env) ask,
    ) => withGitVault(
      makeContext(
        startWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async =>
                (await Process.run(argv.first, argv.sublist(1))).exitCode,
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
              await ask(env!);
              return (exitCode: 0, stdout: '', stderr: '');
            },
      ),
      GitVaultConfig(repositoryUrl: url, gitToken: const InlineSecret(token)),
      (_) async {},
      host: thisHost(),
    );

    const github = 'https://github.com/org/cert-vault.git';
    const ipv6 = 'https://[2001:db8::1]:8443/v.git';
    const user = 'x-access-token';

    // The vault, what git asks, and the answer; `null` is a refusal.
    const prompts = <(String, String, String?)>[
      (github, "Username for 'https://github.com': ", user),
      (github, "Password for 'https://x-access-token@github.com': ", token),
      (github, "Username for 'https://github.com/org/cert-vault.git': ", user),
      (
        github,
        "Password for 'https://x-access-token@github.com/org/v.git': ",
        token,
      ),
      (github, "Password for 'https://x-access-token@github.com:443': ", token),
      (
        'https://github.com:443/org/v.git',
        "Password for 'https://x-access-token@github.com': ",
        token,
      ),
      (ipv6, "Password for 'https://u%40v@[2001:db8::1]:8443': ", token),
      (ipv6, "Password for 'https://x-access-token@[2001:db8::1]': ", null),
      (github, "Password for 'http://someone@proxy.example:8080': ", null),
      (github, "Password for 'https://someone@proxy.example:8080': ", null),
      (github, "Password for 'http://x-access-token@github.com': ", null),
      (github, "Username for 'http://github.com': ", null),
      (github, "Password for 'https://x@github.com.example': ", null),
      (github, "Password for 'https://x@github.co': ", null),
      (github, "Password for 'https://x@github.com:8443': ", null),
      (github, "Password for 'https://x@evil.example/github.com': ", null),
      (github, "Password for 'https://github.com@evil.example': ", null),
      (github, "Password for 'cert:///home/ci/client.pem': ", null),
      (github, "Enter passphrase for key '/home/ci/id_ed25519': ", null),
      (github, 'Password: ', null),
      (
        'git@github.com:org/v.git',
        "Password for 'https://x@github.com': ",
        null,
      ),
    ];

    Future<void> answersTheTable() async {
      for (final (url, prompt, answer) in prompts) {
        await withHelper(url, (env) async {
          final helper = env['GIT_ASKPASS']!;
          // Through `sh`: to execute a file just written can fail with "text
          // file busy" while another suite forks. `git` executes it below.
          final result = await Process.run(
            Platform.isWindows ? helper.replaceAll('/', r'\') : '/bin/sh',
            [if (!Platform.isWindows) helper, prompt],
            environment: env,
          );
          final out = (result.stdout as String).trim();
          if (answer == null) {
            expect(result.exitCode, isNot(0), reason: '$url: $prompt');
            expect(out, isEmpty, reason: '$url: $prompt');
            expect(
              result.stderr,
              contains('not giving the vault token'),
              reason: '$url: $prompt',
            );
          } else {
            expect(result.exitCode, 0, reason: '$url: $prompt');
            expect(out, answer, reason: '$url: $prompt');
          }
        });
      }
    }

    test(
      'the shell script answers only for the server of the vault',
      answersTheTable,
      testOn: '!windows',
    );

    test(
      'the batch file answers only for the server of the vault',
      answersTheTable,
      testOn: 'windows',
    );

    // The prompts above are git's as written down; this is git itself asking.
    test('git gets the token for the vault and for no other server', () async {
      final gitConfig = File(p.join(root.path, 'gitconfig'))
        ..writeAsStringSync(
          '[credential]\n\tuseHttpPath = true\n\tsanitizePrompt = false\n',
        );
      await withHelper(github, (env) async {
        Future<(int, String)> fill(String host) async {
          final git = await Process.start(
            'git',
            ['credential', 'fill'],
            workingDirectory: root.path,
            environment: {
              ...env,
              'GIT_CONFIG_GLOBAL': gitConfig.path,
              'GIT_CONFIG_NOSYSTEM': '1',
            },
          );
          git.stdin.write('protocol=https\nhost=$host\npath=org/v.git\n\n');
          await git.stdin.close();
          final out = git.stdout.transform(utf8.decoder).join();
          unawaited(git.stderr.drain<void>());
          return (await git.exitCode, await out);
        }

        final (code, out) = await fill('github.com');
        expect(code, 0);
        expect(out, contains('password=$token'));

        final (otherCode, otherOut) = await fill('github.com.example');
        expect(otherCode, isNot(0));
        expect(otherOut, isNot(contains(token)));
      });
    });

    test('a proxy that asks for a password does not get the token', () async {
      final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(proxy.close);
      final received = <String>[];
      proxy.listen((client) {
        client.listen((data) {
          received.add(latin1.decode(data));
          client.write(
            'HTTP/1.1 407 Proxy Authentication Required\r\n'
            'Proxy-Authenticate: Basic realm="p"\r\n'
            'Content-Length: 0\r\n\r\n',
          );
        }, onError: (Object _) {});
      });
      final gitConfig = File(p.join(root.path, 'gitconfig'))
        ..writeAsStringSync('');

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
            }) async =>
                (await Process.run(argv.first, argv.sublist(1))).exitCode,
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
              final result = await Process.run(
                argv.first,
                argv.sublist(1),
                workingDirectory: workingDirectory,
                environment: {
                  ...?env,
                  'GIT_CONFIG_GLOBAL': gitConfig.path,
                  'GIT_CONFIG_NOSYSTEM': '1',
                  'https_proxy': 'http://someone@127.0.0.1:${proxy.port}',
                  'no_proxy': '',
                  'NO_PROXY': '',
                },
              );
              return (
                exitCode: result.exitCode,
                stdout: result.stdout as String,
                stderr: result.stderr as String,
              );
            },
      );

      var failure = '';
      try {
        await withGitVault(
          ctx,
          const GitVaultConfig(
            repositoryUrl: 'https://vault.invalid/vault.git',
            gitToken: InlineSecret(token),
          ),
          (_) async {},
          host: thisHost(),
        );
      } on ShipException catch (error) {
        failure = error.message;
      }
      final sent = base64.encode(utf8.encode('someone:$token'));
      expect(received.join(), isNot(contains(sent)));
      expect(failure, contains('not giving the vault token'));
    });
  });

  group('the address git is given', () {
    Future<String> cloned(String url) async {
      late String address;
      await withGitVault(
        makeContext(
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
                address = argv[argv.indexOf('--') + 1];
                return (exitCode: 0, stdout: '', stderr: '');
              },
        ),
        GitVaultConfig(repositoryUrl: url),
        (_) async {},
        host: thisHost(),
      );
      return address;
    }

    test('a relative path is read from the repository root', () async {
      for (final (written, path) in [
        ('vaults/bare.git', p.join(root.path, 'vaults', 'bare.git')),
        ('../vault.git', p.join(p.dirname(root.path), 'vault.git')),
        // A name Windows cannot have.
        if (!Platform.isWindows) ('./a:b', p.join(root.path, 'a:b')),
      ]) {
        expect(await cloned(written), path, reason: written);
      }
    });

    test('any other address is the one that was checked', () async {
      for (final address in [
        'https://github.com/org/v.git',
        'ssh://git@github.com/org/v.git',
        'git@github.com:org/v.git',
        'host:v.git',
        Uri.directory(root.path).toString(),
        p.join(root.path, 'bare.git'),
      ]) {
        expect(await cloned('  $address '), address, reason: address);
      }
    });
  });

  group('sshKnownHostsPath', () {
    Future<List<String>> sshCommands(
      String knownHosts, {
      Map<String, String> env = const {},
      ShipHost? host,
    }) async {
      final commands = <String>[];
      await withGitVault(
        makeContext(
          env: env,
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
                commands.add(env?['GIT_SSH_COMMAND'] ?? '');
                return (exitCode: 0, stdout: '', stderr: '');
              },
        ),
        GitVaultConfig(
          repositoryUrl: 'git@github.com:org/cert-vault.git',
          sshKnownHostsPath: knownHosts,
        ),
        (_) async {},
        host: host ?? thisHost(),
      );
      return commands;
    }

    String slashed(String path) => path.replaceAll(r'\', '/');

    File write(String path) => File(path)..createSync(recursive: true);

    Matcher refused(String named) => throwsA(
      isA<ShipException>()
          .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
          .having((e) => e.message, 'message', contains(named)),
    );

    test('a relative path is read from the repository root', () async {
      write(p.join(root.path, 'ci', 'known_hosts'));
      final command = (await sshCommands('ci/known_hosts')).single;
      expect(
        command,
        contains(
          'UserKnownHostsFile="'
          '${slashed(p.join(root.path, 'ci', 'known_hosts'))}"',
        ),
      );
    });

    test('an empty value is refused, not taken for none', () async {
      for (final empty in ['', '  ']) {
        await expectLater(
          sshCommands(empty),
          refused('sshKnownHostsPath'),
          reason: '`$empty`',
        );
      }
    });

    test('a missing file is named before git starts', () async {
      for (final path in ['ci/known_hosts', p.join(root.path, 'absent')]) {
        await expectLater(sshCommands(path), refused(path), reason: path);
      }
    });

    test('`~/` is the home of the task, and the file must be there', () async {
      final home = p.join(root.path, 'home');
      write(p.join(home, '.ssh', 'known_hosts'));
      final expected =
          'UserKnownHostsFile="'
          '${slashed(p.join(home, '.ssh', 'known_hosts'))}"';

      expect(
        (await sshCommands('~/.ssh/known_hosts', env: {'HOME': home})).single,
        contains(expected),
      );
      expect(
        (await sshCommands(
          '~/.ssh/known_hosts',
          env: {'UserProfile': home},
          host: ShipHost.fake(isWindows: true),
        )).single,
        contains(expected),
      );
      await expectLater(
        sshCommands('~/.ssh/other', env: {'HOME': home}),
        refused('~/.ssh/other'),
      );
      await expectLater(sshCommands('~/.ssh/known_hosts'), refused('HOME'));
      await expectLater(
        sshCommands('~somebody/known_hosts', env: {'HOME': home}),
        refused('~/'),
      );
    });

    // ssh reads `%` in this option as the start of a token.
    test('a `%` in the path reaches ssh as itself', () async {
      write(p.join(root.path, '100%', 'known_hosts'));
      final command = (await sshCommands('100%/known_hosts')).single;
      expect(command, contains('100%%/known_hosts"'));
    });
  });

  group('every git command of a vault', () {
    // A clone that fails for a branch that does not exist yet, so that the run
    // goes through every command.

    Future<void> run({
      String? failing,
      int exitCode = 1,
      String? interruptAt,
      List<String>? commands,
    }) {
      var interrupted = false;
      return withGitVault(
        makeContext(
          isInterrupted: () => interrupted,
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
                final command = argv[1] == '-c' ? 'commit' : argv[1];
                commands?.add(command);
                interrupted = interrupted || command == interruptAt;
                final fails =
                    command == failing ||
                    command == 'clone' && interruptAt != 'clone';
                // Clone fails anyway, with a code of its own, unless it is
                // the step under test.
                return (
                  exitCode: !fails
                      ? ExitCode.success
                      : command == failing
                      ? exitCode
                      : 128,
                  // With the branch there, a failed clone is not a new
                  // vault.
                  stdout: switch (command) {
                    'status' => ' M a',
                    'ls-remote' when failing == 'clone' =>
                      'abc\trefs/heads/main',
                    _ => '',
                  },
                  stderr: fails ? 'boom vault-token-value' : '',
                );
              },
        ),
        const GitVaultConfig(
          repositoryUrl: 'https://example.invalid/vault.git',
          readonly: false,
          gitToken: InlineSecret('vault-token-value'),
        ),
        (backend) async {
          await backend.writeEncrypted('a', Uint8List.fromList([1]));
          await backend.commitAndPush('a');
        },
        host: ShipHost.fake(isLinux: true),
      );
    }

    for (final (step, what) in [
      ('clone', 'clone certificate vault'),
      ('init', 'initialize empty certificate vault branch'),
      ('remote', 'configure certificate vault remote'),
      ('add', 'stage vault changes'),
    ]) {
      for (final exitCode in [1, ExitCode.missingTool]) {
        test(
          '`git $step` exiting $exitCode says so without the token',
          () => expectLater(
            run(failing: step, exitCode: exitCode),
            throwsA(
              isA<ShipException>()
                  .having(
                    (e) => e.exitCode,
                    'exitCode',
                    exitCode == ExitCode.missingTool
                        ? ExitCode.missingTool
                        : ExitCode.taskFailed,
                  )
                  .having((e) => e.message, 'message', contains(what))
                  .having((e) => e.message, 'message', contains('boom'))
                  .having(
                    (e) => e.message,
                    'message',
                    isNot(contains('vault-token-value')),
                  ),
            ),
          ),
        );
      }
    }

    for (final (step, message) in [
      ('clone', 'interrupted while cloning certificate vault'),
      ('ls-remote', 'interrupted while probing certificate vault branch'),
      ('init', 'interrupted while initializing certificate vault branch'),
      ('remote', 'interrupted while configuring certificate vault remote'),
      ('add', 'interrupted while attempting to stage vault changes'),
      // The push had answered, and it succeeded.
      ('push', null),
    ]) {
      test('Ctrl-C during `git $step` stops there', () async {
        final commands = <String>[];

        await expectLater(
          run(interruptAt: step, commands: commands),
          message == null
              ? completes
              : throwsA(
                  isA<ShipException>().having(
                    (e) => e.message,
                    'message',
                    message,
                  ),
                ),
        );
        expect(commands.last, step);
      });
    }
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
      expect(clone.env?['GIT_CONFIG_COUNT'], '2');
      expect(clone.env?['GIT_CONFIG_KEY_0'], 'credential.helper');
      expect(clone.env?['GIT_CONFIG_VALUE_0'], '');
      // The helper reads the address out of the prompt, so git must encode it.
      expect(clone.env?['GIT_CONFIG_KEY_1'], 'credential.sanitizePrompt');
      expect(clone.env?['GIT_CONFIG_VALUE_1'], 'true');
      expect(capturedAskpass, isNotNull);

      // Scratch directory (both cloned repo & askpass script) must be cleaned.
      expect(Directory(capturedScratchRepo!).existsSync(), isFalse);
      expect(File(capturedAskpass!).existsSync(), isFalse);

      // Empty gitUsername with gitToken must be rejected upfront.
      await expectLater(
        () => withGitVault(
          ctx,
          const GitVaultConfig(
            repositoryUrl: 'https://github.com/org/cert-vault.git',
            gitToken: EnvSecret('VAULT_GIT_TOKEN'),
            gitUsername: '   ',
          ),
          (_) async {},
          host: ShipHost.fake(isLinux: true),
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
              cmd.argv.length == 3 &&
              cmd.argv[0] == 'chmod' &&
              cmd.argv[1] == '0600' &&
              cmd.argv[2].endsWith('vault_ssh_key'),
        ),
        isTrue,
      );
      final sshCmd = recordedCapture.single.env?['GIT_SSH_COMMAND'] ?? '';
      expect(sshCmd, contains('ssh -i '));
      expect(sshCmd, contains('IdentitiesOnly=yes'));
      expect(sshCmd, contains('BatchMode=yes'));

      // GIT_SSH_COMMAND must also be built when ONLY sshKnownHostsPath is set,
      // wrapping UserKnownHostsFile in inner double quotes inside single quotes
      // so spaces work, and normalizing `\` -> `/` on Windows.
      recordedCapture.clear();
      final spaced = File(p.join(root.path, 'my dir', 'known_hosts'))
        ..createSync(recursive: true);
      await withGitVault(
        ctx,
        GitVaultConfig(
          repositoryUrl: 'git@github.com:org/cert-vault.git',
          sshKnownHostsPath: spaced.path,
        ),
        (_) async {},
        host: thisHost(),
      );
      final knownHostsOnlyCmd =
          recordedCapture.single.env?['GIT_SSH_COMMAND'] ?? '';
      expect(knownHostsOnlyCmd, startsWith('ssh '));
      expect(knownHostsOnlyCmd, isNot(contains('IdentitiesOnly=yes')));
      expect(knownHostsOnlyCmd, contains('BatchMode=yes'));
      expect(
        knownHostsOnlyCmd,
        contains(
          '''-o 'UserKnownHostsFile="${spaced.path.replaceAll(r'\', '/')}"' ''',
        ),
      );
      expect(knownHostsOnlyCmd, contains('-o StrictHostKeyChecking=yes'));

      // Windows normalizes backslashes to forward slashes in GIT_SSH_COMMAND.
      recordedCapture.clear();
      // A file of this very name on POSIX, and `ci/known_hosts` on Windows.
      File(p.join(root.path, r'ci\known_hosts')).createSync(recursive: true);
      await withGitVault(
        ctx,
        const GitVaultConfig(
          repositoryUrl: 'git@github.com:org/cert-vault.git',
          sshPrivateKey: InlineSecret('-----BEGIN OPENSSH PRIVATE KEY-----\n'),
          sshKnownHostsPath: r'ci\known_hosts',
        ),
        (_) async {},
        host: ShipHost.fake(isWindows: true),
      );
      final winSshCmd = recordedCapture.single.env?['GIT_SSH_COMMAND'] ?? '';
      expect(
        winSshCmd,
        contains('/ci/known_hosts"'),
      );
      expect(winSshCmd, isNot(contains(r'\')));

      // Rejects `"` and leading `-` in sshKnownHostsPath.
      for (final badKnownHosts in const [
        '-oProxyCommand=evil',
        '  -oProxyCommand=evil',
        '/tmp/bad"quote/known_hosts',
      ]) {
        await expectLater(
          () => withGitVault(
            ctx,
            GitVaultConfig(
              repositoryUrl: 'git@github.com:org/cert-vault.git',
              sshKnownHostsPath: badKnownHosts,
            ),
            (_) async {},
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
          reason: 'should reject sshKnownHostsPath `$badKnownHosts`',
        );
      }
    });

    test('masks each line of the SSH key in the CI log', () async {
      const lines = [
        '-----BEGIN OPENSSH PRIVATE KEY-----',
        'b3BlbnNzaC1rZXktdjEAAAAA',
        '-----END OPENSSH PRIVATE KEY-----',
      ];
      await withGitVault(
        makeContext(
          env: const {'GITHUB_ACTIONS': 'true'},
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
                exitCode: ExitCode.success,
                stdout: '',
                stderr: '',
              ),
        ),
        GitVaultConfig(
          repositoryUrl: 'git@example.invalid:org/vault.git',
          sshPrivateKey: InlineSecret('${lines.join('\n')}\n'),
        ),
        (backend) async {},
        host: ShipHost.fake(isLinux: true),
      );

      expect(logs.where((line) => line.startsWith('::add-mask::')), [
        for (final line in lines) '::add-mask::$line',
      ]);
    });

    test(
      'Windows git_askpass.cmd guards quote-stripping with if defined '
      'XTASK_PROMPT, avoids metacharacter hazards, and normalizes path',
      () async {
        String? askpassScript;
        String? capturedAskpassPath;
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
                  capturedAskpassPath = askpassPath;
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

        expect(capturedAskpassPath, isNotNull);
        expect(capturedAskpassPath, isNot(contains(r'\')));
        expect(askpassScript, isNotNull);
        expect(askpassScript, contains('setlocal DisableDelayedExpansion'));
        expect(askpassScript, contains('set "XTASK_PROMPT="'));
        expect(askpassScript, contains('setlocal EnableDelayedExpansion'));
        expect(
          askpassScript,
          contains(
            'if defined XTASK_PROMPT set "XTASK_PROMPT=!XTASK_PROMPT:"=!"',
          ),
        );
        // The server of the prompt is compared before any answer.
        expect(
          askpassScript,
          contains('if not "!XTASK_HOST!"=="!XTASK_GIT_HOST!" goto :refuse'),
        );
        expect(askpassScript, contains('echo(!XTASK_GIT_TOKEN!'));
        expect(askpassScript, contains('echo(!XTASK_GIT_USERNAME!'));
        expect(askpassScript, contains('goto :user'));
        expect(askpassScript, isNot(contains('%XTASK_GIT_TOKEN%')));
        expect(askpassScript, isNot(contains('%XTASK_GIT_USERNAME%')));
        expect(askpassScript, isNot(contains('findstr')));
        expect(askpassScript, isNot(contains('if %errorlevel%')));
      },
    );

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
        '-c',
        'commit.gpgsign=false',
        'commit',
        '--no-verify',
        '-m',
        'sync certs',
      ]);
      expect(gitCommands[4], [
        'git',
        'push',
        '-u',
        'origin',
        'HEAD:refs/heads/main',
      ]);
    });

    test('reports a hook or protected-branch rejection as such, with git '
        'stderr, not as a concurrent push conflict', () async {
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
              if (argv[0] == 'git' && argv[1] == 'status') {
                return (
                  exitCode: ExitCode.success,
                  stdout: 'A  apple/certs/dist/C1.cer\n',
                  stderr: '',
                );
              }
              if (argv[0] == 'git' && argv[1] == 'push') {
                return (
                  exitCode: 1,
                  stdout: '',
                  stderr:
                      'remote: error: GH006: Protected branch update failed\n'
                      ' ! [remote rejected] HEAD -> main (protected branch '
                      'hook declined)',
                );
              }
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            },
      );
      await withGitVault(
        ctx,
        const GitVaultConfig(
          repositoryUrl: 'https://github.com/org/vault.git',
          readonly: false,
        ),
        (backend) async {
          await backend.writeEncrypted(
            'apple/certs/dist/C1.cer',
            Uint8List.fromList([1]),
          );
          await expectLater(
            () => backend.commitAndPush('certs'),
            throwsA(
              isA<ShipException>().having(
                (e) => e.message,
                'message',
                allOf(
                  isNot(contains('concurrent push conflict')),
                  contains('refused the push'),
                  contains('GH006'),
                ),
              ),
            ),
          );
        },
        host: ShipHost.fake(isLinux: true),
      );
    });

    for (final (pushExit, outcome) in [
      (ExitCode.success, 'returns normally'),
      (130, 'reports an unknown outcome'),
    ]) {
      test('commitAndPush interrupted during a push that exits $pushExit '
          '$outcome', () async {
        var interrupted = false;
        final asked = <List<String>>[];
        final ctx = makeContext(
          isInterrupted: () => interrupted,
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
                final push = argv.contains('push');
                if (interrupted) {
                  asked.add(argv);
                }
                interrupted = interrupted || push;
                return (
                  exitCode: push ? pushExit : ExitCode.success,
                  stdout: argv.contains('status') ? 'A  x\n' : '',
                  stderr: '',
                );
              },
        );
        await withGitVault(
          ctx,
          const GitVaultConfig(
            repositoryUrl: 'https://example.invalid/vault.git',
            readonly: false,
          ),
          (backend) async {
            if (pushExit == ExitCode.success) {
              await backend.commitAndPush('certs');
            } else {
              await expectLater(
                backend.commitAndPush('certs'),
                throwsA(isA<VaultPushOutcomeUnknownException>()),
              );
            }
          },
          host: ShipHost.fake(isLinux: true),
        );
        // An interrupted verb starts nothing more, not even the question.
        expect(asked, isEmpty);
      });
    }

    test(
      'bootstraps empty git repo or missing remote branch when writable '
      'and surfaces clear concurrent-push conflict on rejected push',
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
                  return (
                    exitCode: 128,
                    stdout: '',
                    stderr:
                        'fatal: Remote branch certs-new not found in upstream',
                  );
                }
                if (argv[0] == 'git' && argv[1] == 'ls-remote') {
                  // Empty stdout confirms the remote is reachable and the
                  // branch does not exist yet.
                  return (exitCode: ExitCode.success, stdout: '', stderr: '');
                }
                if (argv[0] == 'git' && argv[1] == 'status') {
                  return (
                    exitCode: ExitCode.success,
                    stdout: 'A  apple/certs/dist/C1.cer\n',
                    stderr: '',
                  );
                }
                if (argv[0] == 'git' && argv[1] == 'push') {
                  return (
                    exitCode: 1,
                    stdout: '',
                    stderr:
                        '! [rejected] HEAD -> certs-new (fetch first) '
                        'non-fast-forward',
                  );
                }
                return (exitCode: ExitCode.success, stdout: '', stderr: '');
              },
        );

        await withGitVault(
          ctx,
          const GitVaultConfig(
            repositoryUrl: 'https://github.com/org/empty-vault.git',
            branch: 'certs-new',
            readonly: false,
          ),
          (backend) async {
            await backend.writeEncrypted(
              'apple/certs/dist/C1.cer',
              Uint8List.fromList([1, 2, 3]),
            );
            await expectLater(
              () => backend.commitAndPush('bootstrap certs'),
              throwsA(
                isA<ShipException>()
                    .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
                    .having(
                      (e) => e.message,
                      'message',
                      allOf(
                        contains('concurrent push conflict'),
                        contains('certs-new'),
                        contains('re-run'),
                      ),
                    ),
              ),
            );
          },
          host: ShipHost.fake(isLinux: true),
        );

        expect(gitCommands[0].take(6).toList(), [
          'git',
          'clone',
          '--depth=1',
          '--branch',
          'certs-new',
          '--',
        ]);
        expect(gitCommands[1], [
          'git',
          'ls-remote',
          '--heads',
          '--',
          'https://github.com/org/empty-vault.git',
          'certs-new',
        ]);
        expect(gitCommands[2], ['git', 'init', '-b', 'certs-new']);
        expect(gitCommands[3], [
          'git',
          'remote',
          'add',
          'origin',
          '--',
          'https://github.com/org/empty-vault.git',
        ]);
        expect(gitCommands[7], [
          'git',
          'push',
          '-u',
          'origin',
          'HEAD:refs/heads/certs-new',
        ]);

        // In readonly mode, a missing branch must fail without bootstrapping.
        final readonlyCommands = <List<String>>[];
        final readonlyCtx = makeContext(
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
                readonlyCommands.add(argv);
                return (
                  exitCode: 128,
                  stdout: '',
                  stderr: 'fatal: Remote branch certs-new not found',
                );
              },
        );
        await expectLater(
          () => withGitVault(
            readonlyCtx,
            const GitVaultConfig(
              repositoryUrl: 'https://github.com/org/empty-vault.git',
              branch: 'certs-new',
            ),
            (_) async {},
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(isA<ShipException>()),
        );
        expect(readonlyCommands, hasLength(1));

        // When writable but ls-remote fails (e.g. auth failure), must NOT
        // bootstrap a local repo and must surface the clone error instead.
        final authFailCommands = <List<String>>[];
        final authFailCtx = makeContext(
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
                authFailCommands.add(argv);
                return (
                  exitCode: 128,
                  stdout: '',
                  stderr: 'fatal: Authentication failed',
                );
              },
        );
        await expectLater(
          () => withGitVault(
            authFailCtx,
            const GitVaultConfig(
              repositoryUrl: 'https://github.com/org/private-vault.git',
              readonly: false,
            ),
            (_) async {},
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.message,
              'message',
              contains('Authentication failed'),
            ),
          ),
        );
        expect(authFailCommands.map((c) => c[1]).toList(), [
          'clone',
          'ls-remote',
        ]);
      },
    );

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

    test('rejects helper transports (ext::, fd::), SCP user:pass@host:repo, '
        'and sets GIT_ALLOW_PROTOCOL', () async {
      for (final badUrl in [
        'ext::sh -c id',
        'fd::3',
        'ftp://example.com/repo.git',
        'user:secret@github.com:org/repo.git',
      ]) {
        await expectLater(
          () => withGitVault(
            makeContext(),
            GitVaultConfig(repositoryUrl: badUrl),
            (_) async {},
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(isA<ShipException>()),
          reason: badUrl,
        );
      }

      String? allowProtocol;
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
              allowProtocol = env?['GIT_ALLOW_PROTOCOL'];
              return (exitCode: 0, stdout: '', stderr: '');
            },
      );
      await withGitVault(
        ctx,
        const GitVaultConfig(
          repositoryUrl: 'https://github.com/org/cert-vault.git',
        ),
        (_) async {},
        host: ShipHost.fake(isLinux: true),
      );
      expect(allowProtocol, 'https:http:ssh:git:file');
    });

    test('takes an IPv6 host literal for an address, not for helper transport '
        'syntax', () async {
      for (final url in [
        'ssh://git@[fd00::1]/repo.git',
        'https://[2001:db8::1]/v.git',
      ]) {
        var bodyRan = false;
        await withGitVault(
          makeContext(
            collectWith:
                (
                  argv, {
                  workingDirectory,
                  env,
                  unsetEnv,
                  includeParentEnvironment = true,
                  timeout,
                  stdin,
                }) async => (exitCode: 0, stdout: '', stderr: ''),
          ),
          GitVaultConfig(repositoryUrl: url),
          (_) async => bodyRan = true,
          host: ShipHost.fake(isLinux: true),
        );
        expect(bodyRan, isTrue, reason: url);
      }
    });
  });
}
