import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/apple_provisioning.dart';
import 'package:xtask_ship/src/asc_auth.dart';
import 'package:xtask_ship/src/crypto.dart';
import 'package:xtask_ship/src/http_transport.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

final class _FakeEs256Signer implements JwtSigner {
  @override
  String get algorithm => 'ES256';

  @override
  Uint8List sign(Uint8List data) => Uint8List.fromList(List<int>.filled(64, 7));
}

ShipHttpResponse _jsonResponse(
  Map<String, Object?> body, {
  int statusCode = 200,
}) => ShipHttpResponse(
  statusCode: statusCode,
  headers: const {'content-type': 'application/json'},
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

void main() {
  late Directory scratch;
  late List<String> logs;

  setUp(() {
    scratch = Directory.systemTemp.createTempSync('xtask_ship_apple_prov_');
    logs = [];
  });

  tearDown(() {
    if (scratch.existsSync()) {
      scratch.deleteSync(recursive: true);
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
    root: scratch.path,
    workingDirectory: scratch.path,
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

  AppleProvisioningClient makeClient(ShipHttpTransport transport) {
    final ascClient = AscApiClient(
      key: const ResolvedAscApiKey(
        keyId: 'KEY1234567',
        issuerId: '11111111-2222-3333-4444-555555555555',
        privateKeyPem:
            '-----BEGIN PRIVATE KEY-----\nfake\n-----END PRIVATE KEY-----',
      ),
      transport: transport,
      signer: _FakeEs256Signer(),
      now: () => DateTime.utc(2026, 12),
    );
    return AppleProvisioningClient(ascClient);
  }

  group('Apple provisioning enums & models', () {
    test('maps every AppleCertificateType to exact ASC API value', () {
      expect(
        {for (final t in AppleCertificateType.values) t: t.apiValue},
        const {
          AppleCertificateType.iosDistribution: 'IOS_DISTRIBUTION',
          AppleCertificateType.iosDevelopment: 'IOS_DEVELOPMENT',
          AppleCertificateType.distribution: 'DISTRIBUTION',
          AppleCertificateType.development: 'DEVELOPMENT',
          AppleCertificateType.developerIdApplication:
              'DEVELOPER_ID_APPLICATION',
          AppleCertificateType.macAppDistribution: 'MAC_APP_DISTRIBUTION',
          AppleCertificateType.macInstallerDistribution:
              'MAC_INSTALLER_DISTRIBUTION',
        },
      );
      for (final type in AppleCertificateType.values) {
        expect(AppleCertificateType.fromApiValue(type.apiValue), type);
      }
      expect(
        () => AppleCertificateType.fromApiValue('UNKNOWN_CERT'),
        throwsFormatException,
      );
    });

    test('maps every AppleProfileType and AppleDevicePlatform accurately', () {
      expect(
        {for (final t in AppleProfileType.values) t: t.apiValue},
        const {
          AppleProfileType.iosAppStore: 'IOS_APP_STORE',
          AppleProfileType.iosAppAdhoc: 'IOS_APP_ADHOC',
          AppleProfileType.iosAppDevelopment: 'IOS_APP_DEVELOPMENT',
          AppleProfileType.macAppStore: 'MAC_APP_STORE',
          AppleProfileType.macAppDirect: 'MAC_APP_DIRECT',
          AppleProfileType.macAppDevelopment: 'MAC_APP_DEVELOPMENT',
        },
      );
      expect(AppleProfileType.iosAppStore.requiresDevices, isFalse);
      expect(AppleProfileType.iosAppAdhoc.requiresDevices, isTrue);
      expect(AppleProfileType.iosAppDevelopment.requiresDevices, isTrue);
      expect(AppleProfileType.macAppStore.isMacOs, isTrue);
      expect(AppleProfileType.macAppStore.fileExtension, 'provisionprofile');
      expect(AppleProfileType.iosAppStore.fileExtension, 'mobileprovision');
      expect(AppleProfileType.macAppDevelopment.requiresDevices, isTrue);
      expect(
        AppleProfileType.macAppDevelopment.devicePlatform,
        AppleDevicePlatform.macOs,
      );

      expect(AppleDevicePlatform.ios.apiValue, 'IOS');
      expect(AppleDevicePlatform.macOs.apiValue, 'MAC_OS');
      expect(
        AppleDevicePlatform.fromApiValue('MAC_OS'),
        AppleDevicePlatform.macOs,
      );
      expect(
        () => AppleDevicePlatform.fromApiValue('LINUX'),
        throwsFormatException,
      );
    });

    test(
      'parses AscCertificate and AscProfile payloads and decodes base64',
      () {
        final certDer = Uint8List.fromList([0x30, 0x82, 0x01, 0x0a]);
        final cert = AscCertificate.fromApiJson({
          'id': 'CERT1',
          'type': 'certificates',
          'attributes': {
            'name': 'Apple Distribution',
            'certificateType': 'DISTRIBUTION',
            'serialNumber': 'ABCDEF01',
            'expirationDate': '2027-05-01T12:00:00.000+00:00',
            'certificateContent': base64.encode(certDer),
          },
        });
        expect(cert.id, 'CERT1');
        expect(cert.certificateType, AppleCertificateType.distribution);
        expect(cert.serialNumber, 'ABCDEF01');
        expect(cert.expirationDate, DateTime.utc(2027, 5, 1, 12));
        expect(cert.certificateBytes, certDer);

        final profBytes = Uint8List.fromList([1, 2, 3, 4]);
        final profile = AscProfile.fromApiJson({
          'id': 'PROF1',
          'type': 'profiles',
          'attributes': {
            'name': 'AppStore com.example.app',
            'profileType': 'IOS_APP_STORE',
            'profileState': 'ACTIVE',
            'uuid': 'uuid-1234',
            'expirationDate': '2027-06-01T00:00:00Z',
            'profileContent': base64.encode(profBytes),
          },
        });
        expect(profile.isActive, isTrue);
        expect(profile.profileBytes, profBytes);
      },
    );
  });

  group('AppleProvisioningClient', () {
    test(
      'lists certificates with filter and follows links.next pagination',
      () async {
        final requests = <ShipHttpRequest>[];
        final client = makeClient((request) async {
          requests.add(request);
          if (request.uri.queryParameters['cursor'] == 'page2') {
            return _jsonResponse({
              'data': [
                {
                  'id': 'C2',
                  'type': 'certificates',
                  'attributes': {
                    'name': 'Cert 2',
                    'certificateType': 'DISTRIBUTION',
                    'serialNumber': '2222',
                  },
                },
              ],
              'links': {
                'self':
                    'https://api.appstoreconnect.apple.com/v1/certificates?cursor=page2',
              },
            });
          }
          return _jsonResponse({
            'data': [
              {
                'id': 'C1',
                'type': 'certificates',
                'attributes': {
                  'name': 'Cert 1',
                  'certificateType': 'DISTRIBUTION',
                  'serialNumber': '1111',
                },
              },
            ],
            'links': {
              'next':
                  'https://api.appstoreconnect.apple.com/v1/certificates?cursor=page2',
            },
          });
        });

        final certs = await client.listCertificates(
          makeContext(),
          type: AppleCertificateType.distribution,
        );

        expect(certs.map((c) => c.id), ['C1', 'C2']);
        expect(requests, hasLength(2));
        expect(
          requests.first.uri.queryParameters['filter[certificateType]'],
          'DISTRIBUTION',
        );
        expect(requests[1].uri.queryParameters['cursor'], 'page2');
      },
    );

    test('createCertificate & revokeCertificate send expected requests and '
        'reject path injection', () async {
      final requests = <ShipHttpRequest>[];
      final client = makeClient((request) async {
        requests.add(request);
        if (request.method == 'POST') {
          return _jsonResponse(
            {
              'data': {
                'id': 'NEW_CERT',
                'type': 'certificates',
                'attributes': {
                  'name': 'Apple Distribution: Team',
                  'certificateType': 'IOS_DISTRIBUTION',
                  'serialNumber': '9999',
                  'certificateContent': base64.encode([1, 2, 3]),
                },
              },
            },
            statusCode: 201,
          );
        }
        return ShipHttpResponse(statusCode: 204);
      });

      final created = await client.createCertificate(
        makeContext(),
        type: AppleCertificateType.iosDistribution,
        csrPem:
            '-----BEGIN CERTIFICATE REQUEST-----\n'
            'ABC\n'
            '-----END CERTIFICATE REQUEST-----',
      );
      expect(created.id, 'NEW_CERT');
      final postBody =
          jsonDecode(utf8.decode(requests.first.bodyBytes!))
              as Map<String, Object?>;
      final data = postBody['data']! as Map<String, Object?>;
      final attrs = data['attributes']! as Map<String, Object?>;
      expect(data['type'], 'certificates');
      expect(attrs['certificateType'], 'IOS_DISTRIBUTION');
      expect(attrs['csrContent'], contains('BEGIN CERTIFICATE REQUEST'));

      await client.revokeCertificate(makeContext(), 'NEW_CERT');
      expect(requests[1].method, 'DELETE');
      expect(requests[1].uri.path, '/v1/certificates/NEW_CERT');

      await expectLater(
        () => client.revokeCertificate(makeContext(), '../evil'),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
    });

    test(
      'requireBundleId picks exact identifier among prefix matches',
      () async {
        final client = makeClient(
          (_) async => _jsonResponse({
            'data': [
              {
                'id': 'BID_EXT',
                'type': 'bundleIds',
                'attributes': {
                  'identifier': 'com.example.app.widget',
                  'name': 'Widget',
                  'platform': 'IOS',
                },
              },
              {
                'id': 'BID_MAIN',
                'type': 'bundleIds',
                'attributes': {
                  'identifier': 'com.example.app',
                  'name': 'Main App',
                  'platform': 'UNIVERSAL',
                },
              },
            ],
          }),
        );

        final found = await client.requireBundleId(
          makeContext(),
          'com.example.app',
        );
        expect(found.id, 'BID_MAIN');
        expect(found.identifier, 'com.example.app');

        await expectLater(
          () => client.requireBundleId(makeContext(), 'com.example.missing'),
          throwsA(isA<ShipException>()),
        );
      },
    );

    test('listDevices, registerDevice, listProfiles, createProfile, and '
        'deleteProfile', () async {
      final requests = <ShipHttpRequest>[];
      final client = makeClient((request) async {
        requests.add(request);
        if (request.method == 'GET' && request.uri.path.endsWith('/devices')) {
          return _jsonResponse({
            'data': [
              {
                'id': 'DEV1',
                'type': 'devices',
                'attributes': {
                  'name': 'QA iPhone',
                  'udid': '00008030-AAAABBBB',
                  'platform': 'IOS',
                  'status': 'ENABLED',
                },
              },
            ],
          });
        }
        if (request.method == 'POST' && request.uri.path.endsWith('/devices')) {
          return _jsonResponse(
            {
              'data': {
                'id': 'DEV2',
                'type': 'devices',
                'attributes': {
                  'name': 'QA Mac',
                  'udid': 'MAC-UDID-1',
                  'platform': 'MAC_OS',
                  'status': 'ENABLED',
                },
              },
            },
            statusCode: 201,
          );
        }
        if (request.method == 'GET' && request.uri.path.endsWith('/profiles')) {
          return _jsonResponse({
            'data': [
              {
                'id': 'P1',
                'type': 'profiles',
                'attributes': {
                  'name': 'AdHoc App',
                  'profileType': 'IOS_APP_ADHOC',
                  'profileState': 'ACTIVE',
                  'uuid': 'u-1',
                },
              },
            ],
          });
        }
        if (request.method == 'POST' &&
            request.uri.path.endsWith('/profiles')) {
          return _jsonResponse(
            {
              'data': {
                'id': 'P2',
                'type': 'profiles',
                'attributes': {
                  'name': 'AdHoc App',
                  'profileType': 'IOS_APP_ADHOC',
                  'profileState': 'ACTIVE',
                  'uuid': 'u-2',
                  'profileContent': base64.encode([5, 6, 7]),
                },
              },
            },
            statusCode: 201,
          );
        }
        return ShipHttpResponse(statusCode: 204);
      });

      final devices = await client.listDevices(
        makeContext(),
        platform: AppleDevicePlatform.ios,
      );
      expect(devices.single.isEnabled, isTrue);

      final reg = await client.registerDevice(
        makeContext(),
        name: 'QA Mac',
        udid: 'MAC-UDID-1',
        platform: AppleDevicePlatform.macOs,
      );
      expect(reg.id, 'DEV2');
      expect(reg.platform, AppleDevicePlatform.macOs);

      final profiles = await client.listProfiles(
        makeContext(),
        name: 'AdHoc App',
        profileType: AppleProfileType.iosAppAdhoc,
      );
      expect(profiles.single.id, 'P1');

      final createdProfile = await client.createProfile(
        makeContext(),
        name: 'AdHoc App',
        profileType: AppleProfileType.iosAppAdhoc,
        bundleIdId: 'BID_MAIN',
        certificateIds: const ['C1'],
        deviceIds: const ['DEV1'],
      );
      expect(createdProfile.id, 'P2');
      final profileReqBody =
          jsonDecode(utf8.decode(requests[3].bodyBytes!))
              as Map<String, Object?>;
      final rels =
          (profileReqBody['data']! as Map<String, Object?>)['relationships']!
              as Map<String, Object?>;
      expect(rels.containsKey('devices'), isTrue);

      await client.deleteProfile(makeContext(), 'P2');
      expect(requests.last.method, 'DELETE');
      expect(requests.last.uri.path, '/v1/profiles/P2');
    });

    test('aborts pagination promptly when context is interrupted', () async {
      var interrupted = false;
      final client = makeClient((request) async {
        interrupted = true;
        return _jsonResponse({
          'data': [
            {
              'id': 'C1',
              'type': 'certificates',
              'attributes': {
                'name': 'Cert 1',
                'certificateType': 'DISTRIBUTION',
                'serialNumber': '1111',
              },
            },
          ],
          'links': {
            'next':
                'https://api.appstoreconnect.apple.com/v1/certificates?cursor=2',
          },
        });
      });

      await expectLater(
        () => client.listCertificates(
          makeContext(isInterrupted: () => interrupted),
        ),
        throwsA(isA<ShipException>()),
      );
    });
  });

  group('OpenSSL helpers', () {
    test('generateRsaCsr locks key 0600, emits CI mask, cleans temp files, '
        'and preserves ExitCode.missingTool', () async {
      final runCalls = <List<String>>[];
      List<String>? opensslArgv;
      String? keyFilePath;
      String? csrFilePath;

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
              runCalls.add(argv);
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
              opensslArgv = argv;
              keyFilePath = argv[argv.indexOf('-keyout') + 1];
              csrFilePath = argv[argv.indexOf('-out') + 1];
              File(keyFilePath!).writeAsStringSync(
                '-----BEGIN PRIVATE KEY-----\n'
                'SECRET_KEY_BODY\n'
                '-----END PRIVATE KEY-----\n',
              );
              File(csrFilePath!).writeAsStringSync(
                '-----BEGIN CERTIFICATE REQUEST-----\n'
                'CSR_BODY\n'
                '-----END CERTIFICATE REQUEST-----\n',
              );
              return (exitCode: ExitCode.success, stdout: '', stderr: '');
            },
      );

      final result = await generateRsaCsr(
        ctx,
        scratch,
        commonName: 'Example Distribution',
        email: 'ci@example.com',
        host: ShipHost.fake(isLinux: true),
      );

      expect(result.privateKeyPem, contains('SECRET_KEY_BODY'));
      expect(result.csrPem, contains('CSR_BODY'));
      expect(
        runCalls.any(
          (a) =>
              a.length == 3 &&
              a[0] == 'chmod' &&
              a[1] == '0600' &&
              a[2] == keyFilePath,
        ),
        isTrue,
      );
      expect(
        opensslArgv,
        containsAllInOrder([
          'openssl',
          'req',
          '-new',
          '-newkey',
          'rsa:2048',
          '-nodes',
        ]),
      );
      expect(
        opensslArgv,
        contains('/CN=Example Distribution/emailAddress=ci@example.com'),
      );
      expect(logs, contains('::add-mask::SECRET_KEY_BODY'));
      // Temporary files must be deleted after returning.
      expect(File(keyFilePath!).existsSync(), isFalse);
      expect(File(csrFilePath!).existsSync(), isFalse);

      // Rejects subject injection.
      await expectLater(
        () => generateRsaCsr(ctx, scratch, commonName: 'Bad/O=Injected'),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Preserves ExitCode.missingTool when openssl is missing.
      final missingCtx = makeContext(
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
      await expectLater(
        () => generateRsaCsr(
          missingCtx,
          scratch,
          commonName: 'Example',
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
    });

    test(
      'buildPkcs12 passes password strictly via env:XTASK_P12_EXPORT_PASS '
      '(never argv), emits CI mask, converts DER to PEM, and cleans up',
      () async {
        final runCalls = <List<String>>[];
        List<String>? opensslArgv;
        Map<String, String>? opensslEnv;
        String? certPemContent;
        String? outPath;
        String? keyPath;
        String? certPath;

        const exportPassword = 'SuperSecretP12Password!42';
        const privKeyPem =
            '-----BEGIN PRIVATE KEY-----\n'
            'PRIVATE_KEY_LINE\n'
            '-----END PRIVATE KEY-----\n';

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
                runCalls.add(argv);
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
                opensslArgv = argv;
                opensslEnv = env;
                keyPath = argv[argv.indexOf('-inkey') + 1];
                certPath = argv[argv.indexOf('-in') + 1];
                outPath = argv[argv.indexOf('-out') + 1];
                certPemContent = File(certPath!).readAsStringSync();
                File(outPath!).writeAsBytesSync([0x30, 0x82, 0x05, 0xaa]);
                return (exitCode: ExitCode.success, stdout: '', stderr: '');
              },
        );

        final p12Bytes = await buildPkcs12(
          ctx,
          scratch,
          certificateDer: Uint8List.fromList([0x30, 0x82, 0x01, 0x02]),
          privateKeyPem: privKeyPem,
          exportPassword: exportPassword,
          friendlyName: 'Apple Distribution',
          host: ShipHost.fake(isLinux: true),
        );

        expect(p12Bytes, Uint8List.fromList([0x30, 0x82, 0x05, 0xaa]));
        expect(certPemContent, startsWith('-----BEGIN CERTIFICATE-----\n'));
        expect(certPemContent, contains('-----END CERTIFICATE-----'));

        // Password must NEVER appear in argv; uses env:XTASK_P12_EXPORT_PASS.
        expect(
          opensslArgv,
          containsAllInOrder(['-passout', 'env:XTASK_P12_EXPORT_PASS']),
        );
        expect(opensslArgv!.join(' '), isNot(contains(exportPassword)));
        expect(opensslEnv?['XTASK_P12_EXPORT_PASS'], exportPassword);

        // Both password and private key must be masked in CI logs.
        expect(logs, contains('::add-mask::$exportPassword'));
        expect(logs, contains('::add-mask::PRIVATE_KEY_LINE'));

        // Both private key and p12 output must be chmod 0600 on POSIX.
        expect(
          runCalls.where(
            (a) =>
                a.length >= 3 &&
                a[0] == 'chmod' &&
                a[1] == '0600' &&
                (a.length == 3 || (a.length == 4 && a[2] == '--')),
          ),
          hasLength(2),
        );

        // Scratch files deleted in finally.
        expect(File(keyPath!).existsSync(), isFalse);
        expect(File(certPath!).existsSync(), isFalse);
        expect(File(outPath!).existsSync(), isFalse);
      },
    );

    test('buildPkcs12 redacts exportPassword from stderr and preserves '
        'ExitCode.missingTool', () async {
      const secretPass = 'TopSecretExportPass999';
      final failingCtx = makeContext(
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
              exitCode: 1,
              stdout: '',
              stderr: 'error processing $secretPass',
            ),
      );

      await expectLater(
        () => buildPkcs12(
          failingCtx,
          scratch,
          certificateDer: Uint8List.fromList([1, 2, 3]),
          privateKeyPem:
              '-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----',
          exportPassword: secretPass,
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.message, 'message', contains('<redacted>'))
              .having(
                (e) => e.message,
                'message',
                isNot(contains(secretPass)),
              ),
        ),
      );

      final missingCtx = makeContext(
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

      await expectLater(
        () => buildPkcs12(
          missingCtx,
          scratch,
          certificateDer: Uint8List.fromList([1, 2, 3]),
          privateKeyPem:
              '-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----',
          exportPassword: secretPass,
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
    });
  });
}
