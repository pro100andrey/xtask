import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/apple_provisioning.dart';
import 'package:xtask_ship/src/asc_auth.dart';
import 'package:xtask_ship/src/cert_vault.dart';
import 'package:xtask_ship/src/certs_verbs.dart';
import 'package:xtask_ship/src/crypto.dart';
import 'package:xtask_ship/src/http_transport.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

final class _FakeEs256Signer implements JwtSigner {
  @override
  String get algorithm => 'ES256';

  @override
  Uint8List sign(Uint8List data) => Uint8List.fromList(List<int>.filled(64, 3));
}

final class _FailingCommitBackend implements VaultBackend {
  _FailingCommitBackend(this._delegate);

  final MemoryVaultBackend _delegate;

  @override
  Future<Uint8List?> readEncrypted(String relativePath) =>
      _delegate.readEncrypted(relativePath);

  @override
  Future<void> writeEncrypted(String relativePath, Uint8List bytes) =>
      _delegate.writeEncrypted(relativePath, bytes);

  @override
  Future<void> delete(String relativePath) => _delegate.delete(relativePath);

  @override
  Future<List<String>> listPaths({String? prefix}) =>
      _delegate.listPaths(prefix: prefix);

  @override
  Future<void> commitAndPush(String message) =>
      Future.error(const ShipException('git push rejected by remote'));
}

ShipHttpResponse _jsonResponse(
  Map<String, Object?> body, {
  int statusCode = 200,
}) => ShipHttpResponse(
  statusCode: statusCode,
  headers: const {'content-type': 'application/json'},
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

const _testAscKey = AscApiKey(
  keyId: InlineSecret('KEY1234567'),
  issuerId: InlineSecret('11111111-2222-3333-4444-555555555555'),
  privateKey: InlineSecret(
    '-----BEGIN PRIVATE KEY-----\nfake-p8\n-----END PRIVATE KEY-----',
  ),
);

void main() {
  late Directory root;
  late List<String> logs;
  late Aes256GcmCipher fastCipher;
  final fixedNow = DateTime.utc(2026, 12);

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_certs_verbs_');
    logs = [];
    fastCipher = Aes256GcmCipher(iterations: 500);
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
    bool Function()? isInterrupted,
  }) => VerbContext(
    args: args,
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

  /// Fake OpenSSL process handler that simulates `openssl req` and
  /// `openssl pkcs12 -export`, recording invoked commands and env vars.
  CaptureProcess fakeOpenSsl({
    required List<({List<String> argv, Map<String, String>? env})> calls,
  }) =>
      (
        argv, {
        workingDirectory,
        env,
        unsetEnv,
        includeParentEnvironment = true,
        timeout,
        stdin,
      }) async {
        calls.add((argv: argv, env: env));
        if (argv.length >= 2 && argv[0] == 'openssl' && argv[1] == 'req') {
          final keyOut = argv[argv.indexOf('-keyout') + 1];
          final csrOut = argv[argv.indexOf('-out') + 1];
          File(keyOut).writeAsStringSync(
            '-----BEGIN PRIVATE KEY-----\n'
            'GENERATED_RSA_KEY\n'
            '-----END PRIVATE KEY-----\n',
          );
          File(csrOut).writeAsStringSync(
            '-----BEGIN CERTIFICATE REQUEST-----\n'
            'GENERATED_CSR\n'
            '-----END CERTIFICATE REQUEST-----\n',
          );
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        }
        if (argv.length >= 2 && argv[0] == 'openssl' && argv[1] == 'pkcs12') {
          final p12Out = argv[argv.indexOf('-out') + 1];
          File(p12Out).writeAsBytesSync(utf8.encode('FAKE-PKCS12-ARCHIVE'));
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        }
        return (exitCode: ExitCode.success, stdout: '', stderr: '');
      };

  group('certsSync (readonly: true)', () {
    test('verifies existing valid cert & profile, exports decrypted artifacts '
        'with chmod 0600 on p12, and never mutates vault or ASC', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'vault-passphrase',
        cipher: fastCipher,
      );

      final certPath = CertVault.appleCertPath('distribution', 'CERT1');
      final p12Path = CertVault.appleP12Path('distribution', 'CERT1');
      final profilePath = CertVault.appleProfilePath(
        'ios_app_store',
        'com.example.app',
      );
      await vault.writeBytes(certPath, Uint8List.fromList([1, 2, 3]));
      await vault.writeBytes(p12Path, Uint8List.fromList([4, 5, 6]));
      await vault.writeMetadata(
        certPath,
        CertMetadata(
          id: 'CERT1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Apple Distribution',
          expiresAt: DateTime.utc(2027, 6),
          extra: {'certificateType': 'DISTRIBUTION', 'p12Path': p12Path},
        ),
      );
      await vault.writeBytes(profilePath, Uint8List.fromList([7, 8, 9]));
      await vault.writeMetadata(
        profilePath,
        CertMetadata(
          id: 'PROF1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'AppStore com.example.app',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'profileType': 'IOS_APP_STORE',
            'certificateId': 'CERT1',
          },
        ),
      );

      var httpCalled = false;
      final chmodCalls = <List<String>>[];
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
              chmodCalls.add(argv);
              return ExitCode.success;
            },
      );

      final verb = certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          exportDirectory: 'build/certs_out',
          cipher: fastCipher,
        ),
        transport: (_) async {
          httpCalled = true;
          return _jsonResponse({});
        },
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );

      final code = await verb(ctx);
      expect(code, ExitCode.success);
      expect(httpCalled, isFalse);
      expect(backend.commits, isEmpty);

      // Exported artifacts exist and match decrypted contents.
      final outDir = p.join(root.path, 'build', 'certs_out');
      expect(
        File(p.join(outDir, 'CERT1.cer')).readAsBytesSync(),
        [1, 2, 3],
      );
      expect(
        File(p.join(outDir, 'CERT1.p12')).readAsBytesSync(),
        [4, 5, 6],
      );
      expect(
        File(
          p.join(outDir, 'ios_app_store_com.example.app.mobileprovision'),
        ).readAsBytesSync(),
        [7, 8, 9],
      );
      expect(
        chmodCalls.any(
          (a) =>
              a.length == 3 &&
              a[0] == 'chmod' &&
              a[1] == '0600' &&
              a[2].endsWith('CERT1.p12'),
        ),
        isTrue,
      );
    });

    test('fails with ExitCode.taskFailed when cert or profile is missing or '
        'expired and refuses unsafe exportDirectory', () async {
      final backend = MemoryVaultBackend(readonly: true);
      final ctx = makeContext();

      final missingCode = await syncCertificates(
        ctx,
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(missingCode, ExitCode.taskFailed);
      expect(backend.commits, isEmpty);

      final unsafeDirCode = await syncCertificates(
        ctx,
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          exportDirectory: '/etc/evil_export',
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(unsafeDirCode, ExitCode.invalidFile);
    });

    test('exports multiple profile types for the same bundleId without '
        'colliding', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'vault-passphrase',
        cipher: fastCipher,
      );

      final certPath = CertVault.appleCertPath('distribution', 'CERT1');
      final keyPath = CertVault.appleKeyPath('distribution', 'CERT1');
      final p12Path = CertVault.appleP12Path('distribution', 'CERT1');
      final storeProfilePath = CertVault.appleProfilePath(
        'ios_app_store',
        'com.example.app',
      );
      final adhocProfilePath = CertVault.appleProfilePath(
        'ios_app_adhoc',
        'com.example.app',
      );

      await vault.writeBytes(certPath, Uint8List.fromList([1, 2]));
      await vault.writeBytes(keyPath, Uint8List.fromList([3, 4]));
      await vault.writeBytes(p12Path, Uint8List.fromList([5, 6]));
      await vault.writeMetadata(
        certPath,
        CertMetadata(
          id: 'CERT1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Apple Distribution',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'certificateType': 'DISTRIBUTION',
            'keyPath': keyPath,
            'p12Path': p12Path,
          },
        ),
      );
      await vault.writeBytes(storeProfilePath, Uint8List.fromList([10, 11]));
      await vault.writeMetadata(
        storeProfilePath,
        CertMetadata(
          id: 'PROF_STORE',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'AppStore com.example.app',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'profileType': 'IOS_APP_STORE',
            'certificateId': 'CERT1',
          },
        ),
      );
      await vault.writeBytes(adhocProfilePath, Uint8List.fromList([20, 21]));
      await vault.writeMetadata(
        adhocProfilePath,
        CertMetadata(
          id: 'PROF_ADHOC',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'AdHoc com.example.app',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'profileType': 'IOS_APP_ADHOC',
            'certificateId': 'CERT1',
          },
        ),
      );

      final code = await syncCertificates(
        makeContext(),
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppAdhoc,
              profileName: 'AdHoc com.example.app',
            ),
          ],
          exportDirectory: 'build/multi_profiles',
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );

      expect(code, ExitCode.success);
      final outDir = p.join(root.path, 'build', 'multi_profiles');
      expect(
        File(
          p.join(outDir, 'ios_app_store_com.example.app.mobileprovision'),
        ).readAsBytesSync(),
        [10, 11],
      );
      expect(
        File(
          p.join(outDir, 'ios_app_adhoc_com.example.app.mobileprovision'),
        ).readAsBytesSync(),
        [20, 21],
      );
    });

    test('fails readonly sync when referenced keyPath or p12Path is missing '
        'from vault', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'vault-passphrase',
        cipher: fastCipher,
      );

      final certPath = CertVault.appleCertPath('distribution', 'CERT1');
      final keyPath = CertVault.appleKeyPath('distribution', 'CERT1');
      final p12Path = CertVault.appleP12Path('distribution', 'CERT1');
      final profilePath = CertVault.appleProfilePath(
        'ios_app_store',
        'com.example.app',
      );

      await vault.writeBytes(certPath, Uint8List.fromList([1, 2]));
      await vault.writeMetadata(
        certPath,
        CertMetadata(
          id: 'CERT1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Apple Distribution',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'certificateType': 'DISTRIBUTION',
            'keyPath': keyPath,
            'p12Path': p12Path,
          },
        ),
      );
      await vault.writeBytes(profilePath, Uint8List.fromList([7, 8]));
      await vault.writeMetadata(
        profilePath,
        CertMetadata(
          id: 'PROF1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'AppStore com.example.app',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'profileType': 'IOS_APP_STORE',
            'certificateId': 'CERT1',
          },
        ),
      );

      // Missing both keyPath and p12Path -> must fail.
      final missingBothCode = await syncCertificates(
        makeContext(),
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(missingBothCode, ExitCode.taskFailed);
      expect(logs.join('\n'), contains('missing private key bytes'));
      expect(logs.join('\n'), contains('missing PKCS#12 bytes'));

      // Adding keyPath while p12Path is still missing -> must still fail.
      logs.clear();
      await vault.writeBytes(keyPath, Uint8List.fromList([3, 4]));
      final missingP12Code = await syncCertificates(
        makeContext(),
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(missingP12Code, ExitCode.taskFailed);
      expect(logs.join('\n'), contains('missing PKCS#12 bytes'));

      // Adding p12Path completes the bundle -> must now succeed!
      await vault.writeBytes(p12Path, Uint8List.fromList([5, 6]));
      final completeCode = await syncCertificates(
        makeContext(),
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(completeCode, ExitCode.success);
    });
  });

  group('certsSync (readonly: false)', () {
    test(
      'creates missing cert (CSR -> ASC -> .p12) and Ad Hoc profile with '
      'enabled devices, stores encrypted vault entries, and commits',
      () async {
        final backend = MemoryVaultBackend();
        final openSslCalls =
            <({List<String> argv, Map<String, String>? env})>[];
        final ascRequests = <ShipHttpRequest>[];

        final ctx = makeContext(
          env: const {'GITHUB_ACTIONS': 'true'},
          collectWith: fakeOpenSsl(calls: openSslCalls),
        );

        final code = await syncCertificates(
          ctx,
          CertSyncConfig.backend(
            backend: backend,
            passphrase: const InlineSecret('admin-vault-pass'),
            readonly: false,
            ascApiKey: _testAscKey,
            appleTargets: const [
              AppleCertSyncTarget(
                bundleId: 'com.example.app',
                certificateType: AppleCertificateType.distribution,
                profileType: AppleProfileType.iosAppAdhoc,
                profileName: 'AdHoc com.example.app',
                teamId: 'TEAM999',
              ),
            ],
            cipher: fastCipher,
          ),
          transport: (request) async {
            ascRequests.add(request);
            final path = request.uri.path;
            if (request.method == 'GET' && path.endsWith('/certificates')) {
              return _jsonResponse({'data': const <Object>[]});
            }
            if (request.method == 'POST' && path.endsWith('/certificates')) {
              return _jsonResponse(
                {
                  'data': {
                    'id': 'NEWCERT1',
                    'type': 'certificates',
                    'attributes': {
                      'name': 'Apple Distribution: Example',
                      'certificateType': 'DISTRIBUTION',
                      'serialNumber': 'SN001',
                      'expirationDate': '2027-12-01T00:00:00Z',
                      'certificateContent': base64.encode([0x30, 0x82, 0x01]),
                    },
                  },
                },
                statusCode: 201,
              );
            }
            if (request.method == 'GET' && path.endsWith('/profiles')) {
              return _jsonResponse({'data': const <Object>[]});
            }
            if (request.method == 'GET' && path.endsWith('/bundleIds')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'BUNDLE1',
                    'type': 'bundleIds',
                    'attributes': {
                      'identifier': 'com.example.app',
                      'name': 'Example App',
                      'platform': 'IOS',
                    },
                  },
                ],
              });
            }
            if (request.method == 'GET' && path.endsWith('/devices')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'DEV_ENABLED',
                    'type': 'devices',
                    'attributes': {
                      'name': 'iPhone 16',
                      'udid': 'UDID-1',
                      'platform': 'IOS',
                      'status': 'ENABLED',
                    },
                  },
                  {
                    'id': 'DEV_DISABLED',
                    'type': 'devices',
                    'attributes': {
                      'name': 'Old iPhone',
                      'udid': 'UDID-2',
                      'platform': 'IOS',
                      'status': 'DISABLED',
                    },
                  },
                ],
              });
            }
            if (request.method == 'POST' && path.endsWith('/profiles')) {
              final body =
                  jsonDecode(utf8.decode(request.bodyBytes!))
                      as Map<String, Object?>;
              final rels =
                  (body['data']! as Map<String, Object?>)['relationships']!
                      as Map<String, Object?>;
              final deviceData =
                  (rels['devices']! as Map<String, Object?>)['data']!
                      as List<Object?>;
              // Only ENABLED devices should be included.
              expect(deviceData, hasLength(1));
              expect(
                (deviceData.single! as Map<String, Object?>)['id'],
                'DEV_ENABLED',
              );
              return _jsonResponse(
                {
                  'data': {
                    'id': 'NEWPROF1',
                    'type': 'profiles',
                    'attributes': {
                      'name': 'AdHoc com.example.app',
                      'profileType': 'IOS_APP_ADHOC',
                      'profileState': 'ACTIVE',
                      'uuid': 'uuid-adhoc-1',
                      'expirationDate': '2027-12-01T00:00:00Z',
                      'profileContent': base64.encode(
                        utf8.encode('MOBILEPROVISION-ADHOC'),
                      ),
                    },
                  },
                },
                statusCode: 201,
              );
            }
            fail('unexpected request: ${request.method} ${request.uri}');
          },
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
          host: ShipHost.fake(isLinux: true),
        );

        expect(code, ExitCode.success);
        expect(backend.commits, hasLength(1));

        // Verify OpenSSL pkcs12 used env:XTASK_P12_EXPORT_PASS with a generated
        // password that is NEVER present in argv!
        final pkcs12Call = openSslCalls.firstWhere(
          (c) => c.argv.length >= 2 && c.argv[1] == 'pkcs12',
        );
        final generatedPass = pkcs12Call.env?['XTASK_P12_EXPORT_PASS'];
        expect(generatedPass, isNotNull);
        expect(generatedPass!.length, 32);
        expect(pkcs12Call.argv.join(' '), isNot(contains(generatedPass)));

        // Verify encrypted cert, key, p12, p12.pass, profile, and metadata.
        final vault = CertVault(
          backend: backend,
          passphrase: 'admin-vault-pass',
          cipher: fastCipher,
        );
        final certPath = CertVault.appleCertPath('distribution', 'NEWCERT1');
        final keyPath = CertVault.appleKeyPath('distribution', 'NEWCERT1');
        final p12Path = CertVault.appleP12Path('distribution', 'NEWCERT1');
        final profilePath = CertVault.appleProfilePath(
          'ios_app_adhoc',
          'com.example.app',
        );

        expect(await vault.readBytes(certPath), [0x30, 0x82, 0x01]);
        expect(
          utf8.decode((await vault.readBytes(keyPath))!),
          contains('GENERATED_RSA_KEY'),
        );
        expect(
          utf8.decode((await vault.readBytes(p12Path))!),
          'FAKE-PKCS12-ARCHIVE',
        );
        expect(
          utf8.decode((await vault.readBytes('$p12Path.pass'))!),
          generatedPass,
        );
        expect(
          utf8.decode((await vault.readBytes(profilePath))!),
          'MOBILEPROVISION-ADHOC',
        );

        final certMeta = await vault.readMetadata(certPath);
        expect(certMeta?.id, 'NEWCERT1');
        expect(certMeta?.teamId, 'TEAM999');
        // Generated password must NEVER be stored inside CertMetadata.
        expect(certMeta?.extra.values, isNot(contains(generatedPass)));

        final profMeta = await vault.readMetadata(profilePath);
        expect(profMeta?.id, 'NEWPROF1');
        expect(profMeta?.extra['certificateId'], 'NEWCERT1');
      },
    );

    test('repairs expired cert & INVALID profile, deletes stale entries, and '
        'subsequent certsCheck exits 0', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'repair-pass',
        cipher: fastCipher,
      );

      // Seed expired cert and stale profile in vault.
      final oldCertPath = CertVault.appleCertPath('distribution', 'OLDCERT');
      final oldKeyPath = CertVault.appleKeyPath('distribution', 'OLDCERT');
      final oldP12Path = CertVault.appleP12Path('distribution', 'OLDCERT');
      final profilePath = CertVault.appleProfilePath(
        'ios_app_store',
        'com.example.app',
      );
      await vault.writeBytes(oldCertPath, Uint8List.fromList([1]));
      await vault.writeBytes(oldKeyPath, Uint8List.fromList([2]));
      await vault.writeBytes(oldP12Path, Uint8List.fromList([3]));
      await vault.writeMetadata(
        oldCertPath,
        CertMetadata(
          id: 'OLDCERT',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Expired Cert',
          expiresAt: DateTime.utc(2026, 11),
          extra: {
            'certificateType': 'DISTRIBUTION',
            'keyPath': oldKeyPath,
            'p12Path': oldP12Path,
          },
        ),
      );
      await vault.writeBytes(profilePath, Uint8List.fromList([4]));
      await vault.writeMetadata(
        profilePath,
        CertMetadata(
          id: 'OLDPROF',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'AppStore com.example.app',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'profileType': 'IOS_APP_STORE',
            'certificateId': 'OLDCERT',
          },
        ),
      );

      final deletedProfiles = <String>[];
      final openSslCalls = <({List<String> argv, Map<String, String>? env})>[];
      final ctx = makeContext(collectWith: fakeOpenSsl(calls: openSslCalls));

      final syncCode = await syncCertificates(
        ctx,
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('repair-pass'),
          readonly: false,
          ascApiKey: _testAscKey,
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          cipher: fastCipher,
        ),
        transport: (request) async {
          final path = request.uri.path;
          if (request.method == 'GET' && path.endsWith('/certificates')) {
            return _jsonResponse({'data': const <Object>[]});
          }
          if (request.method == 'POST' && path.endsWith('/certificates')) {
            return _jsonResponse(
              {
                'data': {
                  'id': 'FRESH_CERT',
                  'type': 'certificates',
                  'attributes': {
                    'name': 'Apple Distribution Fresh',
                    'certificateType': 'DISTRIBUTION',
                    'serialNumber': 'SN2',
                    'expirationDate': '2027-12-01T00:00:00Z',
                    'certificateContent': base64.encode([9, 9, 9]),
                  },
                },
              },
              statusCode: 201,
            );
          }
          if (request.method == 'GET' && path.endsWith('/profiles')) {
            return _jsonResponse({
              'data': [
                {
                  'id': 'OLDPROF',
                  'type': 'profiles',
                  'attributes': {
                    'name': 'AppStore com.example.app',
                    'profileType': 'IOS_APP_STORE',
                    'profileState': 'INVALID',
                    'uuid': 'old-uuid',
                    'expirationDate': '2027-06-01T00:00:00Z',
                  },
                },
              ],
            });
          }
          if (request.method == 'DELETE' &&
              path.endsWith('/profiles/OLDPROF')) {
            deletedProfiles.add('OLDPROF');
            return ShipHttpResponse(statusCode: 204);
          }
          if (request.method == 'GET' && path.endsWith('/bundleIds')) {
            return _jsonResponse({
              'data': [
                {
                  'id': 'BID1',
                  'type': 'bundleIds',
                  'attributes': {
                    'identifier': 'com.example.app',
                    'name': 'App',
                    'platform': 'IOS',
                  },
                },
              ],
            });
          }
          if (request.method == 'POST' && path.endsWith('/profiles')) {
            return _jsonResponse(
              {
                'data': {
                  'id': 'FRESH_PROF',
                  'type': 'profiles',
                  'attributes': {
                    'name': 'AppStore com.example.app',
                    'profileType': 'IOS_APP_STORE',
                    'profileState': 'ACTIVE',
                    'uuid': 'fresh-uuid',
                    'expirationDate': '2027-12-01T00:00:00Z',
                    'profileContent': base64.encode([8, 8, 8]),
                  },
                },
              },
              statusCode: 201,
            );
          }
          fail('unexpected request: ${request.method} ${request.uri}');
        },
        jwtSigner: _FakeEs256Signer(),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );

      expect(syncCode, ExitCode.success);
      expect(deletedProfiles, ['OLDPROF']);
      // Stale expired cert entry must have been removed from the vault.
      expect(await vault.readBytes(oldCertPath), isNull);
      expect(await vault.readMetadata(oldCertPath), isNull);

      // Running certsCheck after repair must exit 0!
      final checkCode = await checkCertificates(
        ctx,
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('repair-pass'),
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(checkCode, ExitCode.success);
    });

    test('reuses valid vault cert & active ASC profile without mutating or '
        'committing', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'reuse-pass',
        cipher: fastCipher,
      );

      final certPath = CertVault.appleCertPath('distribution', 'KEEP_CERT');
      final keyPath = CertVault.appleKeyPath('distribution', 'KEEP_CERT');
      final p12Path = CertVault.appleP12Path('distribution', 'KEEP_CERT');
      final profilePath = CertVault.appleProfilePath(
        'ios_app_store',
        'com.example.app',
      );
      await vault.writeBytes(certPath, Uint8List.fromList([1, 2]));
      await vault.writeBytes(keyPath, Uint8List.fromList([3, 4]));
      await vault.writeBytes(p12Path, Uint8List.fromList([5, 6]));
      await vault.writeMetadata(
        certPath,
        CertMetadata(
          id: 'KEEP_CERT',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Valid Dist',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'certificateType': 'DISTRIBUTION',
            'keyPath': keyPath,
            'p12Path': p12Path,
          },
        ),
      );
      await vault.writeBytes(profilePath, Uint8List.fromList([7, 8]));
      await vault.writeMetadata(
        profilePath,
        CertMetadata(
          id: 'KEEP_PROF',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'AppStore com.example.app',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'profileType': 'IOS_APP_STORE',
            'certificateId': 'KEEP_CERT',
          },
        ),
      );

      var mutatingHttpCalls = 0;
      final code = await syncCertificates(
        makeContext(),
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('reuse-pass'),
          readonly: false,
          ascApiKey: _testAscKey,
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          cipher: fastCipher,
        ),
        transport: (request) async {
          if (request.method != 'GET') {
            mutatingHttpCalls++;
          }
          if (request.uri.path.endsWith('/certificates')) {
            return _jsonResponse({
              'data': [
                {
                  'id': 'KEEP_CERT',
                  'type': 'certificates',
                  'attributes': {
                    'name': 'Valid Dist',
                    'certificateType': 'DISTRIBUTION',
                    'serialNumber': 'SN1',
                    'expirationDate': '2027-06-01T00:00:00Z',
                  },
                },
              ],
            });
          }
          return _jsonResponse({
            'data': [
              {
                'id': 'KEEP_PROF',
                'type': 'profiles',
                'attributes': {
                  'name': 'AppStore com.example.app',
                  'profileType': 'IOS_APP_STORE',
                  'profileState': 'ACTIVE',
                  'uuid': 'u-keep',
                  'expirationDate': '2027-06-01T00:00:00Z',
                },
              },
            ],
          });
        },
        jwtSigner: _FakeEs256Signer(),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );

      expect(code, ExitCode.success);
      expect(mutatingHttpCalls, 0);
      expect(backend.commits, isEmpty);
    });

    test('shares one cert across multiple targets and returns '
        'ExitCode.continuationFailed (4) if commitAndPush fails after ASC '
        'mutation', () async {
      final innerBackend = MemoryVaultBackend();
      final failingBackend = _FailingCommitBackend(innerBackend);
      var certPosts = 0;
      var profilePosts = 0;

      final openSslCalls = <({List<String> argv, Map<String, String>? env})>[];
      final ctx = makeContext(collectWith: fakeOpenSsl(calls: openSslCalls));

      final code = await syncCertificates(
        ctx,
        CertSyncConfig.backend(
          backend: failingBackend,
          passphrase: const InlineSecret('pass-123'),
          readonly: false,
          ascApiKey: _testAscKey,
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app1',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore 1',
            ),
            AppleCertSyncTarget(
              bundleId: 'com.example.app2',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore 2',
            ),
          ],
          cipher: fastCipher,
        ),
        transport: (request) async {
          final path = request.uri.path;
          if (request.method == 'GET' && path.endsWith('/certificates')) {
            return _jsonResponse({'data': const <Object>[]});
          }
          if (request.method == 'POST' && path.endsWith('/certificates')) {
            certPosts++;
            return _jsonResponse(
              {
                'data': {
                  'id': 'SHARED_CERT',
                  'type': 'certificates',
                  'attributes': {
                    'name': 'Shared Dist',
                    'certificateType': 'DISTRIBUTION',
                    'serialNumber': 'SN',
                    'expirationDate': '2027-12-01T00:00:00Z',
                    'certificateContent': base64.encode([1, 2, 3]),
                  },
                },
              },
              statusCode: 201,
            );
          }
          if (request.method == 'GET' && path.endsWith('/profiles')) {
            return _jsonResponse({'data': const <Object>[]});
          }
          if (request.method == 'GET' && path.endsWith('/bundleIds')) {
            final idFilter = request.uri.queryParameters['filter[identifier]']!;
            return _jsonResponse({
              'data': [
                {
                  'id': 'BID_$idFilter',
                  'type': 'bundleIds',
                  'attributes': {
                    'identifier': idFilter,
                    'name': idFilter,
                    'platform': 'IOS',
                  },
                },
              ],
            });
          }
          if (request.method == 'POST' && path.endsWith('/profiles')) {
            profilePosts++;
            return _jsonResponse(
              {
                'data': {
                  'id': 'PROF_$profilePosts',
                  'type': 'profiles',
                  'attributes': {
                    'name': 'AppStore $profilePosts',
                    'profileType': 'IOS_APP_STORE',
                    'profileState': 'ACTIVE',
                    'uuid': 'u-$profilePosts',
                    'expirationDate': '2027-12-01T00:00:00Z',
                    'profileContent': base64.encode([7, 7]),
                  },
                },
              },
              statusCode: 201,
            );
          }
          fail('unexpected request: ${request.method} ${request.uri}');
        },
        jwtSigner: _FakeEs256Signer(),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );

      expect(certPosts, 1);
      expect(profilePosts, 2);
      expect(code, ExitCode.continuationFailed);
    });

    test('returns ExitCode.invalidFile when ascApiKey missing and preserves '
        'ExitCode.missingTool when openssl missing', () async {
      final backend = MemoryVaultBackend();
      final missingKeyCode = await syncCertificates(
        makeContext(),
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('p'),
          readonly: false,
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore',
            ),
          ],
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(missingKeyCode, ExitCode.invalidFile);

      final missingOpenSslCtx = makeContext(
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
              stderr: 'openssl not found',
            ),
      );
      final missingToolCode = await syncCertificates(
        missingOpenSslCtx,
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('p'),
          readonly: false,
          ascApiKey: _testAscKey,
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore',
            ),
          ],
          cipher: fastCipher,
        ),
        transport: (_) async => _jsonResponse({'data': const <Object>[]}),
        jwtSigner: _FakeEs256Signer(),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(missingToolCode, ExitCode.missingTool);
    });
  });

  group('certsCheck', () {
    test('audits Apple/Android/Windows entries, returns 0 when valid and 1 '
        'when expiring or expired', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'check-pass',
        cipher: fastCipher,
      );

      await vault.writeMetadata(
        CertVault.appleCertPath('distribution', 'C1'),
        CertMetadata(
          id: 'C1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.ios',
          displayName: 'Apple Dist',
          expiresAt: DateTime.utc(2027, 6),
        ),
      );
      await vault.writeMetadata(
        CertVault.androidKeystorePath('com.example.android'),
        CertMetadata(
          id: 'A1',
          platform: VaultPlatform.android,
          kind: VaultEntryKind.androidKeystore,
          identifier: 'com.example.android',
          displayName: 'Android Upload',
          expiresAt: DateTime.utc(2035),
        ),
      );
      await vault.writeMetadata(
        CertVault.windowsPfxPath('com.example.win'),
        CertMetadata(
          id: 'W1',
          platform: VaultPlatform.windows,
          kind: VaultEntryKind.windowsPfx,
          identifier: 'com.example.win',
          displayName: 'Windows PFX',
          expiresAt: DateTime.utc(2027, 5),
        ),
      );

      final ctx = makeContext();
      final okVerb = certsCheck(
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('check-pass'),
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(await okVerb(ctx), ExitCode.success);
      expect(logs.join('\n'), contains('VALID'));
      expect(logs.join('\n'), contains('3 valid, 0 expiring soon, 0 expired'));

      // Adding an expiring-soon Windows cert must cause ExitCode.taskFailed.
      await vault.writeMetadata(
        CertVault.windowsPfxPath('com.example.win2'),
        CertMetadata(
          id: 'W2',
          platform: VaultPlatform.windows,
          kind: VaultEntryKind.windowsPfx,
          identifier: 'com.example.win2',
          displayName: 'Expiring PFX',
          expiresAt: DateTime.utc(2026, 12, 10),
        ),
      );

      logs.clear();
      final warnCode = await checkCertificates(
        ctx,
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('check-pass'),
          cipher: fastCipher,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect(warnCode, ExitCode.taskFailed);
      expect(logs.join('\n'), contains('EXPIRING'));
    });

    test('includes live ASC portal certificates & INVALID profiles when '
        'ascApiKey is provided', () async {
      final backend = MemoryVaultBackend();
      final ctx = makeContext();

      final code = await checkCertificates(
        ctx,
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('check-pass'),
          ascApiKey: _testAscKey,
          cipher: fastCipher,
        ),
        transport: (request) async {
          if (request.uri.path.endsWith('/certificates')) {
            return _jsonResponse({
              'data': [
                {
                  'id': 'LIVE_C1',
                  'type': 'certificates',
                  'attributes': {
                    'name': 'Live Cert',
                    'certificateType': 'DISTRIBUTION',
                    'serialNumber': 'SN1',
                    'expirationDate': '2027-10-01T00:00:00Z',
                  },
                },
              ],
            });
          }
          return _jsonResponse({
            'data': [
              {
                'id': 'LIVE_P1',
                'type': 'profiles',
                'attributes': {
                  'name': 'Broken Profile',
                  'profileType': 'IOS_APP_STORE',
                  'profileState': 'INVALID',
                  'uuid': 'u-broken',
                  'expirationDate': '2027-10-01T00:00:00Z',
                },
              },
            ],
          });
        },
        jwtSigner: _FakeEs256Signer(),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );

      expect(code, ExitCode.taskFailed);
      final output = logs.join('\n');
      expect(output, contains('asc://certificates/LIVE_C1'));
      expect(output, contains('asc://profiles/LIVE_P1'));
      expect(output, contains('EXPIRED'));
    });
  });

  group('parseDevicesFile & appleDevicesRegister', () {
    test('parses Fastlane TSV with comments, header, BOM, and optional '
        'platform', () {
      const content =
          '\uFEFF# Fastlane devices export\r\n'
          '\r\n'
          'Device ID\tDevice Name\tDevice Platform\r\n'
          '00008030-0011223344556677\tQA iPhone 16\tios\r\n'
          'MAC-UDID-9999\tBuild Mac Studio\tmacos\r\n'
          '00008110-AABBCCDDEEFF0011\tQA iPad\r\n';

      final parsed = parseDevicesFile(content);
      expect(parsed, const [
        AppleDeviceEntry(
          udid: '00008030-0011223344556677',
          name: 'QA iPhone 16',
        ),
        AppleDeviceEntry(
          udid: 'MAC-UDID-9999',
          name: 'Build Mac Studio',
          platform: AppleDevicePlatform.macOs,
        ),
        AppleDeviceEntry(
          udid: '00008110-AABBCCDDEEFF0011',
          name: 'QA iPad',
        ),
      ]);
    });

    test('parses CSV with quoted fields, commas, escaped quotes, and rejects '
        'malformed rows', () {
      const csv = '''
# CSV device list
udid,name,platform
00008030-AAAABBBB,"Andrey's iPhone, ""Pro""",ios
00008030-CCCCDDDD,"Office Mac, Studio",MAC_OS
''';
      final parsed = parseDevicesFile(csv);
      expect(parsed, const [
        AppleDeviceEntry(
          udid: '00008030-AAAABBBB',
          name: 'Andrey\'s iPhone, "Pro"',
        ),
        AppleDeviceEntry(
          udid: '00008030-CCCCDDDD',
          name: 'Office Mac, Studio',
          platform: AppleDevicePlatform.macOs,
        ),
      ]);

      expect(
        () => parseDevicesFile('only-one-column'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('line 1'),
          ),
        ),
      );
      expect(
        () => parseDevicesFile('udid-1,Device,android'),
        throwsFormatException,
      );
      expect(
        () => parseDevicesFile('udid-1,"unclosed'),
        throwsFormatException,
      );
    });

    test('idempotently registers only new UDIDs and skips existing or '
        'duplicate entries', () async {
      final devicesFile = File(p.join(root.path, 'devices.tsv'))
        ..writeAsStringSync(
          'Device ID\tDevice Name\n'
          '00008030-EXISTING\tAlready Registered\n'
          '00008030-NEWONE\tNew iPhone\n'
          '00008030-newone\tDuplicate Case Variant\n',
        );

      final registeredUdids = <String>[];
      final ctx = makeContext();

      final verb = appleDevicesRegister(
        AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devicesFile: p.relative(devicesFile.path, from: root.path),
        ),
        transport: (request) async {
          if (request.method == 'GET' &&
              request.uri.path.endsWith('/devices')) {
            return _jsonResponse({
              'data': [
                {
                  'id': 'DEV_EX',
                  'type': 'devices',
                  'attributes': {
                    'name': 'Already Registered',
                    'udid': '00008030-existing',
                    'platform': 'IOS',
                    'status': 'ENABLED',
                  },
                },
              ],
            });
          }
          if (request.method == 'POST' &&
              request.uri.path.endsWith('/devices')) {
            final body =
                jsonDecode(utf8.decode(request.bodyBytes!))
                    as Map<String, Object?>;
            final attrs =
                (body['data']! as Map<String, Object?>)['attributes']!
                    as Map<String, Object?>;
            final udid = attrs['udid']! as String;
            registeredUdids.add(udid);
            return _jsonResponse(
              {
                'data': {
                  'id': 'DEV_NEW',
                  'type': 'devices',
                  'attributes': {
                    'name': attrs['name'],
                    'udid': udid,
                    'platform': attrs['platform'],
                    'status': 'ENABLED',
                  },
                },
              },
              statusCode: 201,
            );
          }
          fail('unexpected request: ${request.method} ${request.uri}');
        },
        jwtSigner: _FakeEs256Signer(),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );

      final code = await verb(ctx);
      expect(code, ExitCode.success);
      expect(registeredUdids, ['00008030-NEWONE']);
      expect(
        logs.join('\n'),
        contains('1 registered, 2 already present (3 total)'),
      );
    });

    test('returns ExitCode.invalidFile on missing file and '
        'ExitCode.continuationFailed (4) on partial failure after registering '
        'a device', () async {
      final ctx = makeContext();
      final missingCode = await registerAppleDevices(
        ctx,
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devicesFile: 'does_not_exist.tsv',
        ),
        transport: (_) async => _jsonResponse({'data': const <Object>[]}),
        jwtSigner: _FakeEs256Signer(),
      );
      expect(missingCode, ExitCode.invalidFile);

      var postCount = 0;
      final partialCode = await registerAppleDevices(
        ctx,
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devices: [
            AppleDeviceEntry(udid: 'U1', name: 'First Device'),
            AppleDeviceEntry(udid: 'U2', name: 'Second Device'),
          ],
        ),
        transport: (request) async {
          if (request.method == 'GET') {
            return _jsonResponse({'data': const <Object>[]});
          }
          postCount++;
          if (postCount == 1) {
            return _jsonResponse(
              {
                'data': {
                  'id': 'D1',
                  'type': 'devices',
                  'attributes': {
                    'name': 'First Device',
                    'udid': 'U1',
                    'platform': 'IOS',
                    'status': 'ENABLED',
                  },
                },
              },
              statusCode: 201,
            );
          }
          return _jsonResponse(
            {
              'errors': [
                {
                  'code': 'ENTITY_ERROR',
                  'title': 'Device limit reached',
                },
              ],
            },
            statusCode: 409,
          );
        },
        jwtSigner: _FakeEs256Signer(),
        now: () => fixedNow,
      );
      expect(partialCode, ExitCode.continuationFailed);
    });
  });
}
