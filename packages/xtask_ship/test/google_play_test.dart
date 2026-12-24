import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/common/errors.dart';
import 'package:xtask_ship/src/common/http_transport.dart';
import 'package:xtask_ship/src/common/platform.dart';
import 'package:xtask_ship/src/common/release_notes.dart';
import 'package:xtask_ship/src/common/secret.dart';
import 'package:xtask_ship/src/crypto/der.dart';
import 'package:xtask_ship/src/google_play/auth.dart';
import 'package:xtask_ship/src/google_play/client.dart';
import 'package:xtask_ship/src/google_play/config.dart';
import 'package:xtask_ship/src/google_play/upload.dart';
import 'package:xtask_ship/src/zip/model.dart';

import 'contracts/play/play_contract.dart';
import 'support/jwt_signer.dart';
import 'support/signature_checks.dart';
import 'support/verb_context.dart';
import 'support/zip_writer.dart';

/// Builds a real 2049-bit RSA PKCS#8 PEM key deterministically in pure Dart
/// (using two verified 1025-bit primes) so RS256 signing & verification run
/// offline in milliseconds with zero external tools.
({String pem, BigInt modulus, BigInt publicExponent}) _makeTestRsaKey() {
  // Two verified 1025-bit primes (2^1024 + 643 and 2^1024 + 1081).
  final primeP = (BigInt.one << 1024) + BigInt.from(643);
  final primeQ = (BigInt.one << 1024) + BigInt.from(1081);
  final n = primeP * primeQ;
  final e = BigInt.from(65537);
  final phi = (primeP - BigInt.one) * (primeQ - BigInt.one);
  final d = e.modInverse(phi);
  final dP = d % (primeP - BigInt.one);
  final dQ = d % (primeQ - BigInt.one);
  final qInv = primeQ.modInverse(primeP);

  final pkcs1 = derEncodeSequence([
    derEncodeInteger(BigInt.zero),
    derEncodeInteger(n),
    derEncodeInteger(e),
    derEncodeInteger(d),
    derEncodeInteger(primeP),
    derEncodeInteger(primeQ),
    derEncodeInteger(dP),
    derEncodeInteger(dQ),
    derEncodeInteger(qInv),
  ]);
  // OID 1.2.840.113549.1.1.1 (rsaEncryption) + NULL
  final oidRsa = derEncodeTag(0x06, const [
    0x2a,
    0x86,
    0x48,
    0x86,
    0xf7,
    0x0d,
    0x01,
    0x01,
    0x01,
  ]);
  final algId = derEncodeSequence([oidRsa, derEncodeTag(0x05, const [])]);
  final pkcs8 = derEncodeSequence([
    derEncodeInteger(BigInt.zero),
    algId,
    derEncodeTag(0x04, pkcs1),
  ]);
  final pem =
      '-----BEGIN PRIVATE KEY-----\n'
      '${base64.encode(pkcs8)}\n'
      '-----END PRIVATE KEY-----\n';
  return (pem: pem, modulus: n, publicExponent: e);
}

Future<Uint8List> _drainRequest(ShipHttpRequest request) async {
  if (request.bodyBytes case final bytes?) {
    return bytes;
  }
  if (request.bodyStream case final stream?) {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }
  return Uint8List(0);
}

ShipHttpResponse _jsonResponse(
  int statusCode,
  Map<String, Object?> body, {
  Map<String, String> headers = const {},
}) => ShipHttpResponse(
  statusCode: statusCode,
  headers: {'content-type': 'application/json', ...headers},
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

void _writeFakeAab(File file, {int extraPayloadBytes = 128}) {
  writeZipFile(file, [
    ZipEntry(
      name: 'base/manifest/AndroidManifest.xml',
      bytes: Uint8List.fromList(
        utf8.encode('<manifest package="com.example"/>'),
      ),
    ),
    ZipEntry(
      name: 'base/dex/classes.dex',
      bytes: Uint8List.fromList(
        List<int>.generate(extraPayloadBytes, (i) => i & 0xff),
      ),
    ),
  ]);
}

void main() {
  final rsaKey = _makeTestRsaKey();
  late Directory root;
  late List<String> logs;
  late PlayContract contract;

  setUp(() {
    contract = PlayContract.load();
    root = Directory.systemTemp.createTempSync('xtask_google_play_test_');
    logs = [];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    List<String> args = const [],
    Map<String, String> env = const {},
    bool Function()? isInterrupted,
  }) => testContext(
    root: root.path,
    args: args,
    env: env,
    logs: logs,
    isInterrupted: isInterrupted,
  );

  String makeServiceAccountJson({
    String clientEmail = 'release-bot@my-app.iam.gserviceaccount.com',
    String? privateKey,
    String? privateKeyId = 'key-id-123',
    String? tokenUri = 'https://oauth2.googleapis.com/token',
  }) => jsonEncode({
    'type': 'service_account',
    'client_email': clientEmail,
    'private_key': privateKey ?? rsaKey.pem,
    'private_key_id': ?privateKeyId,
    'token_uri': ?tokenUri,
  });

  group('GooglePlayClient authentication', () {
    test('mints verifiable RS256 JWT, exchanges OAuth2 token, caches, '
        'refreshes near expiry, and emits CI mask', () async {
      var clock = DateTime.utc(2026, 12, 3, 10);
      var tokenExchangeCount = 0;
      String? capturedAssertion;

      final client = GooglePlayClient(
        now: () => clock,
        sleep: (_) async {},
        transport: contract.wrap((request) async {
          expect(request.method, 'POST');
          expect(request.uri.toString(), 'https://oauth2.googleapis.com/token');
          expect(
            request.headers['Content-Type'],
            'application/x-www-form-urlencoded',
          );
          final bodyText = utf8.decode(await _drainRequest(request));
          final form = Uri.splitQueryString(bodyText);
          expect(form['grant_type'], googleJwtBearerGrantType);
          capturedAssertion = form['assertion'];
          tokenExchangeCount++;
          return _jsonResponse(200, {
            'access_token': 'ya29.token-$tokenExchangeCount',
            'expires_in': 3600,
            'token_type': 'Bearer',
          });
        }),
      );

      final ctx = makeContext(env: const {'GITHUB_ACTIONS': 'true'});
      final auth = ServiceAccountPlayAuth(
        InlineSecret(makeServiceAccountJson()),
      );

      final t1 = await client.resolveAccessToken(
        ctx,
        auth,
        host: ShipHost.fake(isLinux: true),
      );
      expect(t1, 'ya29.token-1');
      expect(tokenExchangeCount, 1);
      expect(logs, contains('::add-mask::ya29.token-1'));

      // Verify minted RS256 JWT header, claims, and cryptographic signature!
      final parts = capturedAssertion!.split('.');
      expect(parts, hasLength(3));
      final header =
          jsonDecode(utf8.decode(base64UrlDecode(parts[0])))
              as Map<String, Object?>;
      final payload =
          jsonDecode(utf8.decode(base64UrlDecode(parts[1])))
              as Map<String, Object?>;
      expect(header, {'alg': 'RS256', 'typ': 'JWT', 'kid': 'key-id-123'});
      final expectedIat = clock.millisecondsSinceEpoch ~/ 1000;
      expect(payload, {
        'iss': 'release-bot@my-app.iam.gserviceaccount.com',
        'scope': googlePlayPublisherScope,
        'aud': 'https://oauth2.googleapis.com/token',
        'iat': expectedIat,
        'exp': expectedIat + 3600,
      });
      expect(
        rs256Verify(
          modulus: rsaKey.modulus,
          publicExponent: rsaKey.publicExponent,
          message: Uint8List.fromList(utf8.encode('${parts[0]}.${parts[1]}')),
          signature: base64UrlDecode(parts[2]),
        ),
        isTrue,
      );

      // Cached hit within TTL.
      clock = clock.add(const Duration(minutes: 30));
      final t2 = await client.resolveAccessToken(
        ctx,
        auth,
        host: ShipHost.fake(isLinux: true),
      );
      expect(t2, 'ya29.token-1');
      expect(tokenExchangeCount, 1);

      // Refreshes when fewer than 60s remain.
      clock = clock.add(const Duration(minutes: 29, seconds: 10));
      final t3 = await client.resolveAccessToken(
        ctx,
        auth,
        host: ShipHost.fake(isLinux: true),
      );
      expect(t3, 'ya29.token-2');
      expect(tokenExchangeCount, 2);

      // Refreshes if clock moves backward.
      clock = clock.subtract(const Duration(minutes: 5));
      final t4 = await client.resolveAccessToken(
        ctx,
        auth,
        host: ShipHost.fake(isLinux: true),
      );
      expect(t4, 'ya29.token-3');
      expect(tokenExchangeCount, 3);
    });

    // GitHub masks the secret as it is stored, a JSON whose key holds `\n`
    // escapes, so it knows none of the lines of the decoded PEM.
    test('masks every line of the service account private key, wherever the '
        'key is read', () async {
      final client = GooglePlayClient(
        sleep: (_) async {},
        transport: (request) async =>
            request.uri.host == 'oauth2.googleapis.com'
            ? _jsonResponse(200, {
                'access_token': 'ya29.token',
                'expires_in': 3600,
              })
            : _jsonResponse(401, const {}),
      );
      final ctx = makeContext(env: const {'GITHUB_ACTIONS': 'true'});
      final auth = ServiceAccountPlayAuth(
        InlineSecret(makeServiceAccountJson()),
      );
      final keyLines = const LineSplitter()
          .convert(rsaKey.pem)
          .where((line) => line.isNotEmpty)
          .toList();

      void expectOnlyMasked() {
        for (final line in keyLines) {
          expect(logs.where((log) => log.contains(line)).toSet(), {
            '::add-mask::$line',
          });
        }
        logs.clear();
      }

      await client.resolveAccessToken(
        ctx,
        auth,
        host: ShipHost.fake(isLinux: true),
      );
      expectOnlyMasked();

      final aab = File(p.join(root.path, 'masked.aab'));
      _writeFakeAab(aab);
      await expectLater(
        client.upload(
          ctx,
          target: GooglePlayTarget(
            packageName: 'com.example.app',
            auth: auth,
          ),
          bundlePath: aab.path,
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(isA<ShipException>()),
      );
      expectOnlyMasked();
    });

    test('supports injectable signerFactory and OIDC OAuthTokenPlayAuth '
        'without static JSON keys', () async {
      final fakeSigner = FakeJwtSigner(algorithm: 'RS256');
      var httpCalls = 0;

      final client = GooglePlayClient(
        signerFactory: (_) => fakeSigner,
        transport: contract.wrap((request) async {
          httpCalls++;
          return _jsonResponse(200, {
            'access_token': 'ya29.from-fake-signer',
            'expires_in': 3600,
          });
        }),
      );

      final ctx = makeContext(
        env: const {
          'GITHUB_ACTIONS': 'true',
          'GOOGLE_PLAY_ACCESS_TOKEN': 'ya29.oidc-federated-token',
        },
      );

      // OIDC auth does zero HTTP calls and masks token.
      final oidcToken = await client.resolveAccessToken(
        ctx,
        const OAuthTokenPlayAuth.env(),
        host: ShipHost.fake(isLinux: true),
      );
      expect(oidcToken, 'ya29.oidc-federated-token');
      expect(httpCalls, 0);
      expect(logs, contains('::add-mask::ya29.oidc-federated-token'));

      // Injectable signerFactory used for service account auth.
      final saToken = await client.resolveAccessToken(
        ctx,
        ServiceAccountPlayAuth(
          InlineSecret(makeServiceAccountJson(privateKey: 'IGNORED-BY-FAKE')),
        ),
        host: ShipHost.fake(isLinux: true),
      );
      expect(saToken, 'ya29.from-fake-signer');
      expect(fakeSigner.signCount, 1);
      expect(httpCalls, 1);
    });

    test(
      'rejects invalid service account JSON, untrusted, non-HTTPS, userinfo, '
      'or fragment token_uri, and malformed OAuth2 access_token',
      () async {
        var httpCalls = 0;
        final client = GooglePlayClient(
          transport: contract.wrap((_) async {
            httpCalls++;
            return _jsonResponse(200, {});
          }),
        );
        final ctx = makeContext();

        await expectLater(
          client.resolveAccessToken(
            ctx,
            ServiceAccountPlayAuth(
              InlineSecret(
                makeServiceAccountJson(
                  tokenUri: 'http://oauth2.googleapis.com/token',
                ),
              ),
            ),
          ),
          throwsA(
            isA<SecretException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having((e) => e.message, 'https', contains('HTTPS')),
          ),
        );

        // SSRF: untrusted host, userinfo, and fragment all rejected pre-flight!
        for (final badTokenUri in [
          'https://attacker.example/token',
          'https://user:pass@oauth2.googleapis.com/token',
          'https://oauth2.googleapis.com/token#frag',
        ]) {
          await expectLater(
            client.resolveAccessToken(
              ctx,
              ServiceAccountPlayAuth(
                InlineSecret(makeServiceAccountJson(tokenUri: badTokenUri)),
              ),
            ),
            throwsA(
              isA<SecretException>().having(
                (e) => e.exitCode,
                'exitCode',
                ExitCode.invalidFile,
              ),
            ),
            reason: 'should reject token_uri `$badTokenUri`',
          );
        }
        expect(httpCalls, 0);

        await expectLater(
          client.resolveAccessToken(
            ctx,
            const ServiceAccountPlayAuth(InlineSecret('not-json-secret-value')),
          ),
          throwsA(
            isA<SecretException>().having(
              (e) => e.message,
              'no leak',
              isNot(contains('not-json-secret-value')),
            ),
          ),
        );

        // Malformed OAuth2 access_token (CRLF / whitespace / NUL) rejected.
        for (final badToken in [
          'ya29.evil\r\nX-Injected: 1',
          'ya29.evil\nline',
          'ya29.has space',
          'ya29.has\x00nul',
        ]) {
          final badTokenClient = GooglePlayClient(
            signerFactory: (_) => FakeJwtSigner(algorithm: 'RS256'),
            // The token is malformed on purpose: Google never sends one.
            transport: contract.wrap(
              (_) async => _jsonResponse(200, {
                'access_token': badToken,
                'expires_in': 3600,
              }),
              lenientResponses: true,
            ),
          );
          await expectLater(
            badTokenClient.resolveAccessToken(
              ctx,
              ServiceAccountPlayAuth(InlineSecret(makeServiceAccountJson())),
            ),
            throwsA(
              isA<ShipHttpException>().having(
                (e) => e.message,
                'no token leak',
                isNot(contains('ya29.')),
              ),
            ),
            reason:
                'should reject malformed access_token ${jsonEncode(badToken)}',
          );
        }
      },
    );
  });

  group('GooglePlayClient transactional upload flow', () {
    test('executes full resumable streaming upload, mapping + native symbols '
        'uploads, track update, validate, and commit', () async {
      final aabFile = File(p.join(root.path, 'app-release.aab'));
      _writeFakeAab(aabFile, extraPayloadBytes: 4096);
      final expectedAabBytes = aabFile.readAsBytesSync();

      final mappingFile = File(p.join(root.path, 'mapping.txt'))
        ..writeAsStringSync('com.example.A -> a.a:\n');

      final symbolsFile = File(p.join(root.path, 'native-symbols.zip'));
      writeZipFile(symbolsFile, [
        ZipEntry(
          name: 'arm64-v8a/libapp.so',
          bytes: Uint8List.fromList([0x7f, 0x45, 0x4c, 0x46]),
        ),
      ]);
      final expectedSymbolsBytes = symbolsFile.readAsBytesSync();

      final steps = <String>[];
      Map<String, Object?>? trackBody;
      Uri? commitUri;
      var bundleUploadAttempts = 0;

      final client = GooglePlayClient(
        allowedTokenHosts: const {'oauth2.example'},
        sleep: (_) async {},
        transport: contract.wrap((request) async {
          final path = request.uri.path;

          if (request.method == 'POST' && path == '/token') {
            steps.add('oauth');
            return _jsonResponse(200, {
              'access_token': 'ya29.sa-access-token',
              'expires_in': 3600,
            });
          }

          if (request.method == 'POST' &&
              path ==
                  '/androidpublisher/v3/applications/com.example.app/edits') {
            steps.add('open-edit');
            expect(
              request.headers['Authorization'],
              'Bearer ya29.sa-access-token',
            );
            return _jsonResponse(200, {'id': 'edit-42'});
          }

          if (request.method == 'POST' &&
              path ==
                  '/upload/androidpublisher/v3/applications/com.example.app/'
                      'edits/edit-42/bundles') {
            steps.add('initiate-resumable');
            expect(request.uri.queryParameters['uploadType'], 'resumable');
            expect(
              request.headers['X-Upload-Content-Type'],
              'application/octet-stream',
            );
            expect(
              request.headers['X-Upload-Content-Length'],
              '${expectedAabBytes.length}',
            );
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location':
                    'https://androidpublisher.googleapis.com/upload/session'
                    '?upload_id=secret-upload-session-1',
              },
            );
          }

          if (request.method == 'PUT' && path == '/upload/session') {
            bundleUploadAttempts++;
            // Assert streaming (never buffered into bodyBytes!).
            expect(request.bodyBytes, isNull);
            expect(request.bodyStream, isNotNull);
            expect(request.contentLength, expectedAabBytes.length);
            expect(
              request.headers['Content-Type'],
              'application/octet-stream',
            );
            expect(
              request.headers['Authorization'],
              'Bearer ya29.sa-access-token',
            );
            final streamed = await _drainRequest(request);
            expect(streamed, expectedAabBytes);
            // Simulate transient 503 on first attempt to verify stream retry!
            if (bundleUploadAttempts == 1) {
              steps.add('stream-aab-503');
              return _jsonResponse(503, {
                'error': {'message': 'temporary overload'},
              });
            }
            steps.add('stream-aab-ok');
            return _jsonResponse(200, {'versionCode': 42});
          }

          if (request.method == 'POST' &&
              path.endsWith('/apks/42/deobfuscationFiles/proguard')) {
            steps.add('initiate-proguard');
            expect(request.uri.queryParameters['uploadType'], 'resumable');
            expect(
              request.headers['X-Upload-Content-Type'],
              'application/octet-stream',
            );
            expect(
              request.headers['X-Upload-Content-Length'],
              '${mappingFile.lengthSync()}',
            );
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location':
                    'https://androidpublisher.googleapis.com/upload/proguard'
                    '?upload_id=proguard-session',
              },
            );
          }

          if (request.method == 'PUT' && path == '/upload/proguard') {
            steps.add('upload-proguard');
            expect(request.bodyBytes, isNull);
            expect(request.bodyStream, isNotNull);
            expect(
              utf8.decode(await _drainRequest(request)),
              'com.example.A -> a.a:\n',
            );
            return _jsonResponse(200, {});
          }

          if (request.method == 'POST' &&
              path.endsWith('/apks/42/deobfuscationFiles/nativeCode')) {
            steps.add('initiate-native');
            expect(request.uri.queryParameters['uploadType'], 'resumable');
            expect(
              request.headers['X-Upload-Content-Type'],
              'application/octet-stream',
            );
            expect(
              request.headers['X-Upload-Content-Length'],
              '${expectedSymbolsBytes.length}',
            );
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location':
                    'https://androidpublisher.googleapis.com/upload/native'
                    '?upload_id=native-session',
              },
            );
          }

          if (request.method == 'PUT' && path == '/upload/native') {
            steps.add('upload-native');
            expect(request.bodyBytes, isNull);
            expect(request.bodyStream, isNotNull);
            expect(await _drainRequest(request), expectedSymbolsBytes);
            return _jsonResponse(200, {});
          }

          if (request.method == 'PUT' &&
              path ==
                  '/androidpublisher/v3/applications/com.example.app/'
                      'edits/edit-42/tracks/production') {
            steps.add('update-track');
            trackBody =
                jsonDecode(utf8.decode(await _drainRequest(request)))
                    as Map<String, Object?>;
            return _jsonResponse(200, trackBody!);
          }

          if (request.method == 'POST' &&
              path.endsWith('/edits/edit-42:validate')) {
            steps.add('validate');
            expect(request.resolvedContentLength, 0);
            return _jsonResponse(200, {'id': 'edit-42'});
          }

          if (request.method == 'POST' &&
              path.endsWith('/edits/edit-42:commit')) {
            steps.add('commit');
            commitUri = request.uri;
            expect(request.resolvedContentLength, 0);
            return _jsonResponse(200, {'id': 'edit-42'});
          }

          fail('unexpected HTTP ${request.method} ${request.uri}');
        }),
      );

      final target = GooglePlayTarget(
        packageName: 'com.example.app',
        auth: ServiceAccountPlayAuth(
          InlineSecret(
            makeServiceAccountJson(tokenUri: 'https://oauth2.example/token'),
          ),
        ),
        track: PlayTrack.production,
        status: PlayReleaseStatus.inProgress,
        userFraction: 0.2,
        inAppUpdatePriority: 4,
        releaseName: '2.0.0 (42)',
        releaseNotes: const InlineReleaseNotes({
          'fr-FR': 'Corrections de bugs',
          'en-US': 'Bug fixes and speedups',
        }),
        mappingFile: mappingFile.path,
        nativeDebugSymbols: symbolsFile.path,
        changesNotSentForReview: true,
      );

      final result = await client.upload(
        makeContext(),
        target: target,
        bundlePath: aabFile.path,
      );

      expect(steps, [
        'oauth',
        'open-edit',
        'initiate-resumable',
        'stream-aab-503',
        'stream-aab-ok',
        'initiate-proguard',
        'upload-proguard',
        'initiate-native',
        'upload-native',
        'update-track',
        'validate',
        'commit',
      ]);
      expect(commitUri?.queryParameters['changesNotSentForReview'], 'true');
      expect(trackBody, {
        'track': 'production',
        'releases': [
          {
            'versionCodes': ['42'],
            'status': 'inProgress',
            'userFraction': 0.2,
            'inAppUpdatePriority': 4,
            'name': '2.0.0 (42)',
            'releaseNotes': [
              {'language': 'en-US', 'text': 'Bug fixes and speedups'},
              {'language': 'fr-FR', 'text': 'Corrections de bugs'},
            ],
          },
        ],
      });
      expect(result.packageName, 'com.example.app');
      expect(result.editId, 'edit-42');
      expect(result.versionCode, 42);
      expect(result.track, PlayTrack.production);
      expect(result.status, PlayReleaseStatus.inProgress);
      expect(result.validatedOnly, isFalse);
      expect(result.uploadedMappingFile, isTrue);
      expect(result.uploadedNativeDebugSymbols, isTrue);
    });

    test(
      'blocks untrusted Location hosts (SSRF/exfil), allows *.googleapis.com '
      'and opted-in allowedUploadHosts without leaking Authorization, and '
      'rejects non-HTTPS/userinfo/fragment Location URIs with edit cleanup',
      () async {
        final aabFile = File(p.join(root.path, 'app.aab'));
        _writeFakeAab(aabFile);

        // 1. Untrusted third-party HTTPS Location rejected + edit deleted!
        for (final badLocation in [
          'https://storage.foreign.example/upload/123',
          'https://evilgoogleapis.com/upload/123',
          'http://androidpublisher.googleapis.com/upload/1',
          'https://user:pass@androidpublisher.googleapis.com/upload/1',
          'https://androidpublisher.googleapis.com/upload/1#frag',
        ]) {
          var deletedEdit = false;
          var putAttempted = false;
          final client = GooglePlayClient(
            transport: contract.wrap((request) async {
              if (request.method == 'POST' &&
                  request.uri.path.endsWith('/edits')) {
                return _jsonResponse(200, {'id': 'edit-bad-loc'});
              }
              if (request.method == 'POST' &&
                  request.uri.path.endsWith('/bundles')) {
                return ShipHttpResponse(
                  statusCode: 200,
                  headers: {'location': badLocation},
                );
              }
              if (request.method == 'PUT') {
                putAttempted = true;
                return _jsonResponse(200, {'versionCode': 1});
              }
              if (request.method == 'DELETE' &&
                  request.uri.path.endsWith('/edits/edit-bad-loc')) {
                deletedEdit = true;
                return ShipHttpResponse(statusCode: 204);
              }
              fail('unexpected ${request.method} ${request.uri}');
            }),
          );

          await expectLater(
            client.upload(
              makeContext(),
              target: const GooglePlayTarget(
                packageName: 'com.example.app',
                auth: OAuthTokenPlayAuth(InlineSecret('ya29.secret-oidc')),
              ),
              bundlePath: aabFile.path,
            ),
            throwsA(isA<ShipHttpException>()),
            reason: 'should reject Location `$badLocation`',
          );
          expect(putAttempted, isFalse);
          expect(deletedEdit, isTrue);
        }

        // 2. Trusted *.googleapis.com cross-origin host succeeds WITHOUT
        //    leaking Authorization header.
        String? googleCrossOriginAuth;
        final googleUploadClient = GooglePlayClient(
          transport: contract.wrap((request) async {
            if (request.method == 'POST' &&
                request.uri.path.endsWith('/edits')) {
              return _jsonResponse(200, {'id': 'edit-g'});
            }
            if (request.method == 'POST' &&
                request.uri.path.endsWith('/bundles')) {
              return ShipHttpResponse(
                statusCode: 200,
                headers: const {
                  'location': 'https://upload.googleapis.com/upload/123',
                },
              );
            }
            if (request.method == 'PUT' &&
                request.uri.host == 'upload.googleapis.com') {
              googleCrossOriginAuth = request.headers['Authorization'];
              await _drainRequest(request);
              return _jsonResponse(200, {'versionCode': 8});
            }
            if (request.method == 'PUT' &&
                request.uri.path.contains('/tracks/')) {
              return _jsonResponse(200, {});
            }
            if (request.method == 'POST' &&
                (request.uri.path.endsWith(':validate') ||
                    request.uri.path.endsWith(':commit'))) {
              return _jsonResponse(200, {'id': 'edit-g'});
            }
            fail('unexpected ${request.method} ${request.uri}');
          }),
        );
        final googleRes = await googleUploadClient.upload(
          makeContext(),
          target: const GooglePlayTarget(
            packageName: 'com.example.app',
            auth: OAuthTokenPlayAuth(InlineSecret('ya29.secret-oidc')),
          ),
          bundlePath: aabFile.path,
        );
        expect(googleRes.versionCode, 8);
        expect(googleCrossOriginAuth, isNull);

        // 3. Opted-in allowedUploadHosts succeeds WITHOUT leaking
        //    Authorization header.
        String? optedInAuthHeader;
        final optedInClient = GooglePlayClient(
          allowedUploadHosts: const {'storage.foreign.example'},
          transport: contract.wrap((request) async {
            if (request.method == 'POST' &&
                request.uri.path.endsWith('/edits')) {
              return _jsonResponse(200, {'id': 'edit-f'});
            }
            if (request.method == 'POST' &&
                request.uri.path.endsWith('/bundles')) {
              return ShipHttpResponse(
                statusCode: 200,
                headers: const {
                  'location': 'https://storage.foreign.example/upload/123',
                },
              );
            }
            if (request.method == 'PUT' &&
                request.uri.host == 'storage.foreign.example') {
              optedInAuthHeader = request.headers['Authorization'];
              await _drainRequest(request);
              return _jsonResponse(200, {'versionCode': 9});
            }
            if (request.method == 'PUT' &&
                request.uri.path.contains('/tracks/')) {
              return _jsonResponse(200, {});
            }
            if (request.method == 'POST' &&
                (request.uri.path.endsWith(':validate') ||
                    request.uri.path.endsWith(':commit'))) {
              return _jsonResponse(200, {'id': 'edit-f'});
            }
            fail('unexpected ${request.method} ${request.uri}');
          }),
        );

        final res = await optedInClient.upload(
          makeContext(),
          target: const GooglePlayTarget(
            packageName: 'com.example.app',
            auth: OAuthTokenPlayAuth(InlineSecret('ya29.secret-oidc')),
          ),
          bundlePath: aabFile.path,
        );
        expect(res.versionCode, 9);
        expect(optedInAuthHeader, isNull);
      },
    );

    test('refreshes expiring service-account token mid-upload and supports '
        'form-factor tracks with `:` without double-encoding', () async {
      final aabFile = File(p.join(root.path, 'big.aab'));
      _writeFakeAab(aabFile);
      final mappingFile = File(p.join(root.path, 'mapping.txt'))
        ..writeAsStringSync('A -> a\n');

      var clock = DateTime.utc(2026, 12, 3, 12);
      var tokenCount = 0;
      final authHeadersByStep = <String, String?>{};
      Uri? capturedTrackUri;

      final client = GooglePlayClient(
        now: () => clock,
        signerFactory: (_) => FakeJwtSigner(algorithm: 'RS256'),
        transport: contract.wrap((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' && path == '/token') {
            tokenCount++;
            return _jsonResponse(200, {
              'access_token': 'ya29.token-$tokenCount',
              'expires_in': 3600,
            });
          }
          if (request.method == 'POST' && path.endsWith('/edits')) {
            authHeadersByStep['edits'] = request.headers['Authorization'];
            return _jsonResponse(200, {'id': 'edit-refresh'});
          }
          if (request.method == 'POST' && path.endsWith('/bundles')) {
            authHeadersByStep['bundle-init'] = request.headers['Authorization'];
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location': 'https://androidpublisher.googleapis.com/up/aab',
              },
            );
          }
          if (request.method == 'PUT' && path == '/up/aab') {
            authHeadersByStep['bundle-put'] = request.headers['Authorization'];
            await _drainRequest(request);
            // Simulate a 59m 10s upload pushing token-1 into refresh leeway!
            clock = clock.add(const Duration(minutes: 59, seconds: 10));
            return _jsonResponse(200, {'versionCode': 55});
          }
          if (request.method == 'POST' &&
              path.endsWith('/apks/55/deobfuscationFiles/proguard')) {
            authHeadersByStep['map-init'] = request.headers['Authorization'];
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location': 'https://androidpublisher.googleapis.com/up/map',
              },
            );
          }
          if (request.method == 'PUT' && path == '/up/map') {
            authHeadersByStep['map-put'] = request.headers['Authorization'];
            await _drainRequest(request);
            return _jsonResponse(200, {});
          }
          if (request.method == 'PUT' && path.contains('/tracks/')) {
            capturedTrackUri = request.uri;
            authHeadersByStep['track'] = request.headers['Authorization'];
            return _jsonResponse(200, {});
          }
          if (request.method == 'POST' && path.endsWith(':validate')) {
            authHeadersByStep['validate'] = request.headers['Authorization'];
            return _jsonResponse(200, {});
          }
          if (request.method == 'POST' && path.endsWith(':commit')) {
            authHeadersByStep['commit'] = request.headers['Authorization'];
            return _jsonResponse(200, {'id': 'edit-refresh'});
          }
          fail('unexpected ${request.method} ${request.uri}');
        }),
      );

      final res = await client.upload(
        makeContext(),
        target: GooglePlayTarget(
          packageName: 'com.example.wear',
          auth: ServiceAccountPlayAuth(InlineSecret(makeServiceAccountJson())),
          track: const PlayTrack.custom('wear:production'),
          mappingFile: mappingFile.path,
        ),
        bundlePath: aabFile.path,
      );

      expect(res.track, const PlayTrack.custom('wear:production'));
      expect(tokenCount, 2);
      expect(authHeadersByStep['edits'], 'Bearer ya29.token-1');
      expect(authHeadersByStep['bundle-init'], 'Bearer ya29.token-1');
      expect(authHeadersByStep['bundle-put'], 'Bearer ya29.token-1');
      expect(authHeadersByStep['map-init'], 'Bearer ya29.token-2');
      expect(authHeadersByStep['map-put'], 'Bearer ya29.token-2');
      expect(authHeadersByStep['track'], 'Bearer ya29.token-2');
      expect(authHeadersByStep['validate'], 'Bearer ya29.token-2');
      expect(authHeadersByStep['commit'], 'Bearer ya29.token-2');
      expect(capturedTrackUri?.path, endsWith('/tracks/wear:production'));
      expect(capturedTrackUri.toString(), isNot(contains('%253A')));

      // Best-effort edit DELETE on failure also refreshes an expiring token.
      String? deleteAuthHeader;
      final failAfterUploadClient = GooglePlayClient(
        now: () => clock,
        signerFactory: (_) => FakeJwtSigner(algorithm: 'RS256'),
        transport: contract.wrap((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' && path == '/token') {
            tokenCount++;
            return _jsonResponse(200, {
              'access_token': 'ya29.token-$tokenCount',
              'expires_in': 3600,
            });
          }
          if (request.method == 'POST' && path.endsWith('/edits')) {
            return _jsonResponse(200, {'id': 'edit-cleanup-refresh'});
          }
          if (request.method == 'POST' && path.endsWith('/bundles')) {
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location': 'https://androidpublisher.googleapis.com/up/fail2',
              },
            );
          }
          if (request.method == 'PUT' && path == '/up/fail2') {
            await _drainRequest(request);
            clock = clock.add(const Duration(minutes: 59, seconds: 10));
            return _jsonResponse(403, {
              'error': {'message': 'upload rejected'},
            });
          }
          if (request.method == 'DELETE' &&
              path.endsWith('/edits/edit-cleanup-refresh')) {
            deleteAuthHeader = request.headers['Authorization'];
            return ShipHttpResponse(statusCode: 204);
          }
          fail('unexpected ${request.method} ${request.uri}');
        }),
      );
      await expectLater(
        failAfterUploadClient.upload(
          makeContext(),
          target: GooglePlayTarget(
            packageName: 'com.example.wear',
            auth: ServiceAccountPlayAuth(
              InlineSecret(makeServiceAccountJson()),
            ),
          ),
          bundlePath: aabFile.path,
        ),
        throwsA(isA<ShipHttpException>()),
      );
      expect(deleteAuthHeader, 'Bearer ya29.token-4');
    });

    test(
      'preserves benign query words like `true` and `resumable` in Play '
      'error messages while redacting bearer token and sensitive query keys',
      () async {
        final aabFile = File(p.join(root.path, 'app.aab'));
        _writeFakeAab(aabFile);
        const token = 'ya29.super-secret-token-xyz';

        // Case A: :commit?changesNotSentForReview=true failure keeps `true`.
        final commitErrClient = GooglePlayClient(
          transport: contract.wrap((request) async {
            final path = request.uri.path;
            if (request.method == 'POST' && path.endsWith('/edits')) {
              return _jsonResponse(200, {'id': 'edit-redact'});
            }
            if (request.method == 'POST' && path.endsWith('/bundles')) {
              return ShipHttpResponse(
                statusCode: 200,
                headers: const {
                  'location': 'https://androidpublisher.googleapis.com/up/r',
                },
              );
            }
            if (request.method == 'PUT' && path == '/up/r') {
              await _drainRequest(request);
              return _jsonResponse(200, {'versionCode': 12});
            }
            if (request.method == 'PUT' && path.contains('/tracks/')) {
              return _jsonResponse(200, {});
            }
            if (request.method == 'POST' && path.endsWith(':validate')) {
              return _jsonResponse(200, {});
            }
            if (request.method == 'POST' && path.endsWith(':commit')) {
              return _jsonResponse(400, {
                'error': {
                  'message':
                      'changesNotSentForReview=true must be true when '
                      'submitting (echo $token)',
                },
              });
            }
            if (request.method == 'DELETE') {
              return ShipHttpResponse(statusCode: 204);
            }
            fail('unexpected ${request.method} $path');
          }),
        );

        await expectLater(
          commitErrClient.upload(
            makeContext(),
            target: const GooglePlayTarget(
              packageName: 'com.example.app',
              auth: OAuthTokenPlayAuth(InlineSecret(token)),
              changesNotSentForReview: true,
            ),
            bundlePath: aabFile.path,
          ),
          throwsA(
            isA<ShipHttpException>()
                .having(
                  (e) => e.message,
                  'keeps true intact',
                  contains('changesNotSentForReview=true must be true'),
                )
                .having(
                  (e) => e.message,
                  'redacts token',
                  isNot(contains(token)),
                ),
          ),
        );

        // Case B: sensitive query params (`upload_id`, `sig`) ARE redacted
        // while `resumable` is preserved.
        final uploadErrClient = GooglePlayClient(
          transport: contract.wrap((request) async {
            final path = request.uri.path;
            if (request.method == 'POST' && path.endsWith('/edits')) {
              return _jsonResponse(200, {'id': 'edit-up-err'});
            }
            if (request.method == 'POST' && path.endsWith('/bundles')) {
              return ShipHttpResponse(
                statusCode: 200,
                headers: const {
                  'location':
                      'https://androidpublisher.googleapis.com/up/fail'
                      '?uploadType=resumable&upload_id=secret-upload-99'
                      '&sig=secret-sig-val',
                },
              );
            }
            if (request.method == 'PUT' && path == '/up/fail') {
              await _drainRequest(request);
              return _jsonResponse(400, {
                'error': {
                  'message':
                      'resumable session secret-upload-99 failed sig '
                      'secret-sig-val',
                },
              });
            }
            if (request.method == 'DELETE') {
              return ShipHttpResponse(statusCode: 204);
            }
            fail('unexpected ${request.method} $path');
          }),
        );

        await expectLater(
          uploadErrClient.upload(
            makeContext(),
            target: const GooglePlayTarget(
              packageName: 'com.example.app',
              auth: OAuthTokenPlayAuth(InlineSecret(token)),
            ),
            bundlePath: aabFile.path,
          ),
          throwsA(
            isA<ShipHttpException>()
                .having(
                  (e) => e.message,
                  'keeps resumable',
                  contains('resumable'),
                )
                .having(
                  (e) => e.message,
                  'redacts upload_id',
                  isNot(contains('secret-upload-99')),
                )
                .having(
                  (e) => e.message,
                  'redacts sig',
                  isNot(contains('secret-sig-val')),
                ),
          ),
        );
      },
    );

    test('validateOnly calls :validate and DELETE, never :commit, and skips '
        'onCommitted', () async {
      final aabFile = File(p.join(root.path, 'app.aab'));
      _writeFakeAab(aabFile);
      final steps = <String>[];
      var onCommittedCalled = false;

      final client = GooglePlayClient(
        transport: contract.wrap((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' && path.endsWith('/edits')) {
            steps.add('open');
            return _jsonResponse(200, {'id': 'edit-val'});
          }
          if (request.method == 'POST' && path.endsWith('/bundles')) {
            steps.add('init');
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location': 'https://androidpublisher.googleapis.com/up/val',
              },
            );
          }
          if (request.method == 'PUT' && path == '/up/val') {
            steps.add('put');
            await _drainRequest(request);
            return _jsonResponse(200, {'versionCode': 77});
          }
          if (request.method == 'PUT' && path.contains('/tracks/')) {
            steps.add('track');
            return _jsonResponse(200, {});
          }
          if (request.method == 'POST' && path.endsWith(':validate')) {
            steps.add('validate');
            return _jsonResponse(200, {});
          }
          if (request.method == 'DELETE' && path.endsWith('/edits/edit-val')) {
            steps.add('delete');
            return ShipHttpResponse(statusCode: 204);
          }
          fail('unexpected ${request.method} $path');
        }),
      );

      final result = await uploadToGooglePlay(
        makeContext(),
        target: const GooglePlayTarget(
          packageName: 'com.example.app',
          auth: OAuthTokenPlayAuth(InlineSecret('ya29.oidc')),
          validateOnly: true,
        ),
        bundlePath: aabFile.path,
        client: client,
        onCommitted: (_) async {
          onCommittedCalled = true;
        },
      );

      expect(steps, ['open', 'init', 'put', 'track', 'validate', 'delete']);
      expect(result.validatedOnly, isTrue);
      expect(result.versionCode, 77);
      expect(onCommittedCalled, isFalse);
    });

    test('pre-flight validation fails BEFORE opening edit on bad release '
        'notes (>500 chars), invalid options, or bad .aab', () async {
      final aabFile = File(p.join(root.path, 'app.aab'));
      _writeFakeAab(aabFile);
      var httpCalls = 0;

      final client = GooglePlayClient(
        transport: contract.wrap((_) async {
          httpCalls++;
          return _jsonResponse(200, {});
        }),
      );

      // Release notes > 500 chars.
      await expectLater(
        client.upload(
          makeContext(),
          target: GooglePlayTarget(
            packageName: 'com.example.app',
            auth: const OAuthTokenPlayAuth(InlineSecret('tok')),
            releaseNotes: InlineReleaseNotes({'en-US': 'x' * 501}),
          ),
          bundlePath: aabFile.path,
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'limit', contains('500')),
        ),
      );

      // .apk rejected for Google Play bundle upload.
      final apkFile = File(p.join(root.path, 'app.apk'))
        ..writeAsBytesSync([1, 2, 3]);
      await expectLater(
        client.upload(
          makeContext(),
          target: const GooglePlayTarget(
            packageName: 'com.example.app',
            auth: OAuthTokenPlayAuth(InlineSecret('tok')),
          ),
          bundlePath: apkFile.path,
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Missing mapping file rejected before edit.
      await expectLater(
        client.upload(
          makeContext(),
          target: const GooglePlayTarget(
            packageName: 'com.example.app',
            auth: OAuthTokenPlayAuth(InlineSecret('tok')),
            mappingFile: 'does-not-exist-mapping.txt',
          ),
          bundlePath: aabFile.path,
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      expect(httpCalls, 0);
    });

    test('deletes uncommitted edit on pre-commit failure and surfaces '
        'actionable Play Console diagnostics without leaking token', () async {
      final aabFile = File(p.join(root.path, 'app.aab'));
      _writeFakeAab(aabFile);
      const bearerToken = 'ya29.super-secret-bearer-token';

      // Case 1: Draft app rejecting completed status during track update.
      var deleteCalled = false;
      final draftErrorClient = GooglePlayClient(
        transport: contract.wrap((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' && path.endsWith('/edits')) {
            return _jsonResponse(200, {'id': 'edit-draft'});
          }
          if (request.method == 'POST' && path.endsWith('/bundles')) {
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location':
                    'https://androidpublisher.googleapis.com/up/draft'
                    '?upload_id=sensitive-upload-id',
              },
            );
          }
          if (request.method == 'PUT' && path == '/up/draft') {
            await _drainRequest(request);
            return _jsonResponse(200, {'versionCode': 10});
          }
          if (request.method == 'PUT' && path.contains('/tracks/')) {
            return _jsonResponse(403, {
              'error': {
                'code': 403,
                'status': 'PERMISSION_DENIED',
                'message':
                    'Only releases with status draft may be created on draft '
                    'app. (token echo: $bearerToken)',
              },
            });
          }
          if (request.method == 'DELETE' &&
              path.endsWith('/edits/edit-draft')) {
            deleteCalled = true;
            return ShipHttpResponse(statusCode: 204);
          }
          fail('unexpected ${request.method} $path');
        }),
      );

      await expectLater(
        draftErrorClient.upload(
          makeContext(),
          target: const GooglePlayTarget(
            packageName: 'com.example.app',
            auth: OAuthTokenPlayAuth(InlineSecret(bearerToken)),
          ),
          bundlePath: aabFile.path,
        ),
        throwsA(
          isA<ShipHttpException>()
              .having((e) => e.statusCode, 'statusCode', 403)
              .having(
                (e) => e.message,
                'hint',
                contains('PlayReleaseStatus.draft'),
              )
              .having(
                (e) => e.message,
                'no token leak',
                isNot(contains(bearerToken)),
              ),
        ),
      );
      expect(deleteCalled, isTrue);

      // Case 2: Duplicate versionCode on bundle upload + cleanup DELETE fails
      // (original error still propagates).
      var dupDeleteAttempted = false;
      final dupClient = GooglePlayClient(
        transport: contract.wrap((request) async {
          final path = request.uri.path;
          if (request.method == 'POST' && path.endsWith('/edits')) {
            return _jsonResponse(200, {'id': 'edit-dup'});
          }
          if (request.method == 'POST' && path.endsWith('/bundles')) {
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location': 'https://androidpublisher.googleapis.com/up/dup',
              },
            );
          }
          if (request.method == 'PUT' && path == '/up/dup') {
            await _drainRequest(request);
            return _jsonResponse(403, {
              'error': {
                'message':
                    'APK/Bundle Error: Version code 10 has already been '
                    'used.',
              },
            });
          }
          if (request.method == 'DELETE' && path.endsWith('/edits/edit-dup')) {
            dupDeleteAttempted = true;
            return _jsonResponse(500, {
              'error': {'message': 'cleanup error'},
            });
          }
          fail('unexpected ${request.method} $path');
        }),
      );

      await expectLater(
        dupClient.upload(
          makeContext(),
          target: const GooglePlayTarget(
            packageName: 'com.example.app',
            auth: OAuthTokenPlayAuth(InlineSecret(bearerToken)),
          ),
          bundlePath: aabFile.path,
        ),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'duplicate versionCode hint',
            contains('Increment your Android `versionCode`'),
          ),
        ),
      );
      expect(dupDeleteAttempted, isTrue);

      // Case 3: First manual upload required (404 on /edits).
      final firstUploadClient = GooglePlayClient(
        transport: contract.wrap(
          (request) async => _jsonResponse(404, {
            'error': {
              'code': 404,
              'status': 'NOT_FOUND',
              'message': 'Package not found: com.example.brandnew.',
            },
          }),
        ),
      );
      await expectLater(
        firstUploadClient.upload(
          makeContext(),
          target: const GooglePlayTarget(
            packageName: 'com.example.brandnew',
            auth: OAuthTokenPlayAuth(InlineSecret(bearerToken)),
          ),
          bundlePath: aabFile.path,
        ),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'first manual upload hint',
            contains('uploaded manually once via Google Play Console'),
          ),
        ),
      );
    });
  });

  group('GooglePlayClient commit and repeat rules', () {
    const target = GooglePlayTarget(
      packageName: 'com.example.app',
      auth: OAuthTokenPlayAuth(InlineSecret('ya29.oidc')),
    );

    /// A transport for a whole upload whose `:commit` answers with
    /// [commitAnswer]; the track of any fresh edit lists [liveVersionCodes].
    /// [checkContract] is off only for answers outside Google's contract.
    GooglePlayClient commitClient(
      List<String> calls,
      Future<ShipHttpResponse> Function() commitAnswer, {
      List<String> liveVersionCodes = const [],
      List<Uri>? commitUris,
      int trackStatus = 200,
      bool checkContract = true,
    }) {
      Future<ShipHttpResponse> answer(ShipHttpRequest request) async {
        final path = request.uri.path;
        calls.add('${request.method} $path');
        if (request.method == 'POST' && path.endsWith('/edits')) {
          return _jsonResponse(200, {'id': 'edit-${calls.length}'});
        }
        if (request.method == 'POST' && path.endsWith('/bundles')) {
          return ShipHttpResponse(
            statusCode: 200,
            headers: const {
              'location': 'https://androidpublisher.googleapis.com/up/c',
            },
          );
        }
        if (request.method == 'PUT' && path == '/up/c') {
          await _drainRequest(request);
          return _jsonResponse(200, {'versionCode': 77});
        }
        if (request.method == 'PUT' && path.contains('/tracks/')) {
          return _jsonResponse(200, {});
        }
        if (request.method == 'GET' && path.contains('/tracks/')) {
          return _jsonResponse(trackStatus, {
            'track': 'internal',
            'releases': [
              {'versionCodes': liveVersionCodes, 'status': 'completed'},
            ],
          });
        }
        if (request.method == 'POST' && path.endsWith(':validate')) {
          return _jsonResponse(200, {});
        }
        if (request.method == 'POST' && path.endsWith(':commit')) {
          commitUris?.add(request.uri);
          return commitAnswer();
        }
        if (request.method == 'DELETE') {
          return ShipHttpResponse(statusCode: 204);
        }
        fail('unexpected ${request.method} $path');
      }

      return GooglePlayClient(
        sleep: (_) async {},
        transport: checkContract ? contract.wrap(answer) : answer,
      );
    }

    test('leaves changes already in review alone only when asked', () async {
      final aab = File(p.join(root.path, 'c.aab'));
      _writeFakeAab(aab);
      final commitUris = <Uri>[];
      final client = commitClient(
        [],
        () async => _jsonResponse(200, {'id': 'edit-1'}),
        commitUris: commitUris,
      );
      await client.upload(makeContext(), target: target, bundlePath: aab.path);
      // Google Play's default is CANCEL_IN_REVIEW_AND_SUBMIT
      // (androidpublisher v3 `edits.commit`, `changesInReviewBehavior`).
      expect(commitUris.single.queryParameters, isEmpty);

      commitUris.clear();
      await client.upload(
        makeContext(),
        target: const GooglePlayTarget(
          packageName: 'com.example.app',
          auth: OAuthTokenPlayAuth(InlineSecret('ya29.oidc')),
          cancelChangesInReview: false,
        ),
        bundlePath: aab.path,
      );
      expect(commitUris.single.queryParameters, {
        'changesInReviewBehavior': 'ERROR_IF_IN_REVIEW',
      });
    });

    test('a commit whose 2xx arrives with Ctrl-C answers 4 and keeps the '
        'edit', () async {
      final aab = File(p.join(root.path, 'c.aab'));
      _writeFakeAab(aab);
      final calls = <String>[];
      var interrupted = false;
      final client = commitClient(calls, () async {
        interrupted = true;
        return _jsonResponse(200, {'id': 'edit-1'});
      });
      await expectLater(
        client.upload(
          makeContext(isInterrupted: () => interrupted),
          target: target,
          bundlePath: aab.path,
        ),
        throwsA(
          isA<ShipException>()
              .having(
                (e) => e.exitCode,
                'exitCode',
                ExitCode.continuationFailed,
              )
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('may or may not have landed'),
                  contains('versionCode 77'),
                  contains('Google Play Console'),
                ),
              ),
        ),
      );
      expect(calls.where((c) => c.startsWith('DELETE')), isEmpty);
    });

    test('a 2xx on :commit is a commit, whatever its body says', () async {
      final aab = File(p.join(root.path, 'c.aab'));
      _writeFakeAab(aab);
      for (final body in ['<html>OK</html>', '[]', '{"id":']) {
        final calls = <String>[];
        final client = commitClient(
          calls,
          () async => ShipHttpResponse(
            statusCode: 200,
            bodyBytes: Uint8List.fromList(utf8.encode(body)),
          ),
          checkContract: false,
        );
        final result = await client.upload(
          makeContext(),
          target: target,
          bundlePath: aab.path,
        );
        expect(result.versionCode, 77, reason: body);
        expect(calls.where((c) => c.endsWith(':commit')), hasLength(1));
        expect(calls.where((c) => c.startsWith('DELETE')), isEmpty);
      }
    });

    test('sends :commit once, and answers 4 without deleting the edit when '
        'the lost answer hid a commit that landed', () async {
      final aab = File(p.join(root.path, 'c.aab'));
      _writeFakeAab(aab);
      final failures = <Future<ShipHttpResponse> Function()>[
        () async => ShipHttpResponse(statusCode: 503),
        () async => throw const ShipHttpException(
          'timed out',
          isTransient: true,
        ),
      ];
      for (final failure in failures) {
        final calls = <String>[];
        final client = commitClient(calls, failure, liveVersionCodes: ['77']);
        await expectLater(
          client.upload(makeContext(), target: target, bundlePath: aab.path),
          throwsA(
            isA<ShipException>()
                .having(
                  (e) => e.exitCode,
                  'exitCode',
                  ExitCode.continuationFailed,
                )
                .having((e) => e.message, 'message', contains('landed')),
          ),
        );
        expect(calls.where((c) => c.endsWith(':commit')), hasLength(1));
        expect(calls.where((c) => c.startsWith('GET ')), hasLength(1));
        // Only the throwaway check edit is deleted, never the committed one.
        final deletes = calls.where((c) => c.startsWith('DELETE'));
        expect(deletes, hasLength(1));
        expect(deletes.single, isNot(endsWith('/edits/edit-1')));
      }
    });

    test('answers 4 and keeps the edit when the commit got no answer and '
        'the track cannot be read', () async {
      final aab = File(p.join(root.path, 'c.aab'));
      _writeFakeAab(aab);
      final calls = <String>[];
      final client = commitClient(
        calls,
        () async => ShipHttpResponse(statusCode: 503),
        trackStatus: 403,
      );
      await expectLater(
        client.upload(makeContext(), target: target, bundlePath: aab.path),
        throwsA(
          isA<ShipException>()
              .having(
                (e) => e.exitCode,
                'exitCode',
                ExitCode.continuationFailed,
              )
              .having(
                (e) => e.message,
                'message',
                contains('could not be read to tell whether it landed'),
              ),
        ),
      );
      final deletes = calls.where((c) => c.startsWith('DELETE'));
      expect(deletes.single, isNot(endsWith('/edits/edit-1')));
    });

    test('answers 1 when the commit failed and the versionCode is not on '
        'the track, and on a 4xx without looking at the track', () async {
      final aab = File(p.join(root.path, 'c.aab'));
      _writeFakeAab(aab);
      final calls = <String>[];
      final client = commitClient(
        calls,
        () async => ShipHttpResponse(statusCode: 500),
        liveVersionCodes: ['76'],
      );
      await expectLater(
        client.upload(makeContext(), target: target, bundlePath: aab.path),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.taskFailed,
          ),
        ),
      );
      expect(calls.where((c) => c.endsWith(':commit')), hasLength(1));

      // A 4xx is a refusal: no track lookup, the edit is cleaned up.
      final refusedCalls = <String>[];
      final refused = commitClient(
        refusedCalls,
        () async => _jsonResponse(400, {
          'error': {'code': 400, 'message': 'bad'},
        }),
        liveVersionCodes: ['77'],
      );
      await expectLater(
        refused.upload(makeContext(), target: target, bundlePath: aab.path),
        throwsA(isA<ShipHttpException>()),
      );
      expect(refusedCalls.where((c) => c.startsWith('GET ')), isEmpty);
      expect(refusedCalls.last, startsWith('DELETE'));
    });

    test(
      'tells which way to set changesNotSentForReview when Play refuses '
      'the commit for it (messages as fastlane supply matches them)',
      () async {
        final aab = File(p.join(root.path, 'c.aab'));
        _writeFakeAab(aab);
        final cases = <String, String>{
          'Please set the query parameter changesNotSentForReview to true':
              'true',
          'The query parameter changesNotSentForReview must not be set':
              'false',
        };
        for (final MapEntry(key: message, value: setting) in cases.entries) {
          final calls = <String>[];
          final client = commitClient(
            calls,
            () async => _jsonResponse(400, {
              'error': {'code': 400, 'message': message},
            }),
          );
          await expectLater(
            client.upload(makeContext(), target: target, bundlePath: aab.path),
            throwsA(
              isA<ShipHttpException>().having(
                (e) => e.message,
                'message',
                allOf(
                  contains('Hint:'),
                  contains('changesNotSentForReview: $setting'),
                ),
              ),
            ),
          );
          // A refusal is never repeated by the client.
          expect(calls.where((c) => c.endsWith(':commit')), hasLength(1));
        }
      },
    );

    group('recommits once when Play refuses over changesNotSentForReview', () {
      const mustNotBeSet =
          'Changes are sent for review automatically. The query parameter '
          'changesNotSentForReview must not be set.';
      const mustBeSet =
          'Changes cannot be sent for review automatically. Please set the '
          'query parameter changesNotSentForReview to true';

      ShipHttpResponse refusal(String message) => _jsonResponse(400, {
        'error': {
          'code': 400,
          'message': message,
          'status': 'INVALID_ARGUMENT',
        },
      });

      GooglePlayTarget targetWith({
        bool changesNotSentForReview = false,
        bool retryWithoutSendingForReview = false,
        bool cancelChangesInReview = true,
      }) => GooglePlayTarget(
        packageName: 'com.example.app',
        auth: const OAuthTokenPlayAuth(InlineSecret('ya29.oidc')),
        changesNotSentForReview: changesNotSentForReview,
        retryWithoutSendingForReview: retryWithoutSendingForReview,
        cancelChangesInReview: cancelChangesInReview,
      );

      /// The commit answers [answers] in turn; the last repeats.
      Future<ShipHttpResponse> Function() sequence(
        List<ShipHttpResponse Function()> answers,
      ) {
        var i = 0;
        return () async => answers[i < answers.length ? i++ : i - 1]();
      }

      late File aab;
      setUp(() {
        aab = File(p.join(root.path, 'c.aab'));
        _writeFakeAab(aab);
      });

      test('"must not be set": recommits the same edit without the flag, '
          'keeping ERROR_IF_IN_REVIEW, and says so', () async {
        final calls = <String>[];
        final commitUris = <Uri>[];
        final client = commitClient(
          calls,
          sequence([
            () => refusal(mustNotBeSet),
            () => _jsonResponse(200, {'id': 'edit-1'}),
          ]),
          commitUris: commitUris,
        );
        final context = makeContext();
        final result = await client.upload(
          context,
          target: targetWith(
            changesNotSentForReview: true,
            cancelChangesInReview: false,
          ),
          bundlePath: aab.path,
        );
        expect(commitUris, hasLength(2));
        expect(commitUris[0].queryParameters, {
          'changesNotSentForReview': 'true',
          'changesInReviewBehavior': 'ERROR_IF_IN_REVIEW',
        });
        expect(commitUris[1].path, commitUris[0].path);
        expect(commitUris[1].queryParameters, {
          'changesInReviewBehavior': 'ERROR_IF_IN_REVIEW',
        });
        expect(result.sentForReview, isTrue);
        expect(calls.where((c) => c.startsWith('DELETE')), isEmpty);
        expect(logs.join('\n'), contains('sends changes of this app'));
      });

      test('"set to true": fails by default, naming the option, and '
          'commits nothing', () async {
        final calls = <String>[];
        final commitUris = <Uri>[];
        final client = commitClient(
          calls,
          sequence([() => refusal(mustBeSet)]),
          commitUris: commitUris,
        );
        await expectLater(
          client.upload(
            makeContext(),
            target: targetWith(),
            bundlePath: aab.path,
          ),
          throwsA(
            isA<ShipHttpException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
                .having(
                  (e) => e.message,
                  'message',
                  contains('retryWithoutSendingForReview'),
                ),
          ),
        );
        expect(commitUris, hasLength(1));
        expect(calls.last, startsWith('DELETE'));
      });

      test('"set to true" with retryWithoutSendingForReview: recommits '
          'with the flag, warns, reports sentForReview false', () async {
        final calls = <String>[];
        final commitUris = <Uri>[];
        final client = commitClient(
          calls,
          sequence([
            () => refusal(mustBeSet),
            () => _jsonResponse(200, {'id': 'edit-1'}),
          ]),
          commitUris: commitUris,
        );
        final result = await client.upload(
          makeContext(),
          target: targetWith(
            retryWithoutSendingForReview: true,
            cancelChangesInReview: false,
          ),
          bundlePath: aab.path,
        );
        expect(commitUris, hasLength(2));
        expect(commitUris[0].queryParameters, {
          'changesInReviewBehavior': 'ERROR_IF_IN_REVIEW',
        });
        expect(commitUris[1].queryParameters, {
          'changesNotSentForReview': 'true',
          'changesInReviewBehavior': 'ERROR_IF_IN_REVIEW',
        });
        expect(result.sentForReview, isFalse);
        expect(logs.join('\n'), contains('NOT sent for review'));
        expect(calls.where((c) => c.startsWith('DELETE')), isEmpty);
      });

      test('a second refusal is final: one recommit, then the edit is '
          'deleted', () async {
        final calls = <String>[];
        final commitUris = <Uri>[];
        final client = commitClient(
          calls,
          sequence([() => refusal(mustBeSet), () => refusal(mustNotBeSet)]),
          commitUris: commitUris,
        );
        await expectLater(
          client.upload(
            makeContext(),
            target: targetWith(retryWithoutSendingForReview: true),
            bundlePath: aab.path,
          ),
          throwsA(isA<ShipHttpException>()),
        );
        expect(commitUris, hasLength(2));
        expect(calls.last, startsWith('DELETE'));
      });

      test('other 400s, other statuses and the wrong direction are not '
          'recommitted', () async {
        final answers = <(ShipHttpResponse, bool)>[
          (refusal('Something else about changesNotSentForReview'), false),
          (refusal('bad'), true),
          // A phrase of the right text under another status.
          (
            _jsonResponse(403, {
              'error': {'code': 403, 'message': mustBeSet},
            }),
            false,
          ),
          // "must not be set" while the flag was not sent.
          (refusal(mustNotBeSet), false),
        ];
        for (final (answer, flag) in answers) {
          final commitUris = <Uri>[];
          final client = commitClient(
            [],
            () async => answer,
            commitUris: commitUris,
          );
          await expectLater(
            client.upload(
              makeContext(),
              target: targetWith(
                changesNotSentForReview: flag,
                retryWithoutSendingForReview: true,
              ),
              bundlePath: aab.path,
            ),
            throwsA(isA<ShipHttpException>()),
          );
          expect(commitUris, hasLength(1));
        }
      });

      test('a lost answer to the recommit is checked on the track: 4 if '
          'it landed, 1 if not', () async {
        for (final (live, code) in [
          (['77'], ExitCode.continuationFailed),
          (<String>[], ExitCode.taskFailed),
        ]) {
          final calls = <String>[];
          final commitUris = <Uri>[];
          final client = commitClient(
            calls,
            sequence([
              () => refusal(mustBeSet),
              () => ShipHttpResponse(statusCode: 503),
            ]),
            liveVersionCodes: live,
            commitUris: commitUris,
          );
          await expectLater(
            client.upload(
              makeContext(),
              target: targetWith(retryWithoutSendingForReview: true),
              bundlePath: aab.path,
            ),
            throwsA(
              isA<ShipException>().having((e) => e.exitCode, 'exitCode', code),
            ),
          );
          expect(commitUris, hasLength(2));
          expect(calls.where((c) => c.startsWith('GET ')), hasLength(1));
          final deletes = calls.where((c) => c.startsWith('DELETE'));
          if (code == ExitCode.continuationFailed) {
            expect(deletes.single, isNot(endsWith('/edits/edit-1')));
          }
        }
      });
    });

    test('explains CHANGES_ALREADY_IN_REVIEW', () async {
      final aab = File(p.join(root.path, 'c.aab'));
      _writeFakeAab(aab);
      final client = commitClient(
        [],
        () async => _jsonResponse(400, {
          'error': {
            'code': 400,
            'message':
                'You already have changes in review. Cancel this review or '
                'wait for it to complete before you try again.',
            'status': 'FAILED_PRECONDITION',
            'details': [
              {
                '@type': 'type.googleapis.com/google.rpc.ErrorInfo',
                'reason': 'CHANGES_ALREADY_IN_REVIEW',
                'domain': 'androidpublisher.googleapis.com',
              },
            ],
          },
        }),
      );
      await expectLater(
        client.upload(
          makeContext(),
          target: const GooglePlayTarget(
            packageName: 'com.example.app',
            auth: OAuthTokenPlayAuth(InlineSecret('ya29.oidc')),
            cancelChangesInReview: false,
          ),
          bundlePath: aab.path,
        ),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'message',
            allOf(contains('Hint:'), contains('cancelChangesInReview: true')),
          ),
        ),
      );
    });

    test('refuses a releaseName over the Play limit before opening an edit, '
        'and streams the bundle with no total timeout', () async {
      final aab = File(p.join(root.path, 'c.aab'));
      _writeFakeAab(aab);
      final calls = <String>[];
      final client = commitClient(
        calls,
        () async => _jsonResponse(200, {}),
      );
      await expectLater(
        client.upload(
          makeContext(),
          target: GooglePlayTarget(
            packageName: 'com.example.app',
            auth: const OAuthTokenPlayAuth(InlineSecret('ya29.oidc')),
            releaseName: 'n' * 51,
          ),
          bundlePath: aab.path,
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
      expect(calls, isEmpty);

      final timeouts = <String, Duration?>{};
      final recording = GooglePlayClient(
        transport: contract.wrap((request) async {
          timeouts['${request.method} ${request.uri.path}'] = request.timeout;
          final path = request.uri.path;
          if (path.endsWith('/bundles')) {
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location': 'https://androidpublisher.googleapis.com/up/c',
              },
            );
          }
          if (path == '/up/c') {
            await _drainRequest(request);
            return _jsonResponse(200, {'versionCode': 1});
          }
          if (request.method == 'DELETE') {
            return ShipHttpResponse(statusCode: 204);
          }
          if (path.contains('/tracks/')) {
            return _jsonResponse(200, {});
          }
          return _jsonResponse(200, {'id': 'e'});
        }),
      );
      await recording.upload(
        makeContext(),
        target: target,
        bundlePath: aab.path,
      );
      expect(timeouts['PUT /up/c'], isNull);
    });

    test('repeats the OAuth token POST after a 503 but not the edit '
        'commit', () async {
      var tokenCalls = 0;
      final client = GooglePlayClient(
        sleep: (_) async {},
        signerFactory: (_) => FakeJwtSigner(algorithm: 'RS256'),
        transport: contract.wrap((request) async {
          tokenCalls++;
          return tokenCalls == 1
              ? ShipHttpResponse(statusCode: 503)
              : _jsonResponse(200, {
                  'access_token': 'ya29.t',
                  'expires_in': 3600,
                });
        }),
      );
      final token = await client.resolveAccessToken(
        makeContext(),
        ServiceAccountPlayAuth(InlineSecret(makeServiceAccountJson())),
      );
      expect(token, 'ya29.t');
      expect(tokenCalls, 2);
    });
  });

  group('uploadToGooglePlay & googlePlayUpload verb', () {
    GooglePlayClient makeOkClient({required List<String> logSteps}) =>
        GooglePlayClient(
          transport: contract.wrap((request) async {
            final path = request.uri.path;
            if (request.method == 'POST' && path.endsWith('/edits')) {
              logSteps.add('open');
              return _jsonResponse(200, {'id': 'edit-ok'});
            }
            if (request.method == 'POST' && path.endsWith('/bundles')) {
              return ShipHttpResponse(
                statusCode: 200,
                headers: const {
                  'location': 'https://androidpublisher.googleapis.com/up/ok',
                },
              );
            }
            if (request.method == 'PUT' && path == '/up/ok') {
              await _drainRequest(request);
              return _jsonResponse(200, {'versionCode': 105});
            }
            if (request.method == 'PUT' && path.contains('/tracks/')) {
              return _jsonResponse(200, {});
            }
            if (request.method == 'POST' && path.endsWith(':validate')) {
              return _jsonResponse(200, {});
            }
            if (request.method == 'POST' && path.endsWith(':commit')) {
              logSteps.add('commit');
              return _jsonResponse(200, {'id': 'edit-ok'});
            }
            if (request.method == 'DELETE') {
              logSteps.add('delete');
              return ShipHttpResponse(statusCode: 204);
            }
            fail('unexpected ${request.method} $path');
          }),
        );

    test('the final line of the verb says when the release was committed '
        'but not sent for review', () async {
      final aabFile = File(p.join(root.path, 'release.aab'));
      _writeFakeAab(aabFile);
      final verb = googlePlayUpload(
        target: const GooglePlayTarget(
          packageName: 'com.example.app',
          auth: OAuthTokenPlayAuth(InlineSecret('ya29.oidc')),
          changesNotSentForReview: true,
        ),
        client: makeOkClient(logSteps: []),
      );
      expect(
        await verb(makeContext(args: [aabFile.path])),
        ExitCode.success,
      );
      expect(logs.last, contains('NOT sent for review'));
    });

    test(
      'returns ExitCode.success when committed and ExitCode.continuationFailed '
      '(4) when onCommitted fails after commit',
      () async {
        final aabFile = File(p.join(root.path, 'release.aab'));
        _writeFakeAab(aabFile);

        const target = GooglePlayTarget(
          packageName: 'com.example.app',
          auth: OAuthTokenPlayAuth(InlineSecret('ya29.oidc')),
        );

        // Happy path with positional CLI bundlePath arg.
        final okSteps = <String>[];
        GooglePlayUploadResult? hookResult;
        final okVerb = googlePlayUpload(
          target: target,
          client: makeOkClient(logSteps: okSteps),
          onCommitted: (result) async {
            hookResult = result;
          },
        );
        final okCode = await okVerb(makeContext(args: [aabFile.path]));
        expect(okCode, ExitCode.success);
        expect(hookResult?.versionCode, 105);
        expect(okSteps, ['open', 'commit']);

        // Post-commit hook throws -> ExitCode.continuationFailed (4),
        // without calling DELETE on the committed edit.
        final postFailSteps = <String>[];
        final failVerb = googlePlayUpload(
          target: target,
          bundlePath: aabFile.path,
          client: makeOkClient(logSteps: postFailSteps),
          onCommitted: (_) =>
              Future<void>.error(StateError('failed to tag release in git')),
        );
        final failCode = await failVerb(makeContext());
        expect(failCode, ExitCode.continuationFailed);
        expect(postFailSteps, ['open', 'commit']);
        expect(postFailSteps, isNot(contains('delete')));
        expect(
          logs.last,
          allOf(
            contains('edit-ok'),
            contains('versionCode 105'),
            contains('failed to tag release in git'),
          ),
        );

        // Missing positional argument -> ExitCode.invalidFile (2).
        final missingArgVerb = googlePlayUpload(
          target: target,
          client: makeOkClient(logSteps: []),
        );
        expect(await missingArgVerb(makeContext()), ExitCode.invalidFile);

        // Interrupted before upload -> ExitCode.taskFailed (1), 0 HTTP calls.
        final interruptedSteps = <String>[];
        final interruptedVerb = googlePlayUpload(
          target: target,
          bundlePath: aabFile.path,
          client: makeOkClient(logSteps: interruptedSteps),
        );
        expect(
          await interruptedVerb(makeContext(isInterrupted: () => true)),
          ExitCode.taskFailed,
        );
        expect(interruptedSteps, isEmpty);
      },
    );

    test('reports unknown track when reconciliation edit lacks id and warns '
        'when interrupted during commit', () async {
      final aab = File(p.join(root.path, 'reg.aab'))
        ..writeAsBytesSync(
          writeZipBytes([
            ZipEntry(
              name: 'base/manifest/AndroidManifest.xml',
              bytes: Uint8List.fromList([1]),
            ),
          ]),
        );
      final auth = ServiceAccountPlayAuth(
        InlineSecret(makeServiceAccountJson()),
      );
      var editCalls = 0;
      final client = GooglePlayClient(
        sleep: (_) async {},
        transport: (req) async {
          if (req.uri.host == 'oauth2.googleapis.com') {
            return _jsonResponse(200, {
              'access_token': 'ya29.fake',
              'expires_in': 3600,
              'token_type': 'Bearer',
            });
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/edits')) {
            editCalls++;
            if (editCalls == 1) {
              return _jsonResponse(200, {'id': 'edit-1'});
            }
            // Reconciliation edit without string id -> live == null.
            return _jsonResponse(200, {});
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/bundles')) {
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location':
                    'https://androidpublisher.googleapis.com/upload/session-1',
              },
            );
          }
          if (req.method == 'PUT' && req.uri.path == '/upload/session-1') {
            return _jsonResponse(200, {'versionCode': 42});
          }
          if (req.method == 'PUT' && req.uri.path.contains('/tracks/')) {
            return _jsonResponse(200, {'track': 'internal'});
          }
          if (req.method == 'POST' && req.uri.path.endsWith(':commit')) {
            return _jsonResponse(503, {'error': 'unavailable'});
          }
          return _jsonResponse(200, {});
        },
      );
      await expectLater(
        client.upload(
          makeContext(),
          target: GooglePlayTarget(
            packageName: 'com.example.app',
            auth: auth,
          ),
          bundlePath: aab.path,
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipHttpException>()
              .having(
                (e) => e.exitCode,
                'exitCode',
                ExitCode.continuationFailed,
              )
              .having(
                (e) => e.message,
                'message',
                contains('could not be read'),
              ),
        ),
      );

      var interrupted = false;
      final intDeletes = <Uri>[];
      final intClient = GooglePlayClient(
        sleep: (_) async {},
        transport: (req) async {
          if (req.uri.host == 'oauth2.googleapis.com') {
            return _jsonResponse(200, {
              'access_token': 'ya29.fake',
              'expires_in': 3600,
              'token_type': 'Bearer',
            });
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/edits')) {
            return _jsonResponse(200, {'id': 'edit-int'});
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/bundles')) {
            return ShipHttpResponse(
              statusCode: 200,
              headers: const {
                'location':
                    'https://androidpublisher.googleapis.com/upload/session-2',
              },
            );
          }
          if (req.method == 'PUT' && req.uri.path == '/upload/session-2') {
            return _jsonResponse(200, {'versionCode': 43});
          }
          if (req.method == 'PUT' && req.uri.path.contains('/tracks/')) {
            return _jsonResponse(200, {'track': 'internal'});
          }
          if (req.method == 'POST' && req.uri.path.endsWith(':commit')) {
            interrupted = true;
            throw const ShipHttpException('HTTP request cancelled');
          }
          if (req.method == 'DELETE') {
            intDeletes.add(req.uri);
          }
          return _jsonResponse(200, {});
        },
      );
      await expectLater(
        intClient.upload(
          makeContext(isInterrupted: () => interrupted),
          target: GooglePlayTarget(
            packageName: 'com.example.app',
            auth: auth,
          ),
          bundlePath: aab.path,
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipException>()
              .having(
                (e) => e.exitCode,
                'exitCode',
                ExitCode.continuationFailed,
              )
              .having(
                (e) => e.message,
                'message',
                contains('may or may not have landed'),
              ),
        ),
      );
      expect(intDeletes, isEmpty);
    });
  });
}
