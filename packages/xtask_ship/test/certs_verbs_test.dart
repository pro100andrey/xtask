import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/apple_provisioning.dart';
import 'package:xtask_ship/src/asc_auth.dart';
import 'package:xtask_ship/src/asc_connection.dart';
import 'package:xtask_ship/src/cert_vault.dart';
import 'package:xtask_ship/src/certs_verbs.dart';
import 'package:xtask_ship/src/crypto.dart';
import 'package:xtask_ship/src/http_transport.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

import 'contracts/asc/asc_contract.dart';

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

/// Stores in memory and fails the [failAt]th push with [error].
final class _PushFailsBackend implements VaultBackend {
  _PushFailsBackend(this.error, {this.failAt = 1});

  final Object error;
  final int failAt;
  final delegate = MemoryVaultBackend();
  var _pushes = 0;

  @override
  Future<Uint8List?> readEncrypted(String relativePath) =>
      delegate.readEncrypted(relativePath);

  @override
  Future<void> writeEncrypted(String relativePath, Uint8List bytes) =>
      delegate.writeEncrypted(relativePath, bytes);

  @override
  Future<void> delete(String relativePath) => delegate.delete(relativePath);

  @override
  Future<List<String>> listPaths({String? prefix}) =>
      delegate.listPaths(prefix: prefix);

  @override
  Future<void> commitAndPush(String message) async {
    if (++_pushes == failAt) {
      // The test says what the push fails with.
      // ignore: only_throw_errors
      throw error;
    }
  }
}

/// Pushes certificates, and answers for a profile that it cannot tell.
final class _UnknownProfilePushBackend implements VaultBackend {
  _UnknownProfilePushBackend(this._delegate);

  final MemoryVaultBackend _delegate;
  var _pushes = 0;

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
  Future<void> commitAndPush(String message) => ++_pushes == 1
      ? _delegate.commitAndPush(message)
      : Future.error(
          const VaultPushOutcomeUnknownException('the connection dropped'),
        );
}

final class _RecordingBackend implements VaultBackend {
  _RecordingBackend(this._delegate, this.events);

  final MemoryVaultBackend _delegate;
  final List<String> events;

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
  Future<void> commitAndPush(String message) async {
    events.add('push');
    await _delegate.commitAndPush(message);
  }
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

// Self-signed certificates whose subject OU is a team id, as Apple's are:
// openssl req -x509 -subj "/UID=<team>/CN=.../OU=<team>/O=Example/C=US".
const _teamA = 'AAAAAAAAAA';
const _teamB = 'BBBBBBBBBB';
final Uint8List _certOfTeamA = base64.decode(
  'MIICPDCCAeKgAwIBAgIUMltr5pjhMUFQf0OrUNix38MX7vAwCgYIKoZIzj0EAwIwgYMxGjAY'
  'BgoJkiaJk/IsZAEBDApBQUFBQUFBQUFBMTEwLwYDVQQDDChBcHBsZSBEaXN0cmlidXRpb246'
  'IEV4YW1wbGUgKEFBQUFBQUFBQUEpMRMwEQYDVQQLDApBQUFBQUFBQUFBMRAwDgYDVQQKDAdF'
  'eGFtcGxlMQswCQYDVQQGEwJVUzAeFw0yNjEyMjQxNjExMzRaFw0yNzAxMjMxNjExMzRaMIGD'
  'MRowGAYKCZImiZPyLGQBAQwKQUFBQUFBQUFBQTExMC8GA1UEAwwoQXBwbGUgRGlzdHJpYnV0'
  'aW9uOiBFeGFtcGxlIChBQUFBQUFBQUFBKTETMBEGA1UECwwKQUFBQUFBQUFBQTEQMA4GA1UE'
  'CgwHRXhhbXBsZTELMAkGA1UEBhMCVVMwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQObKbI'
  'vr6sIDDQk2il2bgE14ItRWYEOaMkzjdTaguX309t6AJGCX84SZdHETqKap0+On8ETW2wx/EQ'
  'm6VcPP3sozIwMDAdBgNVHQ4EFgQULZAW5B4IY/k3b/H/qrquH106148wDwYDVR0TAQH/BAUw'
  'AwEB/zAKBggqhkjOPQQDAgNIADBFAiA+/+5RrWzigamMZsr76lC62adVI7Z5gdbtKF3JBjJv'
  'FQIhAMe7efVRqN/LrWckq7+gDwJiq2BWZOOLnKAHZy7gsEXm',
);
final Uint8List _certOfTeamB = base64.decode(
  'MIICPTCCAeKgAwIBAgIUffvNLvlUelPeAT1h/e9i1CmeOhYwCgYIKoZIzj0EAwIwgYMxGjAY'
  'BgoJkiaJk/IsZAEBDApCQkJCQkJCQkJCMTEwLwYDVQQDDChBcHBsZSBEaXN0cmlidXRpb246'
  'IEV4YW1wbGUgKEJCQkJCQkJCQkIpMRMwEQYDVQQLDApCQkJCQkJCQkJCMRAwDgYDVQQKDAdF'
  'eGFtcGxlMQswCQYDVQQGEwJVUzAeFw0yNjEyMjQxNjExMzRaFw0yNzAxMjMxNjExMzRaMIGD'
  'MRowGAYKCZImiZPyLGQBAQwKQkJCQkJCQkJCQjExMC8GA1UEAwwoQXBwbGUgRGlzdHJpYnV0'
  'aW9uOiBFeGFtcGxlIChCQkJCQkJCQkJCKTETMBEGA1UECwwKQkJCQkJCQkJCQjEQMA4GA1UE'
  'CgwHRXhhbXBsZTELMAkGA1UEBhMCVVMwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQKuUWL'
  '9FILdE2kWb9Cb+1EtGQLT9gxJGLR2Fvab7BIdJWt6M+GcEN7LL8PIFkC0JkDlQiiGmVXwlU4'
  'ddqqfwpNozIwMDAdBgNVHQ4EFgQU6X+nX1tsHJvQD7zAnMSKl8Fj0UowDwYDVR0TAQH/BAUw'
  'AwEB/zAKBggqhkjOPQQDAgNJADBGAiEA5Df4YAUhO/ecm8rf4pQ7kIVCDBPGhYin0eO1xwP9'
  'q/oCIQC4D86EgRFGzLYaFwoPQQFMlfT7hN3LXOW0/7c4YxTzBA==',
);

/// App Store Connect holding [certs] and [profiles] (id to name), which issues
/// `NEW_CERT` with [newCert] as its content and `NEW_PROF`.
ShipHttpTransport _fakeAsc(
  List<String> mutations, {
  Map<String, List<int>> certs = const {},
  Map<String, String> profiles = const {},
  List<int> newCert = const [1, 2, 3],
}) => checkedAsc((request) async {
  final path = request.uri.path;
  Map<String, Object?> cert(String id, List<int> der) => {
    'id': id,
    'type': 'certificates',
    'attributes': {
      'name': 'Dist',
      'certificateType': 'DISTRIBUTION',
      'serialNumber': 'SN',
      'expirationDate': '2027-12-01T00:00:00Z',
      'certificateContent': base64.encode(der),
    },
  };
  Map<String, Object?> profile(String id, String name) => {
    'id': id,
    'type': 'profiles',
    'attributes': {
      'name': name,
      'profileType': 'IOS_APP_STORE',
      'profileState': 'ACTIVE',
      'uuid': 'uuid-$id',
      'expirationDate': '2027-12-01T00:00:00Z',
      'profileContent': base64.encode([7, 7]),
    },
  };
  if (request.method != 'GET') {
    mutations.add('${request.method} ${path.split('/').skip(2).join('/')}');
  }
  if (request.method == 'DELETE') {
    return ShipHttpResponse(statusCode: 204);
  }
  if (path.endsWith('/certificates')) {
    return request.method == 'POST'
        ? _jsonResponse({
            'data': cert('NEW_CERT', newCert),
          }, statusCode: 201)
        : _jsonResponse({
            'data': [
              for (final e in certs.entries) cert(e.key, e.value),
            ],
          });
  }
  if (path.endsWith('/profiles')) {
    if (request.method == 'POST') {
      final body =
          jsonDecode(utf8.decode(request.bodyBytes!)) as Map<String, Object?>;
      final data = body['data']! as Map<String, Object?>;
      final attributes = data['attributes']! as Map<String, Object?>;
      return _jsonResponse({
        'data': profile('NEW_PROF', attributes['name']! as String),
      }, statusCode: 201);
    }
    return _jsonResponse({
      'data': [for (final e in profiles.entries) profile(e.key, e.value)],
    });
  }
  if (path.endsWith('/bundleIds')) {
    final id = request.uri.queryParameters['filter[identifier]']!;
    return _jsonResponse({
      'data': [
        {
          'id': 'BID',
          'type': 'bundleIds',
          'attributes': {'identifier': id, 'name': id, 'platform': 'IOS'},
        },
      ],
    });
  }
  fail('unexpected request: ${request.method} ${request.uri}');
});

void main() {
  registerAscContractCheck();

  late Directory root;
  late List<String> logs;
  late VaultFormat fastFormat;
  final fixedNow = DateTime.utc(2026, 12);

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_certs_verbs_');
    logs = [];
    fastFormat = VaultFormat(iterations: 500);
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
        format: fastFormat,
      );

      final certPath = CertVault.appleCertPath('distribution', 'CERT1');
      final p12Path = CertVault.appleP12Path('distribution', 'CERT1');
      final p12PassPath = '$p12Path.pass';
      final profilePath = CertVault.appleProfilePath(
        'ios_app_store',
        'com.example.app',
      );
      await vault.writeBytes(certPath, Uint8List.fromList([1, 2, 3]));
      await vault.writeBytes(p12Path, Uint8List.fromList([4, 5, 6]));
      await vault.writeBytes(
        p12PassPath,
        Uint8List.fromList(utf8.encode('ExportedP12SecretPass')),
      );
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
            'p12Path': p12Path,
            'p12PassPath': p12PassPath,
          },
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
        env: const {'GITHUB_ACTIONS': 'true'},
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
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: (_) async {
            httpCalled = true;
            return _jsonResponse({});
          },
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      );

      final code = await verb(ctx);
      expect(code, ExitCode.success);
      expect(httpCalled, isFalse);
      expect(backend.commits, isEmpty);

      // Exported artifacts exist and match decrypted contents.
      final outDir = p.join(root.path, 'build', 'certs_out');
      expect(
        File(p.join(outDir, 'distribution.cer')).readAsBytesSync(),
        [1, 2, 3],
      );
      expect(
        File(p.join(outDir, 'distribution.p12')).readAsBytesSync(),
        [4, 5, 6],
      );
      expect(
        File(p.join(outDir, 'distribution.p12.pass')).readAsStringSync(),
        'ExportedP12SecretPass',
      );
      expect(
        File(
          p.join(outDir, 'ios_app_store_com.example.app.mobileprovision'),
        ).readAsBytesSync(),
        [7, 8, 9],
      );
      expect(logs, contains('::add-mask::ExportedP12SecretPass'));
      expect(
        chmodCalls.any(
          (a) =>
              a.length == 3 &&
              a[0] == 'chmod' &&
              a[1] == '0600' &&
              a[2].endsWith('distribution.p12'),
        ),
        isTrue,
      );
      expect(
        chmodCalls.any(
          (a) =>
              a.length == 3 &&
              a[0] == 'chmod' &&
              a[1] == '0600' &&
              a[2].endsWith('distribution.p12.pass'),
        ),
        isTrue,
      );
    });

    test('fails with ExitCode.taskFailed when cert or profile is missing or '
        'expired and refuses unsafe exportDirectory', () async {
      final backend = MemoryVaultBackend(readonly: true);
      final ctx = makeContext();

      final missingCode = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(ctx);
      expect(missingCode, ExitCode.taskFailed);
      expect(backend.commits, isEmpty);

      final unsafeDirCode = await certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          exportDirectory: '/etc/evil_export',
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(ctx);
      expect(unsafeDirCode, ExitCode.invalidFile);
    });

    test('exports multiple profile types for the same bundleId without '
        'colliding', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'vault-passphrase',
        format: fastFormat,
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

      final code = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());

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
        format: fastFormat,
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
      final missingBothCode = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());
      expect(missingBothCode, ExitCode.taskFailed);
      expect(logs.join('\n'), contains('missing private key bytes'));
      expect(logs.join('\n'), contains('missing PKCS#12 bytes'));

      // Adding keyPath while p12Path is still missing -> must still fail.
      logs.clear();
      await vault.writeBytes(keyPath, Uint8List.fromList([3, 4]));
      final missingP12Code = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());
      expect(missingP12Code, ExitCode.taskFailed);
      expect(logs.join('\n'), contains('missing PKCS#12 bytes'));

      // Adding p12Path completes the bundle -> must now succeed!
      await vault.writeBytes(p12Path, Uint8List.fromList([5, 6]));
      final completeCode = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());
      expect(completeCode, ExitCode.success);
    });

    test('fails readonly sync on missing p12PassPath or profile/certificate '
        'binding mismatch, prefers dated cert over undated cert, and allows '
        'RUNNER_TEMP exportDirectory', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'vault-passphrase',
        format: fastFormat,
      );

      // Seed an undated cert alongside a dated cert: the dated cert MUST win.
      final undatedPath = CertVault.appleCertPath(
        'distribution',
        'AAA_UNDATED',
      );
      final datedPath = CertVault.appleCertPath('distribution', 'ZZZ_DATED');
      final p12Path = CertVault.appleP12Path('distribution', 'ZZZ_DATED');
      final p12PassPath = '$p12Path.pass';
      final profilePath = CertVault.appleProfilePath(
        'ios_app_store',
        'com.example.app',
      );

      await vault.writeBytes(undatedPath, Uint8List.fromList([9, 9]));
      await vault.writeMetadata(
        undatedPath,
        CertMetadata(
          id: 'AAA_UNDATED',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Undated Cert',
          extra: const {'certificateType': 'DISTRIBUTION'},
        ),
      );
      await vault.writeBytes(datedPath, Uint8List.fromList([1, 2]));
      await vault.writeBytes(p12Path, Uint8List.fromList([3, 4]));
      await vault.writeMetadata(
        datedPath,
        CertMetadata(
          id: 'ZZZ_DATED',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Dated Cert',
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'certificateType': 'DISTRIBUTION',
            'p12Path': p12Path,
            'p12PassPath': p12PassPath,
          },
        ),
      );
      await vault.writeBytes(profilePath, Uint8List.fromList([5, 6]));
      // Intentionally bind profile to the wrong cert ID and omit p12PassPath.
      await vault.writeMetadata(
        profilePath,
        CertMetadata(
          id: 'PROF1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'AppStore com.example.app',
          expiresAt: DateTime.utc(2027, 6),
          extra: const {
            'profileType': 'IOS_APP_STORE',
            'certificateId': 'WRONG_CERT_ID',
          },
        ),
      );

      const targets = [
        AppleCertSyncTarget(
          bundleId: 'com.example.app',
          certificateType: AppleCertificateType.distribution,
          profileType: AppleProfileType.iosAppStore,
          profileName: 'AppStore com.example.app',
        ),
      ];

      logs.clear();
      final badCode = await certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: targets,
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());
      expect(badCode, ExitCode.taskFailed);
      final badLog = logs.join('\n');
      expect(badLog, contains('missing PKCS#12 password bytes'));
      expect(badLog, contains('WRONG_CERT_ID'));
      expect(badLog, contains('ZZZ_DATED'));

      // Fix both p12PassPath and certificateId binding, and export into a
      // directory under RUNNER_TEMP outside root.
      await vault.writeBytes(
        p12PassPath,
        Uint8List.fromList(utf8.encode('RunnerTempPass99')),
      );
      await vault.writeMetadata(
        profilePath,
        CertMetadata(
          id: 'PROF1',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.app',
          displayName: 'AppStore com.example.app',
          expiresAt: DateTime.utc(2027, 6),
          extra: const {
            'profileType': 'IOS_APP_STORE',
            'certificateId': 'ZZZ_DATED',
          },
        ),
      );

      // Verify RUNNER_TEMP genuinely allows paths outside BOTH context.root
      // and Directory.systemTemp (and honors case-insensitive lookup on
      // Windows), while rejecting the same path when RUNNER_TEMP is unset.
      const externalRunnerTemp = '/var/runner_temp_xtask_ship_test';
      const externalExportDir = '$externalRunnerTemp/certs_out';

      final withoutRunnerTempCode = await certsSync(
        CertSyncConfig.backend(
          backend: MemoryVaultBackend(readonly: true),
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: targets,
          exportDirectory: externalExportDir,
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isMacOS: true),
        now: () => fixedNow,
      )(makeContext());
      expect(withoutRunnerTempCode, ExitCode.invalidFile);

      // With RUNNER_TEMP set (and empty vault), _resolveSafeExportDir must
      // accept the path and proceed to readonly vault verification (returning
      // taskFailed for empty vault, NOT invalidFile for refused directory).
      final withRunnerTempCode = await certsSync(
        CertSyncConfig.backend(
          backend: MemoryVaultBackend(readonly: true),
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: targets,
          exportDirectory: externalExportDir,
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isWindows: true),
        now: () => fixedNow,
      )(makeContext(env: const {'runner_temp': externalRunnerTemp}));
      expect(withRunnerTempCode, ExitCode.taskFailed);

      // And a real export into a RUNNER_TEMP directory succeeds end-to-end.
      final runnerTemp = Directory.systemTemp.createTempSync(
        'xtask_runner_temp_',
      );
      addTearDown(() {
        if (runnerTemp.existsSync()) {
          runnerTemp.deleteSync(recursive: true);
        }
      });
      final runnerExportDir = p.join(runnerTemp.path, 'exported_certs');

      final okCode = await certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('vault-passphrase'),
          appleTargets: targets,
          exportDirectory: runnerExportDir,
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isMacOS: true),
        now: () => fixedNow,
      )(makeContext(env: {'RUNNER_TEMP': runnerTemp.path}));
      expect(okCode, ExitCode.success);
      expect(
        File(p.join(runnerExportDir, 'distribution.cer')).readAsBytesSync(),
        [1, 2],
      );
      expect(
        File(
          p.join(runnerExportDir, 'distribution.p12.pass'),
        ).readAsStringSync(),
        'RunnerTempPass99',
      );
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

        final code = await certsSync(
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
            format: fastFormat,
          ),
          connection: AscConnection(
            transport: checkedAsc((request) async {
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
            }),
            jwtSigner: _FakeEs256Signer(),
            now: () => fixedNow,
          ),
          host: ShipHost.fake(isLinux: true),
          now: () => fixedNow,
        )(ctx);

        expect(code, ExitCode.success);
        expect(backend.commits, hasLength(2));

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
          format: fastFormat,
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
        expect(certMeta?.extra['p12PassPath'], '$p12Path.pass');
        // Generated password must NEVER be stored inside CertMetadata.
        expect(certMeta?.extra.values, isNot(contains(generatedPass)));
        // Created ASC certificate ID must be logged immediately on creation.
        expect(
          logs.join('\n'),
          contains(
            'created App Store Connect DISTRIBUTION certificate '
            '`NEWCERT1`',
          ),
        );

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
        format: fastFormat,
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
          teamId: _teamA,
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

      final syncCode = await certsSync(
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
              teamId: _teamA,
            ),
          ],
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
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
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(ctx);

      expect(syncCode, ExitCode.success);
      expect(deletedProfiles, ['OLDPROF']);
      // Stale expired cert entry must have been removed from the vault.
      // A vault answers from what it has read and written, not what another
      // sync did to the files since.
      expect(
        await CertVault(
          backend: backend,
          passphrase: 'vault-passphrase',
          format: fastFormat,
        ).readBytes(oldCertPath),
        isNull,
      );
      expect(
        await CertVault(
          backend: backend,
          passphrase: 'vault-passphrase',
          format: fastFormat,
        ).readMetadata(oldCertPath),
        isNull,
      );

      // Running certsCheck after repair must exit 0!
      final checkCode = await certsCheck(
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('repair-pass'),
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(ctx);
      expect(checkCode, ExitCode.success);
    });

    test('reuses valid vault cert & active ASC profile without mutating or '
        'committing', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'reuse-pass',
        format: fastFormat,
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
      final code = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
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
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());

      expect(code, ExitCode.success);
      expect(mutatingHttpCalls, 0);
      expect(backend.commits, isEmpty);
    });

    // Two targets sharing one certificate; the vault push fails right after
    // the certificate is created in ASC.
    Future<int> runFailingPush({
      required ShipHttpResponse Function() onRevoke,
    }) async {
      var certPosts = 0;
      var profilePosts = 0;
      final innerBackend = MemoryVaultBackend();
      final failingBackend = _FailingCommitBackend(innerBackend);

      final openSslCalls = <({List<String> argv, Map<String, String>? env})>[];
      final ctx = makeContext(collectWith: fakeOpenSsl(calls: openSslCalls));

      final code = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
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
            if (request.method == 'DELETE' &&
                path.endsWith('/certificates/SHARED_CERT')) {
              return onRevoke();
            }
            if (request.method == 'GET' && path.endsWith('/profiles')) {
              return _jsonResponse({'data': const <Object>[]});
            }
            if (request.method == 'GET' && path.endsWith('/bundleIds')) {
              final idFilter =
                  request.uri.queryParameters['filter[identifier]']!;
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
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(ctx);

      expect(certPosts, 1);
      expect(profilePosts, 0);
      return code;
    }

    test('revokes the just-created cert and exits 1 when pushing the vault '
        'fails, before any profile is created', () async {
      var revokes = 0;
      final code = await runFailingPush(
        onRevoke: () {
          revokes++;
          return ShipHttpResponse(statusCode: 204);
        },
      );
      expect(code, ExitCode.taskFailed);
      expect(revokes, 1);
      expect(logs.join('\n'), contains('revoked'));
    });

    test('exits 4 naming the certificate id when the vault push and the '
        'revoke both fail', () async {
      final code = await runFailingPush(
        onRevoke: () => _jsonResponse({'errors': const []}, statusCode: 500),
      );
      expect(code, ExitCode.continuationFailed);
      expect(logs.join('\n'), contains('`SHARED_CERT`'));
      expect(logs.join('\n'), contains('by hand'));
    });

    // One target, no cert in the vault, and an old INVALID profile with the
    // same name in ASC. Events record the order of remote and vault actions.
    Future<int> runProfileReplacement(
      List<String> events, {
      int profilePostStatus = 201,
    }) {
      final openSslCalls = <({List<String> argv, Map<String, String>? env})>[];
      return certsSync(
        CertSyncConfig.backend(
          backend: _RecordingBackend(MemoryVaultBackend(), events),
          passphrase: const InlineSecret('pass-123'),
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
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            final path = request.uri.path;
            final key =
                '${request.method} ${path.split('/').skip(2).join('/')}';
            if (request.method == 'GET' && path.endsWith('/certificates')) {
              return _jsonResponse({'data': const <Object>[]});
            }
            if (request.method == 'POST' && path.endsWith('/certificates')) {
              events.add(key);
              return _jsonResponse({
                'data': {
                  'id': 'NEW_CERT',
                  'type': 'certificates',
                  'attributes': {
                    'name': 'Dist',
                    'certificateType': 'DISTRIBUTION',
                    'serialNumber': 'SN',
                    'expirationDate': '2027-12-01T00:00:00Z',
                    'certificateContent': base64.encode([1, 2, 3]),
                  },
                },
              }, statusCode: 201);
            }
            if (request.method == 'GET' && path.endsWith('/profiles')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'OLD_PROF',
                    'type': 'profiles',
                    'attributes': {
                      'name': 'AppStore',
                      'profileType': 'IOS_APP_STORE',
                      'profileState': 'INVALID',
                      'uuid': 'old',
                      'expirationDate': '2027-06-01T00:00:00Z',
                    },
                  },
                ],
              });
            }
            if (request.method == 'GET' && path.endsWith('/bundleIds')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'BID',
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
              events.add(key);
              if (profilePostStatus != 201) {
                return _jsonResponse({
                  'errors': [
                    {
                      'status': '$profilePostStatus',
                      'code': 'ENTITY_ERROR',
                      'title': 'There is a problem with the request entity',
                      'detail': 'A profile with this name already exists.',
                    },
                  ],
                }, statusCode: profilePostStatus);
              }
              return _jsonResponse({
                'data': {
                  'id': 'NEW_PROF',
                  'type': 'profiles',
                  'attributes': {
                    'name': 'AppStore',
                    'profileType': 'IOS_APP_STORE',
                    'profileState': 'ACTIVE',
                    'uuid': 'new',
                    'expirationDate': '2027-12-01T00:00:00Z',
                    'profileContent': base64.encode([7, 7]),
                  },
                },
              }, statusCode: 201);
            }
            if (request.method == 'DELETE') {
              events.add(key);
              return ShipHttpResponse(statusCode: 204);
            }
            fail('unexpected request: ${request.method} ${request.uri}');
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext(collectWith: fakeOpenSsl(calls: openSslCalls)));
    }

    test('pushes the cert key right after creating it, and deletes the old '
        'profile only after the replacement is created and pushed', () async {
      final events = <String>[];
      final code = await runProfileReplacement(events);
      expect(code, ExitCode.success);
      expect(events, [
        'POST certificates',
        'push',
        'POST profiles',
        'push',
        'DELETE profiles/OLD_PROF',
      ]);
    });

    test('keeps the old profile and reports a name clash when ASC refuses '
        'the replacement', () async {
      final events = <String>[];
      final code = await runProfileReplacement(
        events,
        profilePostStatus: 409,
      );
      // The certificate was created and pushed before the profile failed.
      expect(code, ExitCode.continuationFailed);
      expect(events, ['POST certificates', 'push', 'POST profiles']);
      final output = logs.join('\n');
      expect(output, contains('name clash'));
      expect(output, contains('`OLD_PROF`'));
    });

    test('returns ExitCode.invalidFile when ascApiKey missing and preserves '
        'ExitCode.missingTool when openssl missing', () async {
      final backend = MemoryVaultBackend();
      final missingKeyCode = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());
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
      final missingToolCode = await certsSync(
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
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            if (request.uri.path.endsWith('/bundleIds')) {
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
            return _jsonResponse({'data': const <Object>[]});
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(missingOpenSslCtx);
      expect(missingToolCode, ExitCode.missingTool);
    });

    test('pre-flight validates all bundle IDs and required enabled devices '
        'BEFORE creating any ASC cert or deleting any ASC profile', () async {
      final backend = MemoryVaultBackend();
      var mutatingCalls = 0;

      // Case 1: target #2 has missing bundleId -> zero POST/DELETE calls!
      final missingBundleCode = await certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('preflight-pass'),
          readonly: false,
          ascApiKey: _testAscKey,
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.valid',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore Valid',
            ),
            AppleCertSyncTarget(
              bundleId: 'com.example.missing',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore Missing',
            ),
          ],
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            if (request.method != 'GET') {
              mutatingCalls++;
            }
            if (request.uri.path.endsWith('/profiles')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'EXISTING_P',
                    'type': 'profiles',
                    'attributes': {
                      'name': 'AppStore Valid',
                      'profileType': 'IOS_APP_STORE',
                      'profileState': 'INVALID',
                      'uuid': 'u-old',
                    },
                  },
                ],
              });
            }
            if (request.uri.path.endsWith('/bundleIds')) {
              final filter = request.uri.queryParameters['filter[identifier]'];
              if (filter == 'com.example.valid') {
                return _jsonResponse({
                  'data': [
                    {
                      'id': 'BID_VALID',
                      'type': 'bundleIds',
                      'attributes': {
                        'identifier': 'com.example.valid',
                        'name': 'Valid',
                        'platform': 'IOS',
                      },
                    },
                  ],
                });
              }
              return _jsonResponse({'data': const <Object>[]});
            }
            return _jsonResponse({'data': const <Object>[]});
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext(collectWith: fakeOpenSsl(calls: [])));
      expect(missingBundleCode, ExitCode.taskFailed);
      expect(mutatingCalls, 0);

      // Case 2: Ad Hoc profile with only DISABLED devices fails pre-flight
      // with ExitCode.invalidFile BEFORE creating any ASC certificate.
      final noEnabledDevicesCode = await certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('preflight-pass'),
          readonly: false,
          ascApiKey: _testAscKey,
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.valid',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppAdhoc,
              profileName: 'AdHoc Valid',
            ),
          ],
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            if (request.method != 'GET') {
              mutatingCalls++;
            }
            if (request.uri.path.endsWith('/bundleIds')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'BID_VALID',
                    'type': 'bundleIds',
                    'attributes': {
                      'identifier': 'com.example.valid',
                      'name': 'Valid',
                      'platform': 'IOS',
                    },
                  },
                ],
              });
            }
            if (request.uri.path.endsWith('/devices')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'DEV_OFF',
                    'type': 'devices',
                    'attributes': {
                      'name': 'Disabled iPhone',
                      'udid': '00008030-0011223344556677',
                      'platform': 'IOS',
                      'status': 'DISABLED',
                    },
                  },
                ],
              });
            }
            return _jsonResponse({'data': const <Object>[]});
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext(collectWith: fakeOpenSsl(calls: [])));
      expect(noEnabledDevicesCode, ExitCode.invalidFile);
      expect(mutatingCalls, 0);
    });

    test('renews cert when live ASC expirationDate is expired, updates cached '
        'liveProfiles after deletion, and catches FileSystemException after '
        'commit as ExitCode.continuationFailed (4)', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'live-exp-pass',
        format: fastFormat,
      );

      // Vault metadata falsely claims cert is valid into 2028, while live ASC
      // says it already expired in 2026-11.
      final certPath = CertVault.appleCertPath('distribution', 'STALE_LIVE');
      final keyPath = CertVault.appleKeyPath('distribution', 'STALE_LIVE');
      final p12Path = CertVault.appleP12Path('distribution', 'STALE_LIVE');
      await vault.writeBytes(certPath, Uint8List.fromList([1]));
      await vault.writeBytes(keyPath, Uint8List.fromList([2]));
      await vault.writeBytes(p12Path, Uint8List.fromList([3]));
      await vault.writeMetadata(
        certPath,
        CertMetadata(
          id: 'STALE_LIVE',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Stale Live Cert',
          expiresAt: DateTime.utc(2028),
          extra: {
            'certificateType': 'DISTRIBUTION',
            'keyPath': keyPath,
            'p12Path': p12Path,
          },
        ),
      );

      // Create a regular file at the exportDirectory path so export triggers a
      // FileSystemException AFTER commitAndPush has already succeeded!
      final blockingFile = File(p.join(root.path, 'export_conflict'))
        ..writeAsStringSync('blocking regular file');

      final deletedProfileIds = <String>[];
      var certCreated = false;

      final code = await certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('live-exp-pass'),
          readonly: false,
          ascApiKey: _testAscKey,
          exportDirectory: 'export_conflict',
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            final path = request.uri.path;
            if (request.method == 'GET' && path.endsWith('/certificates')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'STALE_LIVE',
                    'type': 'certificates',
                    'attributes': {
                      'name': 'Stale Live Cert',
                      'certificateType': 'DISTRIBUTION',
                      'serialNumber': 'SN0',
                      'expirationDate': '2026-11-01T00:00:00Z',
                    },
                  },
                ],
              });
            }
            if (request.method == 'POST' && path.endsWith('/certificates')) {
              certCreated = true;
              return _jsonResponse(
                {
                  'data': {
                    'id': 'RENEWED_CERT',
                    'type': 'certificates',
                    'attributes': {
                      'name': 'Renewed Dist',
                      'certificateType': 'DISTRIBUTION',
                      'serialNumber': 'SN1',
                      'expirationDate': '2027-12-01T00:00:00Z',
                      'certificateContent': base64.encode([0x30, 0x82, 0x01]),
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
                    'id': 'DUP_PROF',
                    'type': 'profiles',
                    'attributes': {
                      'name': 'AppStore com.example.app',
                      'profileType': 'IOS_APP_STORE',
                      'profileState': 'ACTIVE',
                      'uuid': 'u-dup',
                      'expirationDate': '2027-06-01T00:00:00Z',
                    },
                  },
                ],
              });
            }
            if (request.method == 'DELETE' &&
                path.endsWith('/profiles/DUP_PROF')) {
              deletedProfileIds.add('DUP_PROF');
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
                    'id': 'NEW_PROF',
                    'type': 'profiles',
                    'attributes': {
                      'name': 'AppStore com.example.app',
                      'profileType': 'IOS_APP_STORE',
                      'profileState': 'ACTIVE',
                      'uuid': 'u-new',
                      'expirationDate': '2027-12-01T00:00:00Z',
                      'profileContent': base64.encode([7, 8, 9]),
                    },
                  },
                },
                statusCode: 201,
              );
            }
            fail('unexpected request: ${request.method} ${request.uri}');
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext(collectWith: fakeOpenSsl(calls: [])));

      expect(blockingFile.existsSync(), isTrue);
      expect(certCreated, isTrue);
      expect(deletedProfileIds, ['DUP_PROF']);
      expect(backend.commits, hasLength(2));
      expect(code, ExitCode.continuationFailed);
      expect(logs.join('\n'), contains('filesystem error'));
    });

    test('recreates cert when referenced p12PassPath is missing in mutable '
        'sync and exports p12.pass with chmod 0600 + CI mask', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'pass-check',
        format: fastFormat,
      );

      // Seed a live, unexpired cert whose referenced p12PassPath is missing!
      final oldCertPath = CertVault.appleCertPath('distribution', 'MISS_PASS');
      final oldKeyPath = CertVault.appleKeyPath('distribution', 'MISS_PASS');
      final oldP12Path = CertVault.appleP12Path('distribution', 'MISS_PASS');
      await vault.writeBytes(oldCertPath, Uint8List.fromList([1]));
      await vault.writeBytes(oldKeyPath, Uint8List.fromList([2]));
      await vault.writeBytes(oldP12Path, Uint8List.fromList([3]));
      await vault.writeMetadata(
        oldCertPath,
        CertMetadata(
          id: 'MISS_PASS',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Missing Pass Cert',
          expiresAt: DateTime.utc(2028),
          extra: {
            'certificateType': 'DISTRIBUTION',
            'keyPath': oldKeyPath,
            'p12Path': oldP12Path,
            'p12PassPath': '$oldP12Path.pass',
          },
        ),
      );

      final chmodCalls = <List<String>>[];
      var certPosts = 0;
      final ctx = makeContext(
        env: const {'GITHUB_ACTIONS': 'true'},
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
        collectWith: fakeOpenSsl(calls: []),
      );

      final code = await certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('pass-check'),
          readonly: false,
          ascApiKey: _testAscKey,
          exportDirectory: 'build/mutable_out',
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            final path = request.uri.path;
            if (request.method == 'GET' && path.endsWith('/certificates')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'MISS_PASS',
                    'type': 'certificates',
                    'attributes': {
                      'name': 'Missing Pass Cert',
                      'certificateType': 'DISTRIBUTION',
                      'serialNumber': 'SN0',
                      'expirationDate': '2028-01-01T00:00:00Z',
                    },
                  },
                ],
              });
            }
            if (request.method == 'POST' && path.endsWith('/certificates')) {
              certPosts++;
              return _jsonResponse(
                {
                  'data': {
                    'id': 'REBUILT_CERT',
                    'type': 'certificates',
                    'attributes': {
                      'name': 'Rebuilt Dist',
                      'certificateType': 'DISTRIBUTION',
                      'serialNumber': 'SN2',
                      'expirationDate': '2028-01-01T00:00:00Z',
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
                    'id': 'REBUILT_PROF',
                    'type': 'profiles',
                    'attributes': {
                      'name': 'AppStore com.example.app',
                      'profileType': 'IOS_APP_STORE',
                      'profileState': 'ACTIVE',
                      'uuid': 'u-rebuilt',
                      'expirationDate': '2028-01-01T00:00:00Z',
                      'profileContent': base64.encode([7, 8, 9]),
                    },
                  },
                },
                statusCode: 201,
              );
            }
            fail('unexpected request: ${request.method} ${request.uri}');
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(ctx);

      expect(code, ExitCode.success);
      expect(certPosts, 1);
      final outDir = p.join(root.path, 'build', 'mutable_out');
      final exportedPass = File(
        p.join(outDir, 'distribution.p12.pass'),
      ).readAsStringSync();
      expect(exportedPass.length, 32);
      expect(logs, contains('::add-mask::$exportedPass'));
      expect(
        chmodCalls.any(
          (a) =>
              a.length == 3 &&
              a[0] == 'chmod' &&
              a[1] == '0600' &&
              a[2].endsWith('distribution.p12.pass'),
        ),
        isTrue,
      );
    });
  });

  group('certsSync between Apple teams', () {
    const passphrase = InlineSecret('team-pass');

    CertVault vaultOn(VaultBackend backend) => CertVault(
      backend: backend,
      passphrase: 'team-pass',
      format: fastFormat,
    );

    String certPathOf(String id) => CertVault.appleCertPath('distribution', id);
    String keyPathOf(String id) => CertVault.appleKeyPath('distribution', id);
    final profilePath = CertVault.appleProfilePath(
      'ios_app_store',
      'com.example.b',
    );

    Future<void> seedCert(
      CertVault vault,
      String id, {
      String? teamId,
      List<int> der = const [1],
    }) async {
      await vault.writeBytes(certPathOf(id), Uint8List.fromList(der));
      await vault.writeBytes(keyPathOf(id), Uint8List.fromList([2]));
      await vault.writeMetadata(
        certPathOf(id),
        CertMetadata(
          id: id,
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.a',
          displayName: id,
          expiresAt: DateTime.utc(2027, 6),
          teamId: teamId,
          extra: {'certificateType': 'DISTRIBUTION', 'keyPath': keyPathOf(id)},
        ),
      );
    }

    Future<void> seedProfile(
      CertVault vault, {
      required String certificateId,
      String id = 'PROF',
      String name = 'B AppStore',
      String? teamId,
    }) async {
      await vault.writeBytes(profilePath, Uint8List.fromList([4]));
      await vault.writeMetadata(
        profilePath,
        CertMetadata(
          id: id,
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.b',
          displayName: name,
          expiresAt: DateTime.utc(2027, 6),
          teamId: teamId,
          extra: {
            'profileType': 'IOS_APP_STORE',
            'certificateId': certificateId,
          },
        ),
      );
    }

    AppleCertSyncTarget target({
      String? teamId,
      String bundleId = 'com.example.b',
      String profileName = 'B AppStore',
    }) => AppleCertSyncTarget(
      bundleId: bundleId,
      certificateType: AppleCertificateType.distribution,
      profileType: AppleProfileType.iosAppStore,
      profileName: profileName,
      teamId: teamId,
    );

    Future<int> sync(
      VaultBackend backend,
      List<AppleCertSyncTarget> targets, {
      ShipHttpTransport? asc,
      String? exportDirectory,
    }) => certsSync(
      CertSyncConfig.backend(
        backend: backend,
        passphrase: passphrase,
        readonly: asc == null,
        ascApiKey: asc == null ? null : _testAscKey,
        appleTargets: targets,
        exportDirectory: exportDirectory,
        format: fastFormat,
      ),
      connection: AscConnection(
        transport: asc,
        jwtSigner: _FakeEs256Signer(),
        now: () => fixedNow,
      ),
      host: ShipHost.fake(isLinux: true),
      now: () => fixedNow,
    )(makeContext(collectWith: fakeOpenSsl(calls: [])));

    Future<void> expectKept(CertVault vault, String id) async {
      expect(await vault.readBytes(certPathOf(id)), isNotNull, reason: id);
      expect(await vault.readBytes(keyPathOf(id)), [2], reason: id);
      expect(await vault.readMetadata(certPathOf(id)), isNotNull, reason: id);
    }

    test('a wrong passphrase is refused before App Store Connect is '
        'changed', () async {
      final backend = MemoryVaultBackend();
      // Nothing of Apple's is saved, so nothing has to be read before a
      // certificate is created.
      await CertVault(
        backend: backend,
        passphrase: 'another-pass',
        format: fastFormat,
      ).writeBytes('android/keystores/a/upload.jks', Uint8List.fromList([1]));
      final mutations = <String>[];

      final code = await sync(backend, [target()], asc: _fakeAsc(mutations));

      expect(code, ExitCode.invalidFile);
      expect(mutations, isEmpty);
      expect(logs.join('\n'), contains('wrong passphrase'));
    });

    test(
      'saves for a new certificate and profile what a later run reads',
      () async {
        final backend = MemoryVaultBackend();

        final code = await sync(
          backend,
          [target(teamId: _teamB)],
          asc: _fakeAsc([], newCert: _certOfTeamB),
        );

        expect(code, ExitCode.success);
        final p12Path = CertVault.appleP12Path('distribution', 'NEW_CERT');
        expect(
          (await vaultOn(
            backend,
          ).readMetadata(certPathOf('NEW_CERT')))!.toJson(),
          {
            'id': 'NEW_CERT',
            'platform': 'apple',
            'kind': 'appleCertificate',
            'identifier': 'com.example.b',
            'displayName': 'Dist',
            'serialNumber': 'SN',
            'sha256Fingerprint': '${crypto.sha256.convert(_certOfTeamB)}',
            'expiresAt': '2027-12-01T00:00:00.000Z',
            'teamId': _teamB,
            'extra': {
              'certificateType': 'DISTRIBUTION',
              'keyPath': keyPathOf('NEW_CERT'),
              'p12Path': p12Path,
              'p12PassPath': '$p12Path.pass',
            },
          },
        );
        expect((await vaultOn(backend).readMetadata(profilePath))!.toJson(), {
          'id': 'NEW_PROF',
          'platform': 'apple',
          'kind': 'appleProfile',
          'identifier': 'com.example.b',
          'displayName': 'B AppStore',
          'sha256Fingerprint': '${crypto.sha256.convert([7, 7])}',
          'expiresAt': '2027-12-01T00:00:00.000Z',
          'teamId': _teamB,
          'extra': {
            'profileType': 'IOS_APP_STORE',
            'profileState': 'ACTIVE',
            'uuid': 'uuid-NEW_PROF',
            'certificateId': 'NEW_CERT',
          },
        });
      },
    );

    /// A certificate with every file a sync saves, beside them a `.p12.pass`
    /// that no metadata names.
    Future<List<String>> seedWholeCert(CertVault vault, String id) async {
      final p12Path = CertVault.appleP12Path('distribution', id);
      final files = [
        certPathOf(id),
        keyPathOf(id),
        p12Path,
        '$p12Path.password',
      ];
      for (final path in [...files, '$p12Path.pass']) {
        await vault.writeBytes(path, Uint8List.fromList([1]));
      }
      await vault.writeMetadata(
        certPathOf(id),
        CertMetadata(
          id: id,
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.b',
          displayName: id,
          expiresAt: DateTime.utc(2027, 6),
          extra: {
            'certificateType': 'DISTRIBUTION',
            'keyPath': keyPathOf(id),
            'p12Path': p12Path,
            'p12PassPath': '$p12Path.password',
          },
        ),
      );
      return files;
    }

    const what = [
      'certificate',
      'private key',
      'PKCS#12',
      'PKCS#12 password',
    ];
    for (var missing = 0; missing < what.length; missing++) {
      test('a saved certificate without its ${what[missing]} is reported, '
          'and replaced with all its files', () async {
        final backend = MemoryVaultBackend();
        final files = await seedWholeCert(vaultOn(backend), 'OLD');
        await seedProfile(vaultOn(backend), certificateId: 'OLD');
        await backend.delete(files[missing]);

        expect(await sync(backend, [target()]), ExitCode.taskFailed);
        expect(
          logs.join('\n'),
          contains('missing ${what[missing]} bytes at `${files[missing]}`'),
        );

        final mutations = <String>[];
        final code = await sync(
          backend,
          [target()],
          asc: _fakeAsc(
            mutations,
            certs: {
              'OLD': const [1],
            },
          ),
        );

        expect(code, ExitCode.success);
        expect(mutations, contains('POST certificates'));
        expect(
          await backend.listPaths(prefix: 'apple/certs'),
          everyElement(contains('NEW_CERT')),
        );
      });
    }

    Future<int> syncNew(
      VaultBackend backend, {
      ShipHttpTransport? asc,
      SecretSource? p12ExportPassword,
      Map<String, String> env = const {},
    }) =>
        certsSync(
          CertSyncConfig.backend(
            backend: backend,
            passphrase: passphrase,
            readonly: false,
            ascApiKey: _testAscKey,
            appleTargets: [target()],
            p12ExportPassword: p12ExportPassword,
            format: fastFormat,
          ),
          connection: AscConnection(
            transport: asc ?? _fakeAsc([]),
            jwtSigner: _FakeEs256Signer(),
            now: () => fixedNow,
          ),
          host: ShipHost.fake(isLinux: true),
          now: () => fixedNow,
        )(
          makeContext(
            env: env,
            collectWith: fakeOpenSsl(calls: []),
          ),
        );

    test('masks the password it generates for a new certificate', () async {
      final backend = MemoryVaultBackend();

      final code = await syncNew(backend, env: {'GITHUB_ACTIONS': 'true'});

      expect(code, ExitCode.success);
      final stored = await vaultOn(backend).readBytes(
        '${CertVault.appleP12Path('distribution', 'NEW_CERT')}.pass',
      );
      expect(logs, contains('::add-mask::${utf8.decode(stored!)}'));
    });

    test('keeps the password and private key out of what a failed store and '
        'a failed revoke say', () async {
      const secret = 'P12-SECRET-VALUE';
      final backend = _PushFailsBackend(
        const ShipException('push said $secret GENERATED_RSA_KEY'),
      );
      final apple = _fakeAsc([]);

      final code = await syncNew(
        backend,
        p12ExportPassword: const InlineSecret(secret),
        asc: checkedAsc(
          (request) => request.method == 'DELETE'
              ? Future.value(
                  _jsonResponse({
                    'errors': [
                      {
                        'status': '500',
                        'code': 'UNEXPECTED_ERROR',
                        'title': 'error',
                        'detail': 'revoke said $secret',
                      },
                    ],
                  }, statusCode: 500),
                )
              : apple(request),
        ),
      );

      expect(code, ExitCode.continuationFailed);
      final output = logs.join('\n');
      expect(output, contains('push said'));
      expect(output, contains('revoke said'));
      expect(output, isNot(contains(secret)));
      expect(output, contains('note: App Store Connect resources were'));
    });

    for (final (what, failAt) in [('certificate', 1), ('profile', 2)]) {
      test('takes the $what back and answers 3 when a tool to store it is '
          'missing', () async {
        final backend = _PushFailsBackend(
          const ShipException('no git', exitCode: ExitCode.missingTool),
          failAt: failAt,
        );

        expect(await syncNew(backend), ExitCode.missingTool);
        expect(logs.join('\n'), contains('after failure'));
      });
    }

    test('says the vault was pushed when a later failure follows', () async {
      final backend = _PushFailsBackend(
        const ShipException('rejected'),
        failAt: 2,
      );

      expect(await syncNew(backend), ExitCode.continuationFailed);
      expect(
        logs.last,
        endsWith(
          '\nnote: vault changes were already committed and pushed before this '
          'failure',
        ),
      );
    });

    test('answers 4 for malformed data that arrives after a push', () async {
      final apple = _fakeAsc([], profiles: {'OLD_PROF': 'B AppStore'});

      final code = await syncNew(
        MemoryVaultBackend(),
        asc: checkedAsc(
          (request) => request.method == 'DELETE'
              ? Future.error(const FormatException('not JSON'))
              : apple(request),
        ),
      );

      expect(code, ExitCode.continuationFailed);
      expect(logs, contains('certsSync invalid input: not JSON'));
    });

    test('keeps the certificate and key of another team', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT_A', teamId: _teamA);

      final code = await sync(backend, [
        target(teamId: _teamB),
      ], asc: _fakeAsc([]));

      expect(code, ExitCode.success);
      await expectKept(vault, 'CERT_A');
      final created = await vault.readMetadata(certPathOf('NEW_CERT'));
      expect(created?.teamId, _teamB);
      expect(
        logs.where((l) => l.contains(certPathOf('CERT_A'))),
        hasLength(1),
      );
    });

    test('keeps an entry of unknown team that App Store Connect does not '
        'list', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'OLD');

      final code = await sync(backend, [
        target(teamId: _teamB),
      ], asc: _fakeAsc([]));

      expect(code, ExitCode.success);
      await expectKept(vault, 'OLD');
      expect(logs.where((l) => l.contains(certPathOf('OLD'))), hasLength(1));
    });

    test('takes the team from the certificate itself and records it', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT_A', der: _certOfTeamA);

      final code = await sync(
        backend,
        [target()],
        asc: _fakeAsc([], newCert: _certOfTeamB),
      );

      expect(code, ExitCode.success);
      await expectKept(vault, 'CERT_A');
      final created = await vault.readMetadata(certPathOf('NEW_CERT'));
      expect(created?.teamId, _teamB);
    });

    test('replaces a certificate that provably is of the same team', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'REVOKED', der: _certOfTeamB);

      final code = await sync(
        backend,
        [target()],
        asc: _fakeAsc([], newCert: _certOfTeamB),
      );

      expect(code, ExitCode.success);
      expect(await vaultOn(backend).readBytes(keyPathOf('REVOKED')), isNull);
    });

    test('refuses a teamId that is not the team of the API key before '
        'touching anything', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT_B', teamId: _teamB);
      final mutations = <String>[];

      final code = await sync(
        backend,
        [target(teamId: _teamB)],
        asc: _fakeAsc(mutations, certs: {'LIVE_A': _certOfTeamA}),
      );

      expect(code, ExitCode.invalidFile);
      expect(mutations, isEmpty);
      await expectKept(vault, 'CERT_B');
      expect(logs.join('\n'), contains(_teamA));
    });

    test('revokes a new certificate that is of another team than the '
        'target, deleting nothing', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT_B', teamId: _teamB);
      final mutations = <String>[];

      final code = await sync(
        backend,
        [target(teamId: _teamB)],
        asc: _fakeAsc(mutations, newCert: _certOfTeamA),
      );

      expect(code, ExitCode.taskFailed);
      expect(mutations, ['POST certificates', 'DELETE certificates/NEW_CERT']);
      await expectKept(vault, 'CERT_B');
      expect(await vault.readBytes(certPathOf('NEW_CERT')), isNull);
    });

    test('refuses before any change when the profile path holds the profile '
        'of another team', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT_A', teamId: _teamA);
      await seedProfile(vault, certificateId: 'CERT_A', teamId: _teamA);
      final mutations = <String>[];

      final code = await sync(
        backend,
        [target(teamId: _teamB)],
        asc: _fakeAsc(mutations),
      );

      expect(code, ExitCode.invalidFile);
      expect(mutations, isEmpty);
      expect(await vault.readBytes(profilePath), [4]);
      expect(logs.join('\n'), contains(profilePath));
    });

    test('readonly takes the certificate of the target team', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      // The other team's certificate would win by path order.
      await seedCert(vault, 'AAA', teamId: _teamA);
      await seedCert(vault, 'BBB', teamId: _teamB);
      await seedProfile(vault, certificateId: 'BBB', teamId: _teamB);

      final code = await sync(
        backend,
        [target(teamId: _teamB)],
        exportDirectory: 'out',
      );

      expect(code, ExitCode.success);
      expect(
        Directory(
          p.join(root.path, 'out'),
        ).listSync().map((file) => p.basename(file.path)),
        unorderedEquals([
          'distribution-$_teamB.cer',
          'ios_app_store_com.example.b.mobileprovision',
        ]),
      );
    });

    test('readonly refuses to choose between two teams', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'AAA', teamId: _teamA);
      await seedCert(vault, 'BBB', teamId: _teamB);
      await seedProfile(vault, certificateId: 'AAA');

      final code = await sync(backend, [target()]);

      expect(code, ExitCode.taskFailed);
      final output = logs.join('\n');
      expect(output, contains(certPathOf('AAA')));
      expect(output, contains(certPathOf('BBB')));
      expect(output, contains('teamId'));
    });

    Future<void> seedP12(
      CertVault vault,
      String id, {
      required String? password,
    }) async {
      final p12Path = CertVault.appleP12Path('distribution', id);
      await vault.writeBytes(p12Path, Uint8List.fromList([5]));
      if (password != null) {
        await vault.writeBytes('$p12Path.pass', utf8.encode(password));
      }
      final metadata = (await vault.readMetadata(certPathOf(id)))!;
      await vault.writeMetadata(
        certPathOf(id),
        CertMetadata(
          id: id,
          platform: metadata.platform,
          kind: metadata.kind,
          identifier: metadata.identifier,
          displayName: metadata.displayName,
          expiresAt: metadata.expiresAt,
          teamId: metadata.teamId,
          extra: {
            'certificateType': 'DISTRIBUTION',
            'p12Path': p12Path,
            if (password != null) 'p12PassPath': '$p12Path.pass',
          },
        ),
      );
    }

    List<String> exported() => [
      for (final file in Directory(p.join(root.path, 'out')).listSync())
        p.basename(file.path),
    ]..sort();

    test('names the exported certificate by its type and the team of the '
        'target, one set for targets that share both', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT_B', teamId: _teamB);
      await seedP12(vault, 'CERT_B', password: 'p12-pass');
      await seedProfile(vault, certificateId: 'CERT_B', teamId: _teamB);
      final otherProfile = CertVault.appleProfilePath(
        'ios_app_adhoc',
        'com.example.b',
      );
      await vault.writeBytes(otherProfile, Uint8List.fromList([6]));
      await vault.writeMetadata(
        otherProfile,
        CertMetadata(
          id: 'PROF2',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.b',
          displayName: 'B AdHoc',
          expiresAt: DateTime.utc(2027, 6),
          extra: const {
            'profileType': 'IOS_APP_ADHOC',
            'certificateId': 'CERT_B',
          },
        ),
      );
      const adhoc = AppleCertSyncTarget(
        bundleId: 'com.example.b',
        certificateType: AppleCertificateType.distribution,
        profileType: AppleProfileType.iosAppAdhoc,
        profileName: 'B AdHoc',
        teamId: _teamB,
      );

      final code = await sync(backend, [
        target(teamId: _teamB),
        adhoc,
      ], exportDirectory: 'out');

      expect(code, ExitCode.success);
      expect(exported(), [
        'distribution-$_teamB.cer',
        'distribution-$_teamB.p12',
        'distribution-$_teamB.p12.pass',
        'ios_app_adhoc_com.example.b.mobileprovision',
        'ios_app_store_com.example.b.mobileprovision',
      ]);
    });

    test('writes both names for one certificate that one target asks for '
        'with a team and another without', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT_B', teamId: _teamB);
      await seedProfile(vault, certificateId: 'CERT_B', teamId: _teamB);
      final direct = CertVault.appleProfilePath(
        'ios_app_adhoc',
        'com.example.b',
      );
      await vault.writeBytes(direct, Uint8List.fromList([6]));
      await vault.writeMetadata(
        direct,
        CertMetadata(
          id: 'PROF2',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleProfile,
          identifier: 'com.example.b',
          displayName: 'B AdHoc',
          expiresAt: DateTime.utc(2027, 6),
          extra: const {
            'profileType': 'IOS_APP_ADHOC',
            'certificateId': 'CERT_B',
          },
        ),
      );

      final code = await sync(backend, [
        target(teamId: _teamB),
        const AppleCertSyncTarget(
          bundleId: 'com.example.b',
          certificateType: AppleCertificateType.distribution,
          profileType: AppleProfileType.iosAppAdhoc,
          profileName: 'B AdHoc',
        ),
      ], exportDirectory: 'out');

      expect(code, ExitCode.success);
      expect(
        exported(),
        containsAll(['distribution-$_teamB.cer', 'distribution.cer']),
      );
    });

    test('a rerun removes the password file that no longer belongs to the '
        'bundle, and leaves the files of a removed target', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT_B');
      await seedP12(vault, 'CERT_B', password: 'old-pass');
      await seedProfile(vault, certificateId: 'CERT_B');
      expect(
        await sync(backend, [target()], exportDirectory: 'out'),
        ExitCode.success,
      );
      final removedTarget = File(
        p.join(root.path, 'out', 'developer_id_application.p12'),
      )..writeAsBytesSync([9]);

      // Renewed under a configured password, which the vault does not keep.
      await seedP12(vault, 'CERT_B', password: null);
      final code = await sync(backend, [target()], exportDirectory: 'out');

      expect(code, ExitCode.success);
      expect(exported(), [
        'developer_id_application.p12',
        'distribution.cer',
        'distribution.p12',
        'ios_app_store_com.example.b.mobileprovision',
      ]);
      expect(removedTarget.readAsBytesSync(), [9]);
    });

    for (final (name, targets, named) in [
      (
        'a teamId that is not a file name',
        () => [target(teamId: '../x')],
        '../x',
      ),
      (
        'a bundle id that is not a file name',
        () => [target(bundleId: 'com/example')],
        'com/example',
      ),
    ]) {
      test('refuses $name before anything is changed', () async {
        final backend = MemoryVaultBackend();
        final mutations = <String>[];

        final code = await sync(
          backend,
          targets(),
          asc: _fakeAsc(mutations),
          exportDirectory: 'out',
        );

        expect(code, ExitCode.invalidFile, reason: logs.join('\n'));
        expect(mutations, isEmpty);
        expect(backend.commits, isEmpty);
        expect(logs.join('\n'), contains(named));
      });
    }

    // A readonly sync takes several teams, so this is where two spellings of
    // one team would reach the export directory.
    test('refuses teams that differ only in case', () async {
      final code = await sync(MemoryVaultBackend(), [
        target(teamId: _teamB),
        target(
          teamId: _teamB.toLowerCase(),
          bundleId: 'com.example.c',
          profileName: 'C AppStore',
        ),
      ], exportDirectory: 'out');

      expect(code, ExitCode.invalidFile, reason: logs.join('\n'));
      expect(logs.join('\n'), contains(_teamB.toLowerCase()));
    });

    test('refuses two targets for one profile path', () async {
      final code = await sync(MemoryVaultBackend(), [
        target(),
        target(bundleId: 'com.example.B', profileName: 'Other'),
      ]);

      expect(code, ExitCode.invalidFile);
      final output = logs.join('\n');
      expect(output, contains('`B AppStore`'));
      expect(output, contains('`Other`'));
    });

    test('refuses two targets with one profile name and type', () async {
      final code = await sync(MemoryVaultBackend(), [
        target(),
        target(bundleId: 'com.example.c'),
      ]);

      expect(code, ExitCode.invalidFile);
      final output = logs.join('\n');
      expect(output, contains('`com.example.b`'));
      expect(output, contains('`com.example.c`'));
    });

    test('refuses two teams in one mutable sync', () async {
      final mutations = <String>[];
      final code = await sync(MemoryVaultBackend(), [
        target(teamId: _teamA),
        target(teamId: _teamB, bundleId: 'com.example.c', profileName: 'C'),
      ], asc: _fakeAsc(mutations));

      expect(code, ExitCode.invalidFile);
      expect(mutations, isEmpty);
    });

    test('refuses exportDirectory with nothing to export', () async {
      final backend = MemoryVaultBackend();
      await seedCert(vaultOn(backend), 'CERT_A');

      final code = await sync(backend, const [], exportDirectory: 'out');

      expect(code, ExitCode.invalidFile);
      expect(logs.join('\n'), contains('appleTargets'));
    });

    test('readonly reports a profile saved under another name', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT');
      await seedProfile(vault, certificateId: 'CERT', name: 'Old name');

      final code = await sync(backend, [target()]);

      expect(code, ExitCode.taskFailed);
      expect(logs.join('\n'), contains('`Old name`'));
    });

    test('creates a new profile after profileName changed', () async {
      final backend = MemoryVaultBackend();
      final vault = vaultOn(backend);
      await seedCert(vault, 'CERT');
      await seedProfile(vault, certificateId: 'CERT', name: 'Old name');
      final mutations = <String>[];

      final code = await sync(
        backend,
        [target()],
        asc: _fakeAsc(
          mutations,
          certs: {
            'CERT': const [1],
          },
          profiles: {'PROF': 'Old name'},
        ),
      );

      expect(code, ExitCode.success);
      expect(mutations, ['POST profiles']);
      final saved = await vaultOn(backend).readMetadata(profilePath);
      expect(saved?.displayName, 'B AppStore');
    });

    Future<(int, List<String>)> interruptedPush({required int pushExit}) async {
      var interrupted = false;
      final openSsl = fakeOpenSsl(calls: []);
      final mutations = <String>[];
      final code =
          await certsSync(
            CertSyncConfig.git(
              gitVault: const GitVaultConfig(
                repositoryUrl: 'https://example.invalid/vault.git',
              ),
              passphrase: passphrase,
              readonly: false,
              ascApiKey: _testAscKey,
              appleTargets: [target()],
              format: fastFormat,
            ),
            connection: AscConnection(
              transport: _fakeAsc(mutations),
              jwtSigner: _FakeEs256Signer(),
              now: () => fixedNow,
            ),
            host: ShipHost.fake(isLinux: true),
            now: () => fixedNow,
          )(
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
                    if (argv[0] != 'git') {
                      return openSsl(argv);
                    }
                    if (argv.contains('push')) {
                      interrupted = true;
                      return (exitCode: pushExit, stdout: '', stderr: '');
                    }
                    return (
                      exitCode: ExitCode.success,
                      stdout: argv.contains('status') ? 'A  x\n' : '',
                      stderr: '',
                    );
                  },
            ),
          );
      return (code, mutations);
    }

    test('does not revoke a certificate when Ctrl-C arrives during a push '
        'that succeeded', () async {
      final (code, mutations) = await interruptedPush(pushExit: 0);

      expect(code, ExitCode.continuationFailed);
      expect(mutations, ['POST certificates']);
      expect(logs.join('\n'), isNot(contains('by hand')));
      expect(logs.join('\n'), contains('committed and pushed certificate'));
    });

    test('does not revoke when an interrupted push has an unknown '
        'outcome, and says what to check', () async {
      final (code, mutations) = await interruptedPush(pushExit: 130);

      expect(code, ExitCode.continuationFailed);
      expect(mutations, ['POST certificates']);
      final output = logs.join('\n');
      expect(output, contains(certPathOf('NEW_CERT')));
      expect(output, contains('only if it is not there'));
    });

    test('keeps a profile whose push has an unknown outcome, and says what '
        'to check', () async {
      final mutations = <String>[];

      final code = await sync(
        _UnknownProfilePushBackend(MemoryVaultBackend()),
        [target()],
        asc: _fakeAsc(mutations, profiles: {'OLD_PROF': 'B AppStore'}),
      );

      expect(code, ExitCode.continuationFailed);
      expect(mutations, ['POST certificates', 'POST profiles']);
      final output = logs.join('\n');
      expect(output, contains('`NEW_PROF`'));
      expect(output, contains(profilePath));
      expect(output, contains('only if it is not there'));
    });

    test('answers 4 and names the profile it could not delete', () async {
      final backend = MemoryVaultBackend();
      await seedCert(vaultOn(backend), 'CERT');
      final mutations = <String>[];
      final asc = _fakeAsc(
        mutations,
        certs: {
          'CERT': const [1],
        },
      );

      final code = await sync(
        _FailingCommitBackend(backend),
        [target()],
        asc: checkedAsc(
          (request) async => request.method == 'DELETE'
              ? ShipHttpResponse(statusCode: 403)
              : await asc(request),
        ),
      );

      expect(code, ExitCode.continuationFailed);
      final output = logs.join('\n');
      expect(output, contains('could not delete it'));
      expect(output, contains('delete profile `NEW_PROF`'));
      expect(output, isNot(contains('was deleted')));
    });
  });

  group('certsCheck targets', () {
    const distribution = AppleCertSyncTarget(
      bundleId: 'com.example.b',
      certificateType: AppleCertificateType.distribution,
      profileType: AppleProfileType.iosAppStore,
      profileName: 'B AppStore',
    );

    Future<int> check(
      List<AppleCertSyncTarget> targets, {
      Map<String, String?> certs = const {},
    }) async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'check-pass',
        format: fastFormat,
      );
      for (final MapEntry(key: id, value: teamId) in certs.entries) {
        await vault.writeMetadata(
          CertVault.appleCertPath('distribution', id),
          CertMetadata(
            id: id,
            platform: VaultPlatform.apple,
            kind: VaultEntryKind.appleCertificate,
            identifier: 'com.example.a',
            displayName: id,
            expiresAt: DateTime.utc(2027, 6),
            teamId: teamId,
            extra: const {'certificateType': 'DISTRIBUTION'},
          ),
        );
      }
      return certsCheck(
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('check-pass'),
          appleTargets: targets,
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());
    }

    AppleCertSyncTarget ofTeam(String team) => AppleCertSyncTarget(
      bundleId: 'com.example.b',
      certificateType: AppleCertificateType.distribution,
      profileType: AppleProfileType.iosAppStore,
      profileName: 'B AppStore',
      teamId: team,
    );

    test('refuses two targets of one profile', () async {
      final code = await check(const [distribution, distribution]);

      expect(code, ExitCode.invalidFile);
      expect(logs.join('\n'), contains('one vault path'));
    });

    test(
      'fails when it cannot tell which certificate a target takes',
      () async {
        final code = await check(
          const [distribution],
          certs: {'ONE': 'AAAAAAAAAA', 'TWO': 'BBBBBBBBBB'},
        );

        expect(code, ExitCode.taskFailed);
        expect(logs.join('\n'), contains('set `teamId` on the target'));
      },
    );

    test("fails when the vault has only another team's certificate", () async {
      final code = await check(
        [ofTeam('BBBBBBBBBB')],
        certs: {'ONE': 'AAAAAAAAAA'},
      );

      expect(code, ExitCode.taskFailed);
      expect(logs.join('\n'), contains('missing DISTRIBUTION certificate'));
    });

    test("passes with the target's team's certificate", () async {
      final code = await check(
        [ofTeam('BBBBBBBBBB')],
        certs: {'ONE': 'AAAAAAAAAA', 'TWO': 'BBBBBBBBBB'},
      );

      expect(code, ExitCode.success);
    });
  });

  group('certsCheck', () {
    test('audits Apple/Android/Windows entries, returns 0 when valid and 1 '
        'when expiring or expired', () async {
      final backend = MemoryVaultBackend();
      final vault = CertVault(
        backend: backend,
        passphrase: 'check-pass',
        format: fastFormat,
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
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      );
      expect(await okVerb(ctx), ExitCode.success);
      expect(logs.join('\n'), contains('VALID'));
      expect(logs.join('\n'), contains('3 valid, 0 expiring soon, 0 expired'));

      Future<CertAuditReport> check() => checkCertificates(
        ctx,
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('check-pass'),
          format: fastFormat,
        ),
        now: () => fixedNow,
        host: ShipHost.fake(isLinux: true),
      );
      expect((await check()).valid, hasLength(3));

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
      final warnCode = await certsCheck(
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('check-pass'),
          format: fastFormat,
        ),
        connection: AscConnection(now: () => fixedNow),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(ctx);
      expect(warnCode, ExitCode.taskFailed);
      expect(logs.join('\n'), contains('EXPIRING'));
    });

    test('a certificate that expires now is expired, and one at the edge of '
        'the warning window is expiring soon', () async {
      ShipHttpTransport portal() => checkedAsc((request) async {
        Map<String, Object?> cert(String id, DateTime expires) => {
          'id': id,
          'type': 'certificates',
          'attributes': {
            'name': id,
            'certificateType': 'DISTRIBUTION',
            'expirationDate': expires.toIso8601String(),
          },
        };
        return _jsonResponse({
          'data': request.uri.path.endsWith('/certificates')
              ? [
                  cert('NOW', fixedNow),
                  cert('EDGE', fixedNow.add(const Duration(days: 30))),
                ]
              : const <Object>[],
        });
      });

      final code = await certsCheck(
        CertCheckConfig.backend(
          backend: MemoryVaultBackend(),
          passphrase: const InlineSecret('check-pass'),
          format: fastFormat,
          ascApiKey: _testAscKey,
          auditWholeTeam: true,
        ),
        connection: AscConnection(
          transport: portal(),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());

      expect(code, ExitCode.taskFailed);
      expect(
        logs,
        contains(
          'audit summary: 0 valid, 1 expiring soon, 1 expired, 0 invalid',
        ),
      );
    });

    test('includes live ASC portal certificates & INVALID profiles when '
        'ascApiKey is provided', () async {
      final backend = MemoryVaultBackend();
      final ctx = makeContext();

      final code = await certsCheck(
        CertCheckConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('check-pass'),
          ascApiKey: _testAscKey,
          auditWholeTeam: true,
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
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
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(ctx);

      expect(code, ExitCode.taskFailed);
      final output = logs.join('\n');
      expect(output, contains('asc://certificates/LIVE_C1'));
      expect(output, contains('asc://profiles/LIVE_P1'));
      expect(output, contains('INVALID'));
      expect(output, contains('304d'));
      expect(output, isNot(contains('-304d')));
      expect(output, isNot(contains('EXPIRED')));
      expect(output, contains('1 invalid'));
    });

    test('audits only resources related to the configured targets unless '
        'auditWholeTeam is set', () async {
      Future<ShipHttpResponse> transport(ShipHttpRequest request) async {
        final query = request.uri.queryParameters;
        if (request.uri.path.endsWith('/certificates')) {
          final type = query['filter[certificateType]'];
          return _jsonResponse({
            'data': [
              for (final (id, certType, expires) in [
                ('MINE_CERT', 'DISTRIBUTION', '2027-10-01T00:00:00Z'),
                ('OTHER_CERT', 'DEVELOPMENT', '2026-01-01T00:00:00Z'),
              ])
                if (type == null || type == certType)
                  {
                    'id': id,
                    'type': 'certificates',
                    'attributes': {
                      'name': id,
                      'certificateType': certType,
                      'serialNumber': 'SN',
                      'expirationDate': expires,
                    },
                  },
            ],
          });
        }
        return _jsonResponse({
          'data': [
            for (final (id, name, state) in [
              ('MINE_PROF', 'AppStore', 'ACTIVE'),
              ('OTHER_PROF', 'Someone else', 'INVALID'),
            ])
              {
                'id': id,
                'type': 'profiles',
                'attributes': {
                  'name': name,
                  'profileType': 'IOS_APP_STORE',
                  'profileState': state,
                  'uuid': id,
                  'expirationDate': '2027-10-01T00:00:00Z',
                },
              },
          ],
        });
      }

      Future<int> check({required bool wholeTeam}) {
        logs.clear();
        return certsCheck(
          CertCheckConfig.backend(
            backend: MemoryVaultBackend(),
            passphrase: const InlineSecret('check-pass'),
            ascApiKey: _testAscKey,
            appleTargets: const [
              AppleCertSyncTarget(
                bundleId: 'com.example.app',
                certificateType: AppleCertificateType.distribution,
                profileType: AppleProfileType.iosAppStore,
                profileName: 'AppStore',
              ),
            ],
            auditWholeTeam: wholeTeam,
            format: fastFormat,
          ),
          connection: AscConnection(
            transport: checkedAsc(transport),
            jwtSigner: _FakeEs256Signer(),
            now: () => fixedNow,
          ),
          host: ShipHost.fake(isLinux: true),
          now: () => fixedNow,
        )(makeContext());
      }

      expect(await check(wholeTeam: false), ExitCode.success);
      final scoped = logs.join('\n');
      expect(scoped, contains('asc://certificates/MINE_CERT'));
      expect(scoped, contains('asc://profiles/MINE_PROF'));
      expect(scoped, isNot(contains('OTHER_CERT')));
      expect(scoped, isNot(contains('OTHER_PROF')));

      expect(await check(wholeTeam: true), ExitCode.taskFailed);
      expect(logs.join('\n'), contains('asc://certificates/OTHER_CERT'));
    });
  });

  group('the functions behind the verbs', () {
    test('syncCertificates throws what certsSync logs', () async {
      await expectLater(
        syncCertificates(
          makeContext(),
          CertSyncConfig.backend(
            backend: MemoryVaultBackend(readonly: true),
            passphrase: const InlineSecret('pw'),
          ),
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
              .having(
                (e) => e.message,
                'message',
                'certificate vault is empty',
              ),
        ),
      );
      expect(logs, isEmpty);
    });

    test('checkCertificates throws the summary of a bad report', () async {
      final vault = CertVault(
        backend: MemoryVaultBackend(),
        passphrase: 'check-pass',
        format: fastFormat,
      );
      await vault.writeMetadata(
        CertVault.appleCertPath('distribution', 'OLD'),
        CertMetadata(
          id: 'OLD',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Old',
          expiresAt: DateTime.utc(2020),
        ),
      );

      await expectLater(
        checkCertificates(
          makeContext(),
          CertCheckConfig.backend(
            backend: vault.backend,
            passphrase: const InlineSecret('check-pass'),
            format: fastFormat,
          ),
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
              .having(
                (e) => e.message,
                'message',
                'audit summary: 0 valid, 0 expiring soon, 1 expired, 0 invalid',
              ),
        ),
      );
      // The table, and the summary only as what was thrown.
      expect(logs.join('\n'), isNot(contains('audit summary')));
    });

    test('registerAppleDevices returns the devices it registered', () async {
      final registered = await registerAppleDevices(
        makeContext(),
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devices: [
            AppleDeviceEntry(udid: '00008030-0011223344556677', name: 'QA'),
          ],
        ),
        connection: AscConnection(
          transport: checkedAsc(
            (request) async => request.method == 'GET'
                ? _jsonResponse({'data': const <Object>[]})
                : _jsonResponse({
                    'data': {
                      'id': 'DEV',
                      'type': 'devices',
                      'attributes': {
                        'name': 'QA',
                        'udid': '00008030-0011223344556677',
                        'platform': 'IOS',
                        'status': 'ENABLED',
                      },
                    },
                  }, statusCode: 201),
          ),
          jwtSigner: _FakeEs256Signer(),
        ),
        host: ShipHost.fake(isLinux: true),
      );

      expect([for (final device in registered) device.id], ['DEV']);
    });
  });

  group('parseDevicesFile & appleDevicesRegister', () {
    test('parses Fastlane TSV with comments, header, BOM, all 3 valid Apple '
        'UDID formats, and optional platform', () {
      const content =
          '\uFEFF# Fastlane devices export\r\n'
          '\r\n'
          'Device ID\tDevice Name\tDevice Platform\r\n'
          '00008030-0011223344556677\tQA iPhone 16\tios\r\n'
          '11112222-3333-4444-5555-666677778888\tBuild Mac Studio\tmacos\r\n'
          '2b6f0cc904d137be2e1730235f5664094b831186\tLegacy iPhone\r\n';

      final parsed = parseDevicesFile(content);
      expect(parsed, const [
        AppleDeviceEntry(
          udid: '00008030-0011223344556677',
          name: 'QA iPhone 16',
        ),
        AppleDeviceEntry(
          udid: '11112222-3333-4444-5555-666677778888',
          name: 'Build Mac Studio',
          platform: AppleDevicePlatform.macOs,
        ),
        AppleDeviceEntry(
          udid: '2b6f0cc904d137be2e1730235f5664094b831186',
          name: 'Legacy iPhone',
        ),
      ]);
    });

    test('parses CSV with quoted fields, commas, escaped quotes, and rejects '
        'malformed rows, trailing quote garbage, and invalid UDIDs', () {
      const csv = '''
# CSV device list
udid,name,platform
00008030-AAAABBBBCCCCDDDD,"Andrey's iPhone, ""Pro""" ,ios
11112222-3333-4444-5555-666677778888,"Office Mac, Studio",MAC_OS
''';
      final parsed = parseDevicesFile(csv);
      expect(parsed, const [
        AppleDeviceEntry(
          udid: '00008030-AAAABBBBCCCCDDDD',
          name: 'Andrey\'s iPhone, "Pro"',
        ),
        AppleDeviceEntry(
          udid: '11112222-3333-4444-5555-666677778888',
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
        () => parseDevicesFile('00008030-0011223344556677,Device,android'),
        throwsFormatException,
      );
      expect(
        () => parseDevicesFile('00008030-0011223344556677,"unclosed'),
        throwsFormatException,
      );
      // Trailing non-whitespace garbage after a closing quote must fail.
      expect(
        () => parseDevicesFile(
          '00008030-0011223344556677,"QA iPhone"garbage,ios',
        ),
        throwsFormatException,
      );
      // Invalid Apple UDID format must fail.
      expect(
        () => parseDevicesFile('not-a-valid-udid,QA iPhone,ios'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('invalid Apple UDID'),
          ),
        ),
      );
    });

    test('idempotently registers only new UDIDs, skips existing or duplicate '
        'entries, and warns when an existing ASC device is DISABLED', () async {
      final devicesFile = File(p.join(root.path, 'devices.tsv'))
        ..writeAsStringSync(
          'Device ID\tDevice Name\n'
          '00008030-0011223344556677\tAlready Registered\n'
          '00008030-1122334455667788\tDisabled Existing\n'
          '00008030-AABBCCDDEEFF0011\tNew iPhone\n'
          '00008030-aabbccddeeff0011\tDuplicate Case Variant\n',
        );

      final registeredUdids = <String>[];
      final ctx = makeContext();

      final verb = appleDevicesRegister(
        AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devicesFile: p.relative(devicesFile.path, from: root.path),
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            if (request.method == 'GET' &&
                request.uri.path.endsWith('/devices')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'DEV_EX',
                    'type': 'devices',
                    'attributes': {
                      'name': 'Already Registered',
                      'udid': '00008030-0011223344556677',
                      'platform': 'IOS',
                      'status': 'ENABLED',
                    },
                  },
                  {
                    'id': 'DEV_DIS',
                    'type': 'devices',
                    'attributes': {
                      'name': 'Old QA Phone',
                      'udid': '00008030-1122334455667788',
                      'platform': 'IOS',
                      'status': 'DISABLED',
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
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
      );

      final code = await verb(ctx);
      expect(code, ExitCode.success);
      expect(registeredUdids, ['00008030-AABBCCDDEEFF0011']);
      final output = logs.join('\n');
      expect(output, contains('1 registered, 3 already present (4 total)'));
      expect(output, contains('warning:'));
      expect(output, contains('DISABLED'));
    });

    test('validates programmatic UDIDs/names and rejects extra CLI args '
        'before any HTTP call', () async {
      var httpCalls = 0;
      Future<ShipHttpResponse> transport(ShipHttpRequest _) async {
        httpCalls++;
        return _jsonResponse({'data': const <Object>[]});
      }

      // Invalid programmatic UDID -> ExitCode.invalidFile, 0 HTTP calls.
      final badUdidCode = await appleDevicesRegister(
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devices: [AppleDeviceEntry(udid: 'BAD-UDID', name: 'Phone')],
        ),
        connection: AscConnection(
          transport: checkedAsc(transport),
          jwtSigner: _FakeEs256Signer(),
        ),
      )(makeContext());
      expect(badUdidCode, ExitCode.invalidFile);

      // Empty programmatic device name -> ArgumentError caught as invalidFile.
      final emptyNameCode = await appleDevicesRegister(
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devices: [
            AppleDeviceEntry(
              udid: '00008030-0011223344556677',
              name: '   ',
            ),
          ],
        ),
        connection: AscConnection(
          transport: checkedAsc(transport),
          jwtSigner: _FakeEs256Signer(),
        ),
      )(makeContext());
      expect(emptyNameCode, ExitCode.invalidFile);

      // More than 1 CLI arg -> ExitCode.invalidFile.
      final tooManyArgsCode = await appleDevicesRegister(
        const AppleDevicesRegisterConfig(ascApiKey: _testAscKey),
        connection: AscConnection(
          transport: checkedAsc(transport),
          jwtSigner: _FakeEs256Signer(),
        ),
      )(makeContext(args: const ['a.tsv', 'b.tsv']));
      expect(tooManyArgsCode, ExitCode.invalidFile);

      // CLI arg alongside config.devicesFile -> ExitCode.invalidFile.
      final duplicateArgCode = await appleDevicesRegister(
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devicesFile: 'configured.tsv',
        ),
        connection: AscConnection(
          transport: checkedAsc(transport),
          jwtSigner: _FakeEs256Signer(),
        ),
      )(makeContext(args: const ['extra.tsv']));
      expect(duplicateArgCode, ExitCode.invalidFile);

      expect(httpCalls, 0);
    });

    test('returns ExitCode.invalidFile on missing file and '
        'ExitCode.continuationFailed (4) on partial failure after registering '
        'a device', () async {
      final ctx = makeContext();
      final missingCode = await appleDevicesRegister(
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devicesFile: 'does_not_exist.tsv',
        ),
        connection: AscConnection(
          transport: checkedAsc(
            (_) async => _jsonResponse({'data': const <Object>[]}),
          ),
          jwtSigner: _FakeEs256Signer(),
        ),
      )(ctx);
      expect(missingCode, ExitCode.invalidFile);

      var postCount = 0;
      final partialCode = await appleDevicesRegister(
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devices: [
            AppleDeviceEntry(
              udid: '00008030-0000000000000001',
              name: 'First Device',
            ),
            AppleDeviceEntry(
              udid: '00008030-0000000000000002',
              name: 'Second Device',
            ),
          ],
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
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
                      'udid': '00008030-0000000000000001',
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
                    'status': '409',
                    'code': 'ENTITY_ERROR',
                    'title': 'Device limit reached',
                    'detail': 'The device limit for this team is reached',
                  },
                ],
              },
              statusCode: 409,
            );
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
      )(ctx);
      expect(partialCode, ExitCode.continuationFailed);
    });
  });

  group('audit regressions', () {
    // An empty readonly vault: a directory that passes the checks ends in
    // taskFailed, one that is refused in invalidFile.
    Future<int> syncExportingTo(String exportDirectory) => certsSync(
      CertSyncConfig.backend(
        backend: MemoryVaultBackend(readonly: true),
        passphrase: const InlineSecret('pw'),
        appleTargets: const [
          AppleCertSyncTarget(
            bundleId: 'com.example.app',
            certificateType: AppleCertificateType.distribution,
            profileType: AppleProfileType.iosAppStore,
            profileName: 'AppStore com.example.app',
          ),
        ],
        exportDirectory: exportDirectory,
        format: fastFormat,
      ),
      host: ShipHost.fake(isLinux: true),
    )(makeContext());

    test('refuses an exportDirectory inside `.git`', () async {
      Directory(p.join(root.path, '.git')).createSync();

      expect(await syncExportingTo('.git/sub'), ExitCode.invalidFile);
      expect(logs.join('\n'), contains('inside `.git`'));
    });

    test(
      'refuses an exportDirectory through a symlink inside the root',
      () async {
        Directory(p.join(root.path, 'real')).createSync();
        Link(p.join(root.path, 'link')).createSync(p.join(root.path, 'real'));

        expect(await syncExportingTo('link/sub'), ExitCode.invalidFile);
        expect(logs.join('\n'), contains('symbolic link'));
      },
      testOn: '!windows',
    );

    // As `/tmp/proj` names a root that is really under `/private/tmp`.
    test('accepts an exportDirectory that reaches the root through a symlinked '
        'ancestor', () async {
      final aliases = Directory.systemTemp.createTempSync('xtask_alias_');
      addTearDown(() => aliases.deleteSync(recursive: true));
      final alias = Link(p.join(aliases.path, 'parent'))
        ..createSync(root.parent.path);

      final code = await syncExportingTo(
        p.join(alias.path, p.basename(root.path), 'out'),
      );
      expect(code, ExitCode.taskFailed, reason: logs.join('\n'));
    }, testOn: '!windows');

    test(
      'accepts an exportDirectory that names the root by a symlink',
      () async {
        final aliases = Directory.systemTemp.createTempSync('xtask_alias_');
        addTearDown(() => aliases.deleteSync(recursive: true));
        final alias = Link(p.join(aliases.path, 'root'))..createSync(root.path);

        final code = await syncExportingTo(p.join(alias.path, 'out'));
        expect(code, ExitCode.taskFailed, reason: logs.join('\n'));
      },
      testOn: '!windows',
    );

    test('resolves p12ExportPassword before createCertificate and rolls back '
        'createProfile when pushVault fails', () async {
      // 1. Missing p12ExportPassword env var must fail BEFORE POST /certificates.
      final emptyBackend = MemoryVaultBackend();
      var certPosts = 0;
      final missingPassCode = await certsSync(
        CertSyncConfig.backend(
          backend: emptyBackend,
          passphrase: const InlineSecret('pw'),
          readonly: false,
          ascApiKey: _testAscKey,
          p12ExportPassword: const EnvSecret('MISSING_P12_PASS'),
          appleTargets: const [
            AppleCertSyncTarget(
              bundleId: 'com.example.app',
              certificateType: AppleCertificateType.distribution,
              profileType: AppleProfileType.iosAppStore,
              profileName: 'AppStore com.example.app',
            ),
          ],
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            final path = request.uri.path;
            if (request.method == 'GET' && path.endsWith('/certificates')) {
              return _jsonResponse({'data': const <Object>[]});
            }
            if (request.method == 'GET' && path.endsWith('/profiles')) {
              return _jsonResponse({'data': const <Object>[]});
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
            if (request.method == 'POST' && path.endsWith('/certificates')) {
              certPosts++;
            }
            return _jsonResponse({'data': const <Object>[]});
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext(collectWith: fakeOpenSsl(calls: [])));
      expect(missingPassCode, ExitCode.invalidFile);
      expect(certPosts, 0);

      // 2. When pushVault fails after createProfile, profile is deleted in ASC.
      final rawBackend = MemoryVaultBackend();
      final seededVault = CertVault(
        backend: rawBackend,
        passphrase: 'pw',
        format: fastFormat,
      );
      const certPath = 'apple/certs/distribution/C_VALID.cer';
      await seededVault.writeBytes(certPath, Uint8List.fromList([1, 2, 3]));
      await seededVault.writeBytes(
        'apple/certs/distribution/C_VALID.key',
        utf8.encode('key'),
      );
      await seededVault.writeBytes(
        'apple/certs/distribution/C_VALID.p12',
        Uint8List.fromList([4, 5, 6]),
      );
      await seededVault.writeMetadata(
        certPath,
        CertMetadata(
          id: 'C_VALID',
          platform: VaultPlatform.apple,
          kind: VaultEntryKind.appleCertificate,
          identifier: 'com.example.app',
          displayName: 'Valid Cert',
          sha256Fingerprint: 'fp',
          expiresAt: DateTime.utc(2028),
          extra: const {
            'certificateType': 'DISTRIBUTION',
            'keyPath': 'apple/certs/distribution/C_VALID.key',
            'p12Path': 'apple/certs/distribution/C_VALID.p12',
          },
        ),
      );
      var deletedProfileId = '';
      final rollbackCode = await certsSync(
        CertSyncConfig.backend(
          backend: _FailingCommitBackend(rawBackend),
          passphrase: const InlineSecret('pw'),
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
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: checkedAsc((request) async {
            final path = request.uri.path;
            if (request.method == 'GET' && path.endsWith('/certificates')) {
              return _jsonResponse({
                'data': [
                  {
                    'id': 'C_VALID',
                    'type': 'certificates',
                    'attributes': {
                      'name': 'Valid Cert',
                      'certificateType': 'DISTRIBUTION',
                      'serialNumber': 'SN1',
                      'expirationDate': '2028-01-01T00:00:00Z',
                    },
                  },
                ],
              });
            }
            if (request.method == 'GET' && path.endsWith('/profiles')) {
              return _jsonResponse({'data': const <Object>[]});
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
                    'id': 'P_NEW',
                    'type': 'profiles',
                    'attributes': {
                      'name': 'AppStore com.example.app',
                      'profileType': 'IOS_APP_STORE',
                      'profileState': 'ACTIVE',
                      'uuid': 'u-new',
                      'expirationDate': '2028-01-01T00:00:00Z',
                      'profileContent': base64.encode([7, 8, 9]),
                    },
                  },
                },
                statusCode: 201,
              );
            }
            if (request.method == 'DELETE' && path.contains('/profiles/')) {
              deletedProfileId = path.split('/').last;
              return ShipHttpResponse(statusCode: 204);
            }
            fail('unexpected request: ${request.method} ${request.uri}');
          }),
          jwtSigner: _FakeEs256Signer(),
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(makeContext());
      expect(rollbackCode, ExitCode.taskFailed);
      expect(deletedProfileId, 'P_NEW');
    });

    test(
      'deletes all stale expired certificates of same type on rotation',
      () async {
        final backend = MemoryVaultBackend();
        final vault = CertVault(
          backend: backend,
          passphrase: 'pw',
          format: fastFormat,
        );
        for (final (id, exp) in [
          ('OLD_1', DateTime.utc(2024)),
          ('OLD_2', DateTime.utc(2025)),
        ]) {
          final certPath = 'apple/certs/distribution/$id.cer';
          await vault.writeBytes(certPath, Uint8List.fromList([1]));
          await vault.writeMetadata(
            certPath,
            CertMetadata(
              id: id,
              platform: VaultPlatform.apple,
              kind: VaultEntryKind.appleCertificate,
              identifier: 'com.example.app',
              displayName: id,
              sha256Fingerprint: 'fp-$id',
              expiresAt: exp,
              teamId: _teamA,
              extra: const {'certificateType': 'DISTRIBUTION'},
            ),
          );
        }

        final code = await certsSync(
          CertSyncConfig.backend(
            backend: backend,
            passphrase: const InlineSecret('pw'),
            readonly: false,
            ascApiKey: _testAscKey,
            appleTargets: const [
              AppleCertSyncTarget(
                bundleId: 'com.example.app',
                certificateType: AppleCertificateType.distribution,
                profileType: AppleProfileType.iosAppStore,
                profileName: 'AppStore com.example.app',
                teamId: _teamA,
              ),
            ],
            format: fastFormat,
          ),
          connection: AscConnection(
            transport: checkedAsc((request) async {
              final path = request.uri.path;
              if (request.method == 'GET' && path.endsWith('/certificates')) {
                return _jsonResponse({'data': const <Object>[]});
              }
              if (request.method == 'GET' && path.endsWith('/profiles')) {
                return _jsonResponse({'data': const <Object>[]});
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
              if (request.method == 'POST' && path.endsWith('/certificates')) {
                return _jsonResponse(
                  {
                    'data': {
                      'id': 'NEW_CERT',
                      'type': 'certificates',
                      'attributes': {
                        'name': 'New Cert',
                        'certificateType': 'DISTRIBUTION',
                        'serialNumber': 'SN2',
                        'expirationDate': '2028-01-01T00:00:00Z',
                        'certificateContent': base64.encode([9, 9]),
                      },
                    },
                  },
                  statusCode: 201,
                );
              }
              if (request.method == 'POST' && path.endsWith('/profiles')) {
                return _jsonResponse(
                  {
                    'data': {
                      'id': 'NEW_PROF',
                      'type': 'profiles',
                      'attributes': {
                        'name': 'AppStore com.example.app',
                        'profileType': 'IOS_APP_STORE',
                        'profileState': 'ACTIVE',
                        'uuid': 'u-new',
                        'expirationDate': '2028-01-01T00:00:00Z',
                        'profileContent': base64.encode([7, 8, 9]),
                      },
                    },
                  },
                  statusCode: 201,
                );
              }
              fail('unexpected request: ${request.method} ${request.uri}');
            }),
            jwtSigner: _FakeEs256Signer(),
            now: () => fixedNow,
          ),
          host: ShipHost.fake(isLinux: true),
          now: () => fixedNow,
        )(makeContext(collectWith: fakeOpenSsl(calls: [])));
        expect(code, ExitCode.success);
        final remaining = await backend.listPaths(
          prefix: 'apple/certs/distribution/',
        );
        expect(remaining.any((p) => p.contains('OLD_1')), isFalse);
        expect(remaining.any((p) => p.contains('OLD_2')), isFalse);
        expect(remaining.any((p) => p.contains('NEW_CERT')), isTrue);
      },
    );
  });

  group('App Store Connect key masking', () {
    const target = AppleCertSyncTarget(
      bundleId: 'com.example.app',
      certificateType: AppleCertificateType.distribution,
      profileType: AppleProfileType.iosAppStore,
      profileName: 'AppStore com.example.app',
    );

    VerbContext actionsContext() => makeContext(
      env: const {'GITHUB_ACTIONS': 'true'},
      collectWith: fakeOpenSsl(calls: []),
    );

    // A 503 is retried, so the waits show that the verb handed `sleep` on.
    var waits = 0;
    setUp(() => waits = 0);
    Future<void> sleep(Duration delay) async => waits++;

    ShipHttpTransport unavailableAsc() => checkedAsc(
      (_) async => _jsonResponse({'errors': const <Object>[]}, statusCode: 503),
    );

    // The workflow command takes one line, so each line of the PEM is its own.
    void expectKeyMasked() {
      expect(
        logs,
        containsAll([
          '::add-mask::-----BEGIN PRIVATE KEY-----',
          '::add-mask::fake-p8',
          '::add-mask::-----END PRIVATE KEY-----',
        ]),
      );
      expect(waits, greaterThan(0));
    }

    test('by certsSync', () async {
      await certsSync(
        CertSyncConfig.backend(
          backend: MemoryVaultBackend(),
          passphrase: const InlineSecret('pw-vault'),
          readonly: false,
          ascApiKey: _testAscKey,
          appleTargets: const [target],
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: unavailableAsc(),
          jwtSigner: _FakeEs256Signer(),
          sleep: sleep,
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(actionsContext());
      expectKeyMasked();
    });

    test('by certsCheck', () async {
      await certsCheck(
        CertCheckConfig.backend(
          backend: MemoryVaultBackend(),
          passphrase: const InlineSecret('pw-vault'),
          ascApiKey: _testAscKey,
          appleTargets: const [target],
          format: fastFormat,
        ),
        connection: AscConnection(
          transport: unavailableAsc(),
          jwtSigner: _FakeEs256Signer(),
          sleep: sleep,
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
        now: () => fixedNow,
      )(actionsContext());
      expectKeyMasked();
    });

    test('by appleDevicesRegister', () async {
      await appleDevicesRegister(
        const AppleDevicesRegisterConfig(
          ascApiKey: _testAscKey,
          devices: [
            AppleDeviceEntry(
              udid: '00008030-0000000000000001',
              name: 'First Device',
            ),
          ],
        ),
        connection: AscConnection(
          transport: unavailableAsc(),
          jwtSigner: _FakeEs256Signer(),
          sleep: sleep,
          now: () => fixedNow,
        ),
        host: ShipHost.fake(isLinux: true),
      )(actionsContext());
      expectKeyMasked();
    });
  });
}
