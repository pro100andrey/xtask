import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/asc_auth.dart';
import 'package:xtask_ship/src/crypto.dart';
import 'package:xtask_ship/src/http_transport.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';

import 'contracts/asc/asc_contract.dart';

/// Builds a valid PKCS#8 `.p8` PEM for a deterministic NIST P-256 test scalar
/// (`d = 0x112233...`, well within `1..n-1`) without shelling out to OpenSSL.
String _makeTestP8Pem() {
  final d = BigInt.parse(
    'c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721',
    radix: 16,
  );
  final keyBytes = Uint8List(32);
  var remaining = d;
  for (var i = 31; i >= 0; i--) {
    keyBytes[i] = (remaining & BigInt.from(0xff)).toInt();
    remaining >>= 8;
  }
  // SEC1 ECPrivateKey: SEQUENCE { version(1), OCTET STRING(d) }
  final sec1 = derEncodeSequence([
    derEncodeInteger(BigInt.one),
    derEncodeTag(0x04, keyBytes),
  ]);
  // AlgorithmIdentifier: SEQUENCE { OID id-ecPublicKey, OID prime256v1 }
  final oidEcPublicKey = derEncodeTag(0x06, const [
    0x2a,
    0x86,
    0x48,
    0xce,
    0x3d,
    0x02,
    0x01,
  ]);
  final oidPrime256v1 = derEncodeTag(0x06, const [
    0x2a,
    0x86,
    0x48,
    0xce,
    0x3d,
    0x03,
    0x01,
    0x07,
  ]);
  final algId = derEncodeSequence([oidEcPublicKey, oidPrime256v1]);
  // PKCS#8 PrivateKeyInfo: SEQUENCE { version(0), algId, OCTET STRING(sec1) }
  final pkcs8 = derEncodeSequence([
    derEncodeInteger(BigInt.zero),
    algId,
    derEncodeTag(0x04, sec1),
  ]);
  final b64 = base64.encode(pkcs8);
  return '-----BEGIN PRIVATE KEY-----\n$b64\n-----END PRIVATE KEY-----\n';
}

final class _FakeJwtSigner implements JwtSigner {
  _FakeJwtSigner({this.algorithm = 'ES256'});

  @override
  final String algorithm;

  var signCount = 0;

  @override
  Uint8List sign(Uint8List data) {
    signCount++;
    return Uint8List.fromList(List<int>.filled(64, signCount));
  }
}

void main() {
  registerAscContractCheck();

  final testP8Pem = _makeTestP8Pem();

  VerbContext makeContext({
    Map<String, String> env = const {},
    Future<int> Function(List<String> argv, {String? workingDirectory})? start,
    List<String>? logs,
  }) => VerbContext(
    args: const [],
    env: env,
    root: Directory.systemTemp.path,
    workingDirectory: Directory.systemTemp.path,
    log: (logs ?? <String>[]).add,
    start: start ?? (_, {workingDirectory}) async => ExitCode.success,
  );

  group('AscApiKey & resolveAscApiKey', () {
    test('AscApiKey.env() resolves defaults and redacts privateKeyPem in '
        'toString()', () async {
      final ctx = makeContext(
        env: {
          'ASC_KEY_ID': ' 2X9R4HXF34 ',
          'ASC_ISSUER_ID': ' 69a6de70-1234-47e3-e053-5b8c7c11a4d1 ',
          'ASC_KEY_P8_BASE64': base64.encode(utf8.encode(testP8Pem)),
        },
      );

      final resolved = await resolveAscApiKey(ctx, const AscApiKey.env());
      expect(resolved.keyId, '2X9R4HXF34');
      expect(resolved.issuerId, '69a6de70-1234-47e3-e053-5b8c7c11a4d1');
      expect(resolved.privateKeyPem, testP8Pem);
      expect('$resolved', isNot(contains('BEGIN PRIVATE KEY')));
      expect('$resolved', contains('<redacted>'));

      const customEnv = AscApiKey.env(
        keyId: 'CUSTOM_KEY_ID',
        issuerId: 'CUSTOM_ISSUER_ID',
        privateKey: 'CUSTOM_P8_PEM',
        privateKeyEncoding: SecretEncoding.utf8,
      );
      final customResolved = await resolveAscApiKey(
        makeContext(
          env: {
            'CUSTOM_KEY_ID': 'ZZ99YY88XX',
            'CUSTOM_ISSUER_ID': 'issuer-custom',
            'CUSTOM_P8_PEM': testP8Pem,
          },
        ),
        customEnv,
      );
      expect(customResolved.keyId, 'ZZ99YY88XX');
      expect(customResolved.issuerId, 'issuer-custom');
      expect(customResolved.privateKeyPem, testP8Pem);
    });

    test('rejects unsafe keyId values and invalid issuerId', () async {
      for (final badKeyId in ['../evil', 'a/b', r'a\b', 'bad id', 'key.p8']) {
        await expectLater(
          resolveAscApiKey(
            makeContext(),
            AscApiKey(
              keyId: InlineSecret(badKeyId),
              issuerId: const InlineSecret('issuer-1'),
              privateKey: InlineSecret(testP8Pem),
            ),
          ),
          throwsA(
            isA<SecretException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
          reason: 'should reject keyId `$badKeyId`',
        );
      }

      await expectLater(
        resolveAscApiKey(
          makeContext(),
          AscApiKey(
            keyId: const InlineSecret('KEY123'),
            issuerId: const InlineSecret('line1\nline2'),
            privateKey: InlineSecret(testP8Pem),
          ),
        ),
        throwsA(isA<SecretException>()),
      );

      await expectLater(
        resolveAscApiKey(
          makeContext(),
          AscApiKey(
            keyId: const InlineSecret('KEY123'),
            issuerId: const InlineSecret('issuer\x00one'),
            privateKey: InlineSecret(testP8Pem),
          ),
        ),
        throwsA(isA<SecretException>()),
      );
    });

    test('materializeP8 writes AuthKey_<keyId>.p8 with chmod 0600 on POSIX '
        'and validates keyId', () async {
      final ran = <List<String>>[];
      final ctx = makeContext(
        start: (argv, {workingDirectory}) async {
          ran.add(argv);
          if (!Platform.isWindows && argv.first == 'chmod') {
            final r = await Process.run(argv.first, argv.skip(1).toList());
            return r.exitCode;
          }
          return ExitCode.success;
        },
      );
      final key = ResolvedAscApiKey(
        keyId: 'AB12CD34EF',
        issuerId: 'issuer-uuid',
        privateKeyPem: testP8Pem,
      );

      await ctx.withScratchDir((scratch) async {
        final file = await key.materializeP8(
          ctx,
          scratch,
          host: ShipHost.fake(isLinux: true),
        );
        expect(file.path, endsWith('AuthKey_AB12CD34EF.p8'));
        expect(file.readAsStringSync(), testP8Pem);
        expect(ran, hasLength(1));
        expect(ran.single, [
          'chmod',
          '0600',
          allOf(contains('.xtask_secret_'), endsWith('AuthKey_AB12CD34EF.p8')),
        ]);
        if (!Platform.isWindows) {
          expect(file.statSync().mode & 0x1FF, 0x180);
        }

        // Also guards directly constructed keys with unsafe keyId.
        const badKey = ResolvedAscApiKey(
          keyId: '../escape',
          issuerId: 'issuer',
          privateKeyPem: 'pem',
        );
        await expectLater(
          badKey.materializeP8(
            ctx,
            scratch,
            host: ShipHost.fake(isLinux: true),
          ),
          throwsA(isA<SecretException>()),
        );
      });
    });
  });

  group('AscApiClient JWT minting & caching', () {
    test('mints verifiable ES256 JWT with exact App Store Connect claims', () {
      final clock = DateTime.utc(2026, 12, 2, 12);
      final key = ResolvedAscApiKey(
        keyId: '2X9R4HXF34',
        issuerId: '69a6de70-1234-47e3-e053-5b8c7c11a4d1',
        privateKeyPem: testP8Pem,
      );
      final client = AscApiClient(
        key: key,
        transport: (_) async => ShipHttpResponse(statusCode: 200),
        now: () => clock,
      );

      final jwt = client.bearerToken();
      final parts = jwt.split('.');
      expect(parts, hasLength(3));

      final header =
          jsonDecode(utf8.decode(base64UrlDecode(parts[0])))
              as Map<String, Object?>;
      final payload =
          jsonDecode(utf8.decode(base64UrlDecode(parts[1])))
              as Map<String, Object?>;
      final sig = base64UrlDecode(parts[2]);

      expect(header, {'alg': 'ES256', 'kid': '2X9R4HXF34', 'typ': 'JWT'});
      final expectedIat = clock.millisecondsSinceEpoch ~/ 1000;
      expect(payload, {
        'iss': '69a6de70-1234-47e3-e053-5b8c7c11a4d1',
        'iat': expectedIat,
        'exp': expectedIat + 1080,
        'aud': 'appstoreconnect-v1',
      });

      final ecKey = EcPrivateKey.fromPem(testP8Pem);
      final signingInput = Uint8List.fromList(
        utf8.encode('${parts[0]}.${parts[1]}'),
      );
      expect(
        ecdsaP256Verify(ecKey.publicKeyUncompressed, signingInput, sig),
        isTrue,
      );
    });

    test('caches JWT until < 60s remain and refreshes on expiry or backward '
        'clock skew', () {
      var currentTime = DateTime.utc(2026, 12, 2, 12);
      final signer = _FakeJwtSigner();
      final client = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused-when-signer-injected',
        ),
        transport: (_) async => ShipHttpResponse(statusCode: 200),
        signer: signer,
        now: () => currentTime,
      );

      final first = client.bearerToken();
      expect(signer.signCount, 1);

      // Exactly 60 seconds left (1020s elapsed) still reuses cached token.
      currentTime = currentTime.add(const Duration(seconds: 1020));
      expect(client.bearerToken(), first);
      expect(signer.signCount, 1);

      // 59 seconds left (1021s elapsed) refreshes.
      currentTime = currentTime.add(const Duration(seconds: 1));
      final second = client.bearerToken();
      expect(second, isNot(first));
      expect(signer.signCount, 2);

      // Backward clock jump refreshes rather than reusing an over-long token.
      currentTime = currentTime.subtract(const Duration(seconds: 5));
      final third = client.bearerToken();
      expect(third, isNot(second));
      expect(signer.signCount, 3);
    });

    test('rejects invalid .p8 key with SecretException and non-ES256 signer '
        'with ArgumentError', () {
      expect(
        () => AscApiClient(
          key: const ResolvedAscApiKey(
            keyId: 'KEY1',
            issuerId: 'ISS1',
            privateKeyPem: 'NOT-A-VALID-PEM-SECRET',
          ),
          transport: (_) async => ShipHttpResponse(statusCode: 200),
        ),
        throwsA(
          isA<SecretException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having(
                (e) => e.message,
                'no leak',
                isNot(contains('NOT-A-VALID-PEM-SECRET')),
              ),
        ),
      );

      expect(
        () => AscApiClient(
          key: const ResolvedAscApiKey(
            keyId: 'KEY1',
            issuerId: 'ISS1',
            privateKeyPem: 'ignored',
          ),
          transport: (_) async => ShipHttpResponse(statusCode: 200),
          signer: _FakeJwtSigner(algorithm: 'RS256'),
        ),
        throwsArgumentError,
      );

      // Multi-line issuerId and maxAttempts < 1 are rejected.
      expect(
        () => AscApiClient(
          key: const ResolvedAscApiKey(
            keyId: 'KEY1',
            issuerId: 'ISS1\nINJECTED',
            privateKeyPem: 'ignored',
          ),
          transport: (_) async => ShipHttpResponse(statusCode: 200),
          signer: _FakeJwtSigner(),
        ),
        throwsA(isA<SecretException>()),
      );
      expect(
        () => AscApiClient(
          key: const ResolvedAscApiKey(
            keyId: 'KEY1',
            issuerId: 'ISS1',
            privateKeyPem: 'ignored',
          ),
          transport: (_) async => ShipHttpResponse(statusCode: 200),
          signer: _FakeJwtSigner(),
          maxAttempts: 0,
        ),
        throwsArgumentError,
      );

      // Whitespace around keyId / issuerId is trimmed in JWT claims.
      final trimmedClient = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: '  KEY1  ',
          issuerId: '  ISS1  ',
          privateKeyPem: 'ignored',
        ),
        transport: (_) async => ShipHttpResponse(statusCode: 200),
        signer: _FakeJwtSigner(),
      );
      final parts = trimmedClient.bearerToken().split('.');
      final hdr =
          jsonDecode(utf8.decode(base64UrlDecode(parts[0])))
              as Map<String, Object?>;
      final pay =
          jsonDecode(utf8.decode(base64UrlDecode(parts[1])))
              as Map<String, Object?>;
      expect(hdr['kid'], 'KEY1');
      expect(pay['iss'], 'ISS1');
    });

    test('clears cached bearer token on HTTP 401 so next call mints a fresh '
        'JWT', () async {
      final signer = _FakeJwtSigner();
      final authHeaders = <String>[];
      var call = 0;
      final client = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'ignored',
        ),
        signer: signer,
        now: () => DateTime.utc(2026, 12, 2, 12),
        transport: checkedAsc((req) async {
          authHeaders.add(req.headers['Authorization']!);
          call++;
          if (call == 1) {
            return ShipHttpResponse(statusCode: 401);
          }
          return ShipHttpResponse(
            statusCode: 200,
            bodyBytes: Uint8List.fromList(utf8.encode('{"data":[]}')),
          );
        }),
      );

      await expectLater(
        client.getJson(makeContext(), '/apps'),
        throwsA(
          isA<ShipHttpException>().having((e) => e.statusCode, 'status', 401),
        ),
      );
      expect(signer.signCount, 1);

      await client.getJson(makeContext(), '/apps');
      expect(signer.signCount, 2);
      expect(authHeaders[1], isNot(authHeaders[0]));
    });
  });

  group('AscApiClient HTTP operations', () {
    test('sends getJson, postJson, patchJson, delete with Bearer auth and '
        'retries transient responses', () async {
      final seen = <ShipHttpRequest>[];
      var callIndex = 0;
      final client = AscApiClient(
        key: ResolvedAscApiKey(
          keyId: 'KEY99',
          issuerId: 'ISS99',
          privateKeyPem: testP8Pem,
        ),
        signer: _FakeJwtSigner(),
        sleep: (_) async {},
        transport: checkedAsc((req) async {
          seen.add(req);
          callIndex++;
          if (callIndex == 1) {
            return ShipHttpResponse(
              statusCode: 429,
              headers: {'Retry-After': '1'},
            );
          }
          if (req.method == 'DELETE') {
            return ShipHttpResponse(statusCode: 204);
          }
          // GET lists; POST creates (201); PATCH answers the resource.
          final Object? data;
          if (req.method == 'GET') {
            data = [
              {'type': 'apps', 'id': 'ok'},
            ];
          } else {
            data = {
              'type': req.uri.pathSegments[1],
              'id': 'ok',
            };
          }
          return ShipHttpResponse(
            statusCode: req.method == 'POST' ? 201 : 200,
            bodyBytes: Uint8List.fromList(
              utf8.encode(jsonEncode({'data': data})),
            ),
          );
        }),
      );
      final ctx = makeContext();

      final getResult = await client.getJson(
        ctx,
        '/apps',
        query: const {'filter[bundleId]': 'com.example.app'},
      );
      expect(getResult['data'], [
        {'type': 'apps', 'id': 'ok'},
      ]);
      expect(seen, hasLength(2), reason: 'retried initial 429');
      expect(
        seen.last.uri.toString(),
        'https://api.appstoreconnect.apple.com/v1/apps'
        '?filter%5BbundleId%5D=com.example.app',
      );
      expect(seen.last.headers['Authorization'], startsWith('Bearer '));
      expect(seen.last.headers['Accept'], 'application/json');

      final postResult = await client.postJson(ctx, 'certificates', {
        'data': {
          'type': 'certificates',
          'attributes': {
            'certificateType': 'DISTRIBUTION',
            'csrContent': 'CSR',
          },
        },
      });
      expect(postResult['data'], {'type': 'certificates', 'id': 'ok'});
      expect(
        seen.last.uri.toString(),
        'https://api.appstoreconnect.apple.com/v1/certificates',
      );
      expect(seen.last.headers['Content-Type'], 'application/json');
      expect(jsonDecode(utf8.decode(seen.last.bodyBytes!)), {
        'data': {
          'type': 'certificates',
          'attributes': {
            'certificateType': 'DISTRIBUTION',
            'csrContent': 'CSR',
          },
        },
      });

      final patchResult = await client.patchJson(ctx, '/builds/123', {
        'data': {
          'type': 'builds',
          'id': '123',
          'attributes': {'usesNonExemptEncryption': false},
        },
      });
      expect(patchResult['data'], {'type': 'builds', 'id': 'ok'});
      expect(
        seen.last.uri.toString(),
        'https://api.appstoreconnect.apple.com/v1/builds/123',
      );

      await client.delete(ctx, '/profiles/456');
      expect(seen.last.method, 'DELETE');
      expect(
        seen.last.uri.toString(),
        'https://api.appstoreconnect.apple.com/v1/profiles/456',
      );
    });

    test('parses Apple errors array into concise ShipException and redacts '
        'echoed tokens', () async {
      final signer = _FakeJwtSigner();
      late String issuedToken;
      final client = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: signer,
        transport: checkedAsc((req) async {
          issuedToken = req.headers['Authorization']!.substring(
            'Bearer '.length,
          );
          return ShipHttpResponse(
            statusCode: 409,
            bodyBytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'errors': [
                    {
                      'status': '409',
                      'code': 'ENTITY_ERROR.ATTRIBUTE.INVALID',
                      'title': 'The provided entity includes an invalid value',
                      'detail': 'Bundle ID already exists (echo: $issuedToken)',
                    },
                  ],
                }),
              ),
            ),
          );
        }),
      );

      await expectLater(
        client.postJson(makeContext(), '/devices', const {
          'data': {
            'type': 'devices',
            'attributes': {
              'name': 'iPhone',
              'udid': '00008112-0011223344556677',
              'platform': 'IOS',
            },
          },
        }),
        throwsA(
          isA<ShipHttpException>()
              .having((e) => e.statusCode, 'statusCode', 409)
              .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
              .having(
                (e) => e.message,
                'contains Apple error code',
                contains('[ENTITY_ERROR.ATTRIBUTE.INVALID]'),
              )
              .having(
                (e) => e.message,
                'contains detail',
                contains('Bundle ID already exists'),
              )
              .having(
                (e) => e.message,
                'never leaks bearer JWT',
                isNot(contains(issuedToken)),
              ),
        ),
      );
    });

    test('shows errors[].meta.associatedErrors in the message', () async {
      final client = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: _FakeJwtSigner(),
        transport: checkedAsc(
          (req) async => ShipHttpResponse(
            statusCode: 409,
            bodyBytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'errors': [
                    {
                      'status': '409',
                      'code': 'ENTITY_ERROR',
                      'title': 'There is a problem with the request entity',
                      'detail': 'Unable to add the version to the submission',
                      'meta': {
                        'associatedErrors': {
                          '/v1/appStoreVersions/ver-1': [
                            {
                              'code': 'ENTITY_ERROR.ATTRIBUTE.REQUIRED',
                              'detail':
                                  'You must provide a value for the export '
                                  'compliance (unfulfilled compliance '
                                  'requirement).',
                            },
                          ],
                        },
                      },
                    },
                  ],
                }),
              ),
            ),
          ),
        ),
      );

      await expectLater(
        client.postJson(makeContext(), '/reviewSubmissionItems', const {
          'data': {
            'type': 'reviewSubmissionItems',
            'relationships': {
              'reviewSubmission': {
                'data': {'type': 'reviewSubmissions', 'id': 'rev-1'},
              },
              'appStoreVersion': {
                'data': {'type': 'appStoreVersions', 'id': 'ver-1'},
              },
            },
          },
        }),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('Unable to add the version to the submission'),
              contains('/v1/appStoreVersions/ver-1'),
              contains('[ENTITY_ERROR.ATTRIBUTE.REQUIRED]'),
              contains('unfulfilled compliance requirement'),
            ),
          ),
        ),
      );
    });

    test('refuses foreign hosts and protocol-relative URLs', () async {
      var called = false;
      final client = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: _FakeJwtSigner(),
        transport: (_) async {
          called = true;
          return ShipHttpResponse(statusCode: 200);
        },
      );

      for (final badPath in [
        'https://evil.example.com/v1/apps',
        'https://user:pass@api.appstoreconnect.apple.com/v1/apps',
        '//evil.example.com/v1/apps',
        '///evil.example.com/v1/apps',
        'http://[::1',
      ]) {
        await expectLater(
          client.getJson(makeContext(), badPath),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
          reason: 'must refuse `$badPath`',
        );
      }
      expect(called, isFalse);
    });

    test('resolves root-relative /v1/... without doubling and preserves '
        'repeated queryParametersAll', () async {
      final seenUris = <Uri>[];
      final client = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: _FakeJwtSigner(),
        transport: checkedAsc((req) async {
          seenUris.add(req.uri);
          return ShipHttpResponse(
            statusCode: 200,
            bodyBytes: Uint8List.fromList(utf8.encode('{"data":[]}')),
          );
        }),
      );

      await client.getJson(
        makeContext(),
        '/v1/apps?filter[bundleId]=a.b&filter[bundleId]=c.d',
        query: const {'limit': '50'},
      );
      expect(seenUris.single.path, '/v1/apps');
      expect(seenUris.single.queryParametersAll['filter[bundleId]'], [
        'a.b',
        'c.d',
      ]);
      expect(seenUris.single.queryParameters['limit'], '50');
    });

    test(
      'sends /v2/... to App Store Connect v2 rather than under /v1/',
      () async {
        final seenUris = <Uri>[];
        final client = AscApiClient(
          key: const ResolvedAscApiKey(
            keyId: 'KEY1',
            issuerId: 'ISS1',
            privateKeyPem: 'unused',
          ),
          signer: _FakeJwtSigner(),
          transport: (req) async {
            seenUris.add(req.uri);
            return ShipHttpResponse(
              statusCode: 200,
              bodyBytes: Uint8List.fromList(utf8.encode('{"data":[]}')),
            );
          },
        );

        await client.getJson(makeContext(), '/v2/inAppPurchases/1');
        await client.getJson(makeContext(), 'apps');
        expect(seenUris.map((uri) => uri.path), [
          '/v2/inAppPurchases/1',
          '/v1/apps',
        ]);
      },
    );

    test('creates a resource once: a POST that answered 5xx is not repeated, '
        'since App Store Connect may have created it', () async {
      var attempts = 0;
      final client = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: _FakeJwtSigner(),
        transport: checkedAsc((req) async {
          attempts++;
          return ShipHttpResponse(statusCode: 504);
        }),
        sleep: (_) async {},
      );

      await expectLater(
        client.postJson(makeContext(), '/v1/certificates', const {
          'data': {
            'type': 'certificates',
            'attributes': {
              'certificateType': 'DISTRIBUTION',
              'csrContent': 'CSR',
            },
          },
        }),
        throwsA(
          isA<ShipHttpException>().having((e) => e.statusCode, 'status', 504),
        ),
      );
      expect(attempts, 1);
    });

    test('getPaginated follows links.next, enforces same-origin, detects '
        'cycles, and enforces maxPages', () async {
      final seen = <Uri>[];
      var page = 0;
      final client = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: _FakeJwtSigner(),
        transport: checkedAsc((req) async {
          seen.add(req.uri);
          page++;
          if (page == 1) {
            return ShipHttpResponse(
              statusCode: 200,
              bodyBytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'data': [
                      {'type': 'apps', 'id': '1'},
                    ],
                    'links': {
                      'next':
                          'https://api.appstoreconnect.apple.com/v1/apps?cursor=p2',
                    },
                  }),
                ),
              ),
            );
          }
          if (page == 2) {
            return ShipHttpResponse(
              statusCode: 200,
              bodyBytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'data': [
                      {'type': 'apps', 'id': '2'},
                    ],
                    'links': {'next': '/v1/apps?cursor=p3'},
                  }),
                ),
              ),
            );
          }
          return ShipHttpResponse(
            statusCode: 200,
            bodyBytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'data': [
                    {'type': 'apps', 'id': '3'},
                  ],
                  'links': const <String, Object?>{},
                }),
              ),
            ),
          );
        }),
      );

      final all = await client.getPaginated(
        makeContext(),
        '/apps',
        query: const {'limit': '1'},
      );
      expect(all.map((e) => e['id']).toList(), ['1', '2', '3']);
      expect(seen.map((u) => u.path).toList(), [
        '/v1/apps',
        '/v1/apps',
        '/v1/apps',
      ]);

      // Foreign next link is refused.
      final foreignClient = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: _FakeJwtSigner(),
        transport: (_) async => ShipHttpResponse(
          statusCode: 200,
          bodyBytes: Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'data': const <Object?>[],
                'links': {'next': 'https://evil.example.com/v1/apps?cursor=2'},
              }),
            ),
          ),
        ),
      );
      await expectLater(
        foreignClient.getPaginated(makeContext(), '/apps'),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Cycle detection.
      final cyclicClient = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: _FakeJwtSigner(),
        transport: (_) async => ShipHttpResponse(
          statusCode: 200,
          bodyBytes: Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'data': const <Object?>[],
                'links': {
                  'next': 'https://api.appstoreconnect.apple.com/v1/apps',
                },
              }),
            ),
          ),
        ),
      );
      await expectLater(
        cyclicClient.getPaginated(makeContext(), '/apps'),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'cycle',
            contains('cycle'),
          ),
        ),
      );

      // maxPages cap.
      var capPage = 0;
      final endlessClient = AscApiClient(
        key: const ResolvedAscApiKey(
          keyId: 'KEY1',
          issuerId: 'ISS1',
          privateKeyPem: 'unused',
        ),
        signer: _FakeJwtSigner(),
        transport: (_) async {
          capPage++;
          return ShipHttpResponse(
            statusCode: 200,
            bodyBytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'data': const <Object?>[],
                  'links': {'next': '/v1/apps?cursor=p${capPage + 1}'},
                }),
              ),
            ),
          );
        },
      );
      await expectLater(
        endlessClient.getPaginated(makeContext(), '/apps', maxPages: 2),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'exceeded',
            contains('exceeded 2 pages'),
          ),
        ),
      );
    });

    for (final (status, absent) in [(404, true), (403, false)]) {
      test('a $status is ${absent ? 'absence' : 'a failure'} to getOptional '
          'and deleteIfPresent', () async {
        final requests = <String>[];
        final client = AscApiClient(
          key: const ResolvedAscApiKey(
            keyId: 'KEY123',
            issuerId: 'issuer-1',
            privateKeyPem:
                '-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----',
          ),
          signer: _FakeJwtSigner(),
          transport: (request) async {
            requests.add('${request.method} ${request.uri.path}');
            return ShipHttpResponse(statusCode: status);
          },
        );
        final refused = throwsA(
          isA<ShipHttpException>().having((e) => e.statusCode, 'status', 403),
        );
        final get = client.getOptional(makeContext(), '/builds/b1');
        await expectLater(get, absent ? completion(isNull) : refused);
        final delete = client.deleteIfPresent(makeContext(), '/profiles/p1');
        await expectLater(delete, absent ? completes : refused);
        expect(requests, ['GET /v1/builds/b1', 'DELETE /v1/profiles/p1']);
      });
    }
  });
}
