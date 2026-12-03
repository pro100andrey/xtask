import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/apple_config.dart';
import 'package:xtask_ship/src/apple_store.dart';
import 'package:xtask_ship/src/asc_auth.dart';
import 'package:xtask_ship/src/crypto.dart';
import 'package:xtask_ship/src/http_transport.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/release_notes.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/version.dart';
import 'package:xtask_ship/src/zip.dart';

import 'contracts/asc/asc_contract.dart';

final class _FakeJwtSigner implements JwtSigner {
  @override
  String get algorithm => 'ES256';

  @override
  Uint8List sign(Uint8List data) => Uint8List.fromList(List<int>.filled(64, 7));
}

typedef _RecordedCmd = ({
  List<String> argv,
  Map<String, String>? env,
});

ShipHttpResponse _jsonResponse(Map<String, Object?> body, {int status = 200}) =>
    ShipHttpResponse(
      statusCode: status,
      bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
    );

/// What Apple answers for a to-one related resource that does not exist.
ShipHttpResponse _notFound() => _jsonResponse({
  'errors': [
    {
      'status': '404',
      'code': 'NOT_FOUND',
      'title': 'The specified resource does not exist',
      'detail': 'There is no resource of this type with the given ID',
    },
  ],
}, status: 404);

/// The answer Apple gives to a write the test does not care about: `201` and
/// the created resource for a `POST`, `204` and no body for a relationship
/// write or a `DELETE`, `200` and the resource for a `PATCH`.
ShipHttpResponse _okResponse(ShipHttpRequest req) {
  final segments = req.uri.pathSegments.skip(1).toList();
  if (req.method == 'DELETE' || segments.contains('relationships')) {
    return ShipHttpResponse(statusCode: 204);
  }
  final type = segments.length.isEven
      ? segments[segments.length - 2]
      : segments.last;
  return _jsonResponse({
    'data': {'type': type, 'id': 'ok'},
  }, status: req.method == 'POST' ? 201 : 200);
}

void _writeValidIpa(
  File file, {
  String bundleId = 'com.example.app',
  String shortVersion = '1.2.3',
  String bundleVersion = '42',
}) {
  final plist =
      '''
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>$bundleId</string>
  <key>CFBundleShortVersionString</key>
  <string>$shortVersion</string>
  <key>CFBundleVersion</key>
  <string>$bundleVersion</string>
</dict>
</plist>
''';
  ZipWriter.writeFile(file, [
    ZipEntry(
      name: 'Payload/Runner.app/Info.plist',
      bytes: Uint8List.fromList(utf8.encode(plist)),
    ),
    ZipEntry(
      name: 'Payload/Runner.app/embedded.mobileprovision',
      bytes: Uint8List.fromList(utf8.encode('PROFILE')),
    ),
  ]);
}

void main() {
  registerAscContractCheck();

  late Directory tempRoot;

  const resolvedKey = ResolvedAscApiKey(
    keyId: '2X9R4HXF34',
    issuerId: '69a6de70-1234-47e3-e053-5b8c7c11a4d1',
    privateKeyPem:
        '-----BEGIN PRIVATE KEY-----\n'
        'SECRET_KEY_BODY\n'
        '-----END PRIVATE KEY-----',
  );

  const apiKeySpec = AscApiKey(
    keyId: InlineSecret('2X9R4HXF34'),
    issuerId: InlineSecret('69a6de70-1234-47e3-e053-5b8c7c11a4d1'),
    privateKey: InlineSecret(
      '-----BEGIN PRIVATE KEY-----\n'
      'SECRET_KEY_BODY\n'
      '-----END PRIVATE KEY-----',
    ),
  );

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('xtask_apple_store_test_');
  });

  tearDown(() {
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    List<String>? logs,
    List<_RecordedCmd>? commands,
    Future<int> Function(List<String> argv, {Map<String, String>? env})? onRun,
    bool Function()? isInterrupted,
    Future<void>? interrupted,
  }) => VerbContext(
    args: const [],
    env: const {},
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
          commands?.add((argv: List<String>.from(argv), env: env));
          if (onRun != null) {
            return onRun(argv, env: env);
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
        }) async => (exitCode: ExitCode.success, stdout: '', stderr: ''),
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

  AppStoreConnectReleaseClient makeReleaseClient(
    ShipHttpTransport transport, {
    bool contract = true,
  }) => AppStoreConnectReleaseClient(
    AscApiClient(
      key: resolvedKey,
      transport: contract ? checkedAsc(transport) : transport,
      signer: _FakeJwtSigner(),
      sleep: (_) async {},
    ),
  );

  group('AppStoreConnectReleaseClient', () {
    test('findBuild queries /builds and waitForBuildProcessing polls '
        'PROCESSING -> VALID', () async {
      final seen = <ShipHttpRequest>[];
      var attempt = 0;
      final client = makeReleaseClient((req) async {
        seen.add(req);
        attempt++;
        if (attempt == 1) {
          return _jsonResponse({'data': <Object?>[]});
        }
        if (attempt == 2) {
          return _jsonResponse({
            'data': [
              {
                'id': 'build-42',
                'type': 'builds',
                'attributes': {
                  'version': '42',
                  'processingState': 'PROCESSING',
                },
              },
            ],
          });
        }
        return _jsonResponse({
          'data': [
            {
              'id': 'build-42',
              'type': 'builds',
              'attributes': {
                'version': '42',
                'processingState': 'VALID',
                'usesNonExemptEncryption': false,
              },
            },
          ],
        });
      });

      final build = await client.waitForBuildProcessing(
        makeContext(),
        appId: '123456789',
        version: '1.2.3',
        buildNumber: '42',
        platform: ApplePlatform.ios,
        waits: const [Duration.zero, Duration.zero, Duration.zero],
        sleep: (_) async {},
      );

      expect(build.id, 'build-42');
      expect(build.processingState, 'VALID');
      expect(build.usesNonExemptEncryption, isFalse);
      expect(seen, hasLength(3));
      expect(seen.first.uri.path, '/v1/builds');
      expect(seen.first.uri.queryParameters, {
        'filter[app]': '123456789',
        'filter[version]': '42',
        'filter[preReleaseVersion.version]': '1.2.3',
        'filter[preReleaseVersion.platform]': 'IOS',
        'sort': '-uploadedDate',
        'limit': '10',
      });
    });

    test('rejects . and .. resource IDs via validateResourceId', () async {
      final client = makeReleaseClient((_) async => _jsonResponse({}));
      for (final badId in const ['.', '..', '../apps']) {
        await expectLater(
          client.findBuild(
            makeContext(),
            appId: badId,
            version: '1.0.0',
            buildNumber: '1',
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
      }
    });

    test('waitForBuildProcessing fails immediately on INVALID/FAILED and '
        'honors isInterrupted', () async {
      var calls = 0;
      final invalidClient = makeReleaseClient((_) async {
        calls++;
        return _jsonResponse({
          'data': [
            {
              'type': 'builds',
              'id': 'build-bad',
              'attributes': {'version': '42', 'processingState': 'INVALID'},
            },
          ],
        });
      });

      await expectLater(
        invalidClient.waitForBuildProcessing(
          makeContext(),
          appId: '123',
          version: '1.0.0',
          buildNumber: '42',
          waits: const [Duration.zero, Duration.zero, Duration.zero],
          sleep: (_) async {},
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
              .having((e) => e.message, 'state', contains('INVALID')),
        ),
      );
      expect(calls, 1, reason: 'must stop immediately on terminal INVALID');

      var interrupted = false;
      final interruptCompleter = Completer<void>();
      final interruptedClient = makeReleaseClient((_) async {
        interrupted = true;
        interruptCompleter.complete();
        return _jsonResponse({
          'data': [
            {
              'type': 'builds',
              'id': 'build-1',
              'attributes': {'version': '1', 'processingState': 'PROCESSING'},
            },
          ],
        });
      });
      await expectLater(
        interruptedClient.waitForBuildProcessing(
          makeContext(
            isInterrupted: () => interrupted,
            interrupted: interruptCompleter.future,
          ),
          appId: '123',
          version: '1.0.0',
          buildNumber: '1',
          waits: const [Duration.zero, Duration(minutes: 5)],
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.message,
            'interrupted',
            contains('interrupted'),
          ),
        ),
      );
    });

    test('configureTestFlight validates release notes <= 4000 chars, patches '
        'encryption, updates/creates localizations, attaches betaGroups, and '
        'submits external review', () async {
      var httpCount = 0;
      final tooLongClient = makeReleaseClient((_) async {
        httpCount++;
        return _jsonResponse({});
      });
      await expectLater(
        tooLongClient.configureTestFlight(
          makeContext(),
          buildId: 'build-1',
          version: '1.2.3',
          options: TestFlightOptions(
            releaseNotes: InlineReleaseNotes({
              'en-US': 'x' * (appStoreReleaseNotesMaxChars + 1),
            }),
          ),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
      expect(httpCount, 0, reason: 'must reject oversized notes before HTTP');

      final requests = <({String method, String path, Object? body})>[];
      final client = makeReleaseClient((req) async {
        final body = req.bodyBytes == null
            ? null
            : jsonDecode(utf8.decode(req.bodyBytes!));
        requests.add((method: req.method, path: req.uri.path, body: body));

        if (req.method == 'GET' &&
            req.uri.path == '/v1/builds/build-42/betaBuildLocalizations') {
          return _jsonResponse({
            'data': [
              {
                'type': 'betaBuildLocalizations',
                'id': 'loc-en',
                'attributes': {'locale': 'en-US'},
              },
            ],
          });
        }
        if (req.method == 'GET' && req.uri.path == '/v1/betaGroups') {
          return _jsonResponse({
            'data': [
              {
                'type': 'betaGroups',
                'id': 'grp-internal',
                'attributes': {'name': 'Internal QA'},
              },
              {
                'type': 'betaGroups',
                'id': 'grp-external',
                'attributes': {'name': 'Public Beta'},
              },
            ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/builds/build-42/betaAppReviewSubmission') {
          return _notFound();
        }
        return _okResponse(req);
      });

      await client.configureTestFlight(
        makeContext(),
        buildId: 'build-42',
        appId: 'app-1',
        version: '1.2.3',
        options: const TestFlightOptions(
          usesNonExemptEncryption: false,
          releaseNotes: InlineReleaseNotes({
            'en-US': 'Bug fixes',
            'de-DE': 'Fehlerbehebungen',
          }),
          betaGroups: ['Internal QA', 'grp-external'],
          distributeExternal: true,
        ),
      );

      expect(requests.map((r) => '${r.method} ${r.path}').toList(), [
        'PATCH /v1/builds/build-42',
        'GET /v1/builds/build-42/betaBuildLocalizations',
        'POST /v1/betaBuildLocalizations', // de-DE (sorted first)
        'PATCH /v1/betaBuildLocalizations/loc-en', // en-US (existing)
        'GET /v1/betaGroups',
        'POST /v1/builds/build-42/relationships/betaGroups',
        'GET /v1/builds/build-42/betaAppReviewSubmission',
        'POST /v1/betaAppReviewSubmissions',
      ]);

      final attachBody = requests[5].body! as Map<String, Object?>;
      expect(attachBody['data'], [
        {'type': 'betaGroups', 'id': 'grp-internal'},
        {'type': 'betaGroups', 'id': 'grp-external'},
      ]);
    });

    test('configureTestFlight paginates betaBuildLocalizations and betaGroups '
        'and skips duplicate betaAppReviewSubmissions on retry', () async {
      final requests = <({String method, String path, Object? body})>[];
      final client = makeReleaseClient((req) async {
        final body = req.bodyBytes == null
            ? null
            : jsonDecode(utf8.decode(req.bodyBytes!));
        requests.add((method: req.method, path: req.uri.path, body: body));

        if (req.method == 'GET' &&
            req.uri.path == '/v1/builds/build-99/betaBuildLocalizations') {
          if (req.uri.queryParameters['cursor'] == 'p2') {
            return _jsonResponse({
              'data': [
                {
                  'type': 'betaBuildLocalizations',
                  'id': 'loc-fr',
                  'attributes': {'locale': 'fr-FR'},
                },
              ],
            });
          }
          return _jsonResponse({
            'data': [
              {
                'type': 'betaBuildLocalizations',
                'id': 'loc-en',
                'attributes': {'locale': 'en-US'},
              },
            ],
            'links': {
              'next':
                  'https://api.appstoreconnect.apple.com/v1/builds/build-99/'
                  'betaBuildLocalizations?cursor=p2',
            },
          });
        }
        if (req.method == 'GET' && req.uri.path == '/v1/betaGroups') {
          if (req.uri.queryParameters['cursor'] == 'g2') {
            return _jsonResponse({
              'data': [
                {
                  'type': 'betaGroups',
                  'id': 'grp-page2',
                  'attributes': {'name': 'External VIP'},
                },
              ],
            });
          }
          return _jsonResponse({
            'data': [
              {
                'type': 'betaGroups',
                'id': 'grp-page1',
                'attributes': {'name': 'Internal QA'},
              },
            ],
            'links': {
              'next':
                  'https://api.appstoreconnect.apple.com/v1/betaGroups'
                  '?cursor=g2',
            },
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/builds/build-99/betaAppReviewSubmission') {
          return _jsonResponse({
            'data': {
              'id': 'existing-beta-sub',
              'type': 'betaAppReviewSubmissions',
              'attributes': {'betaReviewState': 'WAITING_FOR_REVIEW'},
            },
          });
        }
        return _okResponse(req);
      });

      await client.configureTestFlight(
        makeContext(),
        buildId: 'build-99',
        appId: 'app-1',
        version: '1.2.3',
        options: const TestFlightOptions(
          releaseNotes: InlineReleaseNotes({'fr-FR': 'Corrections'}),
          betaGroups: ['External VIP'],
          distributeExternal: true,
        ),
      );

      // Found fr-FR on page 2 -> PATCH instead of POST.
      expect(
        requests.any(
          (r) =>
              r.method == 'PATCH' &&
              r.path == '/v1/betaBuildLocalizations/loc-fr',
        ),
        isTrue,
      );
      expect(
        requests.where(
          (r) => r.method == 'POST' && r.path == '/v1/betaBuildLocalizations',
        ),
        isEmpty,
      );
      // Found External VIP on page 2 of betaGroups.
      final attach = requests.singleWhere(
        (r) =>
            r.method == 'POST' &&
            r.path == '/v1/builds/build-99/relationships/betaGroups',
      );
      expect((attach.body! as Map<String, Object?>)['data'], [
        {'type': 'betaGroups', 'id': 'grp-page2'},
      ]);
      // Existing betaAppReviewSubmission skipped duplicate POST.
      expect(
        requests.where(
          (r) => r.method == 'POST' && r.path == '/v1/betaAppReviewSubmissions',
        ),
        isEmpty,
      );
    });

    test('prepareAppStoreRelease creates version when absent, attaches build, '
        'uses INACTIVE phasedRelease, updates whatsNew, and submits review '
        'only when submitForReview is true', () async {
      final requests =
          <
            ({
              String method,
              String path,
              Map<String, String> query,
              Object? body,
            })
          >[];
      final client = makeReleaseClient((req) async {
        final body = req.bodyBytes == null
            ? null
            : jsonDecode(utf8.decode(req.bodyBytes!));
        requests.add((
          method: req.method,
          path: req.uri.path,
          query: req.uri.queryParameters,
          body: body,
        ));

        if (req.method == 'GET' &&
            req.uri.path == '/v1/apps/app-1/appStoreVersions') {
          return _jsonResponse({'data': <Object?>[]});
        }
        if (req.method == 'POST' && req.uri.path == '/v1/appStoreVersions') {
          return _jsonResponse({
            'data': {'type': 'appStoreVersions', 'id': 'ver-100'},
          }, status: 201);
        }
        if (req.method == 'GET' &&
            req.uri.path ==
                '/v1/appStoreVersions/ver-100/appStoreVersionPhasedRelease') {
          return _notFound();
        }
        if (req.method == 'GET' &&
            req.uri.path ==
                '/v1/appStoreVersions/ver-100/appStoreVersionLocalizations') {
          return _jsonResponse({
            'data': [
              {
                'type': 'appStoreVersionLocalizations',
                'id': 'vloc-en',
                'attributes': {'locale': 'en-US'},
              },
            ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/apps/app-1/reviewSubmissions') {
          return _jsonResponse({'data': <Object?>[]});
        }
        if (req.method == 'POST' && req.uri.path == '/v1/reviewSubmissions') {
          return _jsonResponse({
            'data': {'type': 'reviewSubmissions', 'id': 'rev-55'},
          }, status: 201);
        }
        return _okResponse(req);
      });

      // Default submitForReview: false
      final draft = await client.prepareAppStoreRelease(
        makeContext(),
        appId: 'app-1',
        buildId: 'build-42',
        platform: ApplePlatform.macos,
        version: '2.0.0',
        options: const AppStoreReleaseOptions(
          phasedRelease: true,
          releaseNotes: InlineReleaseNotes({'en-US': 'New macOS release'}),
        ),
      );
      expect(draft.appStoreVersionId, 'ver-100');
      expect(draft.createdVersion, isTrue);
      expect(draft.reviewSubmissionId, isNull);
      expect(
        requests.where((r) => r.path.contains('reviewSubmission')),
        isEmpty,
      );

      // Verify editable-state filter on GET appStoreVersions
      final listReq = requests.firstWhere(
        (r) => r.method == 'GET' && r.path == '/v1/apps/app-1/appStoreVersions',
      );
      expect(listReq.query['filter[platform]'], 'MAC_OS');
      expect(
        listReq.query['filter[appVersionState]'],
        'PREPARE_FOR_SUBMISSION,DEVELOPER_REJECTED,REJECTED,'
        'METADATA_REJECTED,INVALID_BINARY',
      );

      // Verify platform MAC_OS sent on creation
      final createReq = requests.firstWhere(
        (r) => r.method == 'POST' && r.path == '/v1/appStoreVersions',
      );
      final attrs =
          ((createReq.body! as Map<String, Object?>)['data']!
                  as Map<String, Object?>)['attributes']!
              as Map<String, Object?>;
      expect(attrs['platform'], 'MAC_OS');

      // Verify phasedRelease checks GET first and sends INACTIVE (never ACTIVE)
      final phasedPost = requests.singleWhere(
        (r) =>
            r.method == 'POST' && r.path == '/v1/appStoreVersionPhasedReleases',
      );
      final phasedAttrs =
          ((phasedPost.body! as Map<String, Object?>)['data']!
                  as Map<String, Object?>)['attributes']!
              as Map<String, Object?>;
      expect(phasedAttrs['phasedReleaseState'], 'INACTIVE');

      // Now with submitForReview: true
      requests.clear();
      final submitted = await client.prepareAppStoreRelease(
        makeContext(),
        appId: 'app-1',
        buildId: 'build-42',
        platform: ApplePlatform.ios,
        version: '2.0.0',
        options: const AppStoreReleaseOptions(submitForReview: true),
      );
      expect(submitted.reviewSubmissionId, 'rev-55');
      expect(
        requests
            .where((r) => r.path.contains('reviewSubmission'))
            .map((r) => '${r.method} ${r.path}')
            .toList(),
        [
          'GET /v1/apps/app-1/reviewSubmissions',
          'POST /v1/reviewSubmissions',
          'POST /v1/reviewSubmissionItems',
          'PATCH /v1/reviewSubmissions/rev-55',
        ],
      );
    });

    test('prepareAppStoreRelease PATCHes existing editable versionString, '
        'skips existing phasedRelease, paginates localizations, and makes '
        'reviewSubmissions idempotent on retry', () async {
      final requests =
          <
            ({
              String method,
              String path,
              Object? body,
              Map<String, String> query,
            })
          >[];
      var submissionState = 'READY_FOR_REVIEW';
      var itemAlreadyAttached = true;

      final client = makeReleaseClient((req) async {
        final body = req.bodyBytes == null
            ? null
            : jsonDecode(utf8.decode(req.bodyBytes!));
        requests.add((
          method: req.method,
          path: req.uri.path,
          body: body,
          query: req.uri.queryParameters,
        ));

        if (req.method == 'GET' &&
            req.uri.path == '/v1/apps/app-1/appStoreVersions') {
          return _jsonResponse({
            'data': [
              {
                'type': 'appStoreVersions',
                'id': 'ver-existing',
                'attributes': {
                  'versionString': '1.9.0',
                  'appVersionState': 'PREPARE_FOR_SUBMISSION',
                },
              },
            ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path ==
                '/v1/appStoreVersions/ver-existing/'
                    'appStoreVersionPhasedRelease') {
          return _jsonResponse({
            'data': {
              'type': 'appStoreVersionPhasedReleases',
              'id': 'pr-1',
              'attributes': {'phasedReleaseState': 'INACTIVE'},
            },
          });
        }
        if (req.method == 'GET' &&
            req.uri.path ==
                '/v1/appStoreVersions/ver-existing/'
                    'appStoreVersionLocalizations') {
          if (req.uri.queryParameters['cursor'] == 'p2') {
            return _jsonResponse({
              'data': [
                {
                  'type': 'appStoreVersionLocalizations',
                  'id': 'vloc-ja',
                  'attributes': {'locale': 'ja'},
                },
              ],
            });
          }
          return _jsonResponse({
            'data': [
              {
                'type': 'appStoreVersionLocalizations',
                'id': 'vloc-en',
                'attributes': {'locale': 'en-US'},
              },
            ],
            'links': {
              'next':
                  'https://api.appstoreconnect.apple.com/v1/appStoreVersions/'
                  'ver-existing/appStoreVersionLocalizations?cursor=p2',
            },
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/apps/app-1/reviewSubmissions') {
          return _jsonResponse({
            'data': [
              {
                'type': 'reviewSubmissions',
                'id': 'rev-existing',
                'attributes': {'state': submissionState},
              },
            ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/reviewSubmissions/rev-existing/items') {
          return _jsonResponse({
            'data': itemAlreadyAttached
                ? [
                    {
                      'type': 'reviewSubmissionItems',
                      'id': 'item-1',
                      'relationships': {
                        'appStoreVersion': {
                          'data': {
                            'type': 'appStoreVersions',
                            'id': 'ver-existing',
                          },
                        },
                      },
                    },
                  ]
                : <Object?>[],
          });
        }
        return _okResponse(req);
      });

      final res1 = await client.prepareAppStoreRelease(
        makeContext(),
        appId: 'app-1',
        buildId: 'build-42',
        platform: ApplePlatform.ios,
        version: '2.0.0',
        options: const AppStoreReleaseOptions(
          phasedRelease: true,
          releaseNotes: InlineReleaseNotes({'ja': 'アップデート'}),
          submitForReview: true,
        ),
      );
      expect(res1.createdVersion, isFalse);
      expect(res1.appStoreVersionId, 'ver-existing');
      expect(res1.reviewSubmissionId, 'rev-existing');

      // Reused editable version and PATCHed versionString 1.9.0 -> 2.0.0.
      expect(
        requests.where(
          (r) => r.method == 'POST' && r.path == '/v1/appStoreVersions',
        ),
        isEmpty,
      );
      final patchVer = requests.singleWhere(
        (r) =>
            r.method == 'PATCH' &&
            r.path == '/v1/appStoreVersions/ver-existing',
      );
      expect(
        ((patchVer.body! as Map<String, Object?>)['data']!
            as Map<String, Object?>)['attributes'],
        {'versionString': '2.0.0'},
      );
      // Skipped POST phasedRelease because GET returned existing record.
      expect(
        requests.where(
          (r) =>
              r.method == 'POST' &&
              r.path == '/v1/appStoreVersionPhasedReleases',
        ),
        isEmpty,
      );
      // Paginated localization on page 2 -> PATCHed vloc-ja.
      expect(
        requests.any(
          (r) =>
              r.method == 'PATCH' &&
              r.path == '/v1/appStoreVersionLocalizations/vloc-ja',
        ),
        isTrue,
      );
      // Reused open READY_FOR_REVIEW submission with item already attached ->
      // only PATCHed submitted: true!
      expect(
        requests
            .where((r) => r.path.contains('reviewSubmission'))
            .map((r) => '${r.method} ${r.path}')
            .toList(),
        [
          'GET /v1/apps/app-1/reviewSubmissions',
          'GET /v1/reviewSubmissions/rev-existing/items',
          'PATCH /v1/reviewSubmissions/rev-existing',
        ],
      );

      // Retry when READY_FOR_REVIEW submission exists without the version item
      // attached -> skips POST /reviewSubmissions, posts item, then submits.
      requests.clear();
      itemAlreadyAttached = false;
      final res2 = await client.prepareAppStoreRelease(
        makeContext(),
        appId: 'app-1',
        buildId: 'build-42',
        platform: ApplePlatform.ios,
        version: '2.0.0',
        options: const AppStoreReleaseOptions(submitForReview: true),
      );
      expect(res2.reviewSubmissionId, 'rev-existing');
      expect(
        requests
            .where((r) => r.path.contains('reviewSubmission'))
            .map((r) => '${r.method} ${r.path}')
            .toList(),
        [
          'GET /v1/apps/app-1/reviewSubmissions',
          'GET /v1/reviewSubmissions/rev-existing/items',
          'POST /v1/reviewSubmissionItems',
          'PATCH /v1/reviewSubmissions/rev-existing',
        ],
      );

      // Retry when submission is already WAITING_FOR_REVIEW -> no POST/PATCH.
      requests.clear();
      submissionState = 'WAITING_FOR_REVIEW';
      itemAlreadyAttached = true;
      final res3 = await client.prepareAppStoreRelease(
        makeContext(),
        appId: 'app-1',
        buildId: 'build-42',
        platform: ApplePlatform.ios,
        version: '2.0.0',
        options: const AppStoreReleaseOptions(submitForReview: true),
      );
      expect(res3.reviewSubmissionId, 'rev-existing');
      expect(
        requests
            .where((r) => r.path.contains('reviewSubmission'))
            .map((r) => '${r.method} ${r.path}')
            .toList(),
        [
          'GET /v1/apps/app-1/reviewSubmissions',
          'GET /v1/reviewSubmissions/rev-existing/items',
        ],
      );
      expect(
        requests
            .singleWhere((r) => r.path.endsWith('/rev-existing/items'))
            .query['include'],
        'appStoreVersion',
      );
    });

    test('does not rename a rejected version and refuses an in-flight '
        'submission for another version', () async {
      final requests = <String>[];
      var versionState = 'REJECTED';
      const submissionItemVersion = 'ver-other';
      final client = makeReleaseClient((req) async {
        requests.add('${req.method} ${req.uri.path}');
        if (req.method == 'GET' &&
            req.uri.path == '/v1/apps/app-1/appStoreVersions') {
          return _jsonResponse({
            'data': [
              {
                'type': 'appStoreVersions',
                'id': 'ver-rejected',
                'attributes': {
                  'versionString': '1.2.0',
                  'appVersionState': versionState,
                },
              },
            ],
          });
        }
        if (req.method == 'POST' && req.uri.path == '/v1/appStoreVersions') {
          return _jsonResponse({
            'data': {'type': 'appStoreVersions', 'id': 'ver-new'},
          }, status: 201);
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/apps/app-1/reviewSubmissions') {
          return _jsonResponse({
            'data': [
              {
                'type': 'reviewSubmissions',
                'id': 'rev-busy',
                'attributes': {'state': 'WAITING_FOR_REVIEW'},
              },
            ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/reviewSubmissions/rev-busy/items') {
          return _jsonResponse({
            'data': [
              {
                'type': 'reviewSubmissionItems',
                'id': 'item-1',
                'relationships': {
                  'appStoreVersion': {
                    'data': {
                      'type': 'appStoreVersions',
                      'id': submissionItemVersion,
                    },
                  },
                },
              },
            ],
          });
        }
        return _okResponse(req);
      });

      Future<AppStoreReleaseResult> run({bool submit = false}) =>
          client.prepareAppStoreRelease(
            makeContext(),
            appId: 'app-1',
            buildId: 'build-42',
            platform: ApplePlatform.ios,
            version: '2.0.0',
            options: AppStoreReleaseOptions(submitForReview: submit),
          );

      final res = await run();
      expect(res.createdVersion, isTrue);
      expect(res.appStoreVersionId, 'ver-new');
      expect(
        requests,
        isNot(contains('PATCH /v1/appStoreVersions/ver-rejected')),
      );

      // A draft in PREPARE_FOR_SUBMISSION is still repurposed.
      requests.clear();
      versionState = 'PREPARE_FOR_SUBMISSION';
      final reused = await run();
      expect(reused.appStoreVersionId, 'ver-rejected');
      expect(requests, contains('PATCH /v1/appStoreVersions/ver-rejected'));

      // Another version's WAITING_FOR_REVIEW submission is not ours.
      await expectLater(
        run(submit: true),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.taskFailed)
              .having((e) => e.message, 'message', contains('rev-busy')),
        ),
      );
      expect(requests, isNot(contains('PATCH /v1/reviewSubmissions/rev-busy')));
    });

    test('treats `data: null` like a 404 for a to-one resource that is not '
        'there', () async {
      // OpenAPI 4.6.1 gives `data` no null for these and documents 404;
      // JSON:API says null. Only a live call tells which Apple sends, so
      // both are handled and the null one is faked off-contract on purpose.
      final requests = <String>[];
      final client = makeReleaseClient(contract: false, (req) async {
        requests.add('${req.method} ${req.uri.path}');
        if (req.method == 'GET') {
          return _jsonResponse({'data': null});
        }
        return _okResponse(req);
      });
      await client.configureTestFlight(
        makeContext(),
        buildId: 'build-1',
        version: '1.0.0',
        options: const TestFlightOptions(distributeExternal: true),
      );
      expect(requests, [
        'GET /v1/builds/build-1/betaAppReviewSubmission',
        'POST /v1/betaAppReviewSubmissions',
      ]);
    });

    test('attaches the version again when Apple keeps its item in the '
        'submission as REMOVED', () async {
      // ReviewSubmissionItem.state has REMOVED (OpenAPI 4.6.1), and fastlane's
      // Spaceship::ConnectAPI::ReviewSubmission#active_review_items drops those
      // items: "Apple can retain an item's version linkage after removing it".
      final requests = <String>[];
      final client = makeReleaseClient((req) async {
        requests.add('${req.method} ${req.uri.path}');
        if (req.method == 'GET' &&
            req.uri.path == '/v1/apps/app-1/appStoreVersions') {
          return _jsonResponse({
            'data': [
              {
                'type': 'appStoreVersions',
                'id': 'ver-1',
                'attributes': {
                  'versionString': '2.0.0',
                  'appVersionState': 'PREPARE_FOR_SUBMISSION',
                },
              },
            ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/apps/app-1/reviewSubmissions') {
          return _jsonResponse({
            'data': [
              {
                'type': 'reviewSubmissions',
                'id': 'rev-1',
                'attributes': {'state': 'READY_FOR_REVIEW'},
              },
            ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/reviewSubmissions/rev-1/items') {
          return _jsonResponse({
            'data': [
              {
                'type': 'reviewSubmissionItems',
                'id': 'item-gone',
                'attributes': {'state': 'REMOVED'},
                'relationships': {
                  'appStoreVersion': {
                    'data': {'type': 'appStoreVersions', 'id': 'ver-1'},
                  },
                },
              },
            ],
          });
        }
        return _okResponse(req);
      });

      final result = await client.prepareAppStoreRelease(
        makeContext(),
        appId: 'app-1',
        buildId: 'build-1',
        platform: ApplePlatform.ios,
        version: '2.0.0',
        options: const AppStoreReleaseOptions(submitForReview: true),
      );

      expect(result.reviewSubmissionId, 'rev-1');
      expect(
        requests,
        containsAllInOrder([
          'GET /v1/reviewSubmissions/rev-1/items',
          'POST /v1/reviewSubmissionItems',
          'PATCH /v1/reviewSubmissions/rev-1',
        ]),
      );
    });
  });

  group('uploadToAppStore & appStoreUpload', () {
    test('refuses off macOS and rejects invalid artifacts or oversized notes '
        'BEFORE invoking xcrun altool', () async {
      final ipa = File(p.join(tempRoot.path, 'app.ipa'));
      _writeValidIpa(ipa);
      const iosApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        appleId: '123456789',
        ascApiKey: apiKeySpec,
      );

      // Off macOS
      expect(
        await uploadToAppStore(
          makeContext(),
          iosApp,
          artifactPath: ipa.path,
          host: ShipHost.fake(isLinux: true),
        ),
        ExitCode.invalidFile,
      );

      // Wrong extension (.pkg for iOS)
      final pkg = File(p.join(tempRoot.path, 'app.pkg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final commands = <_RecordedCmd>[];
      expect(
        await uploadToAppStore(
          makeContext(commands: commands),
          iosApp,
          artifactPath: pkg.path,
          host: ShipHost.fake(isMacOS: true),
        ),
        ExitCode.invalidFile,
      );
      expect(commands, isEmpty);

      // Oversized TestFlight release notes rejected BEFORE altool upload
      expect(
        await uploadToAppStore(
          makeContext(commands: commands),
          iosApp,
          artifactPath: ipa.path,
          version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
          testFlight: TestFlightOptions(
            releaseNotes: InlineReleaseNotes({
              'en-US': 'a' * (appStoreReleaseNotesMaxChars + 1),
            }),
          ),
          host: ShipHost.fake(isMacOS: true),
        ),
        ExitCode.invalidFile,
      );
      expect(
        commands.where((c) => c.argv.first == 'xcrun'),
        isEmpty,
        reason: 'must fail pre-flight before running xcrun altool',
      );
    });

    test(
      'uploads iOS .ipa and macOS .pkg with materialized .p8 via '
      'API_PRIVATE_KEYS_DIR and runs TestFlight + App Store continuation',
      () async {
        final ipa = File(p.join(tempRoot.path, 'app.ipa'));
        _writeValidIpa(ipa);

        final commands = <_RecordedCmd>[];
        String? capturedKeysDir;
        var p8ExistedDuringAltool = false;

        final ctx = makeContext(
          commands: commands,
          onRun: (argv, {env}) async {
            if (argv.first == 'xcrun') {
              capturedKeysDir = env?['API_PRIVATE_KEYS_DIR'];
              if (capturedKeysDir != null) {
                p8ExistedDuringAltool = File(
                  p.join(capturedKeysDir!, 'AuthKey_2X9R4HXF34.p8'),
                ).existsSync();
              }
            }
            return ExitCode.success;
          },
        );

        final httpCalls = <String>[];
        String? capturedBuildsPlatformFilter;
        Future<ShipHttpResponse> fakeTransport(ShipHttpRequest req) async {
          httpCalls.add('${req.method} ${req.uri.path}');
          if (req.method == 'GET' && req.uri.path == '/v1/apps') {
            return _jsonResponse({
              'data': [
                {'type': 'apps', 'id': '987654321'},
              ],
            });
          }
          if (req.method == 'GET' && req.uri.path == '/v1/builds') {
            capturedBuildsPlatformFilter =
                req.uri.queryParameters['filter[preReleaseVersion.platform]'];
            return _jsonResponse({
              'data': [
                {
                  'type': 'builds',
                  'id': 'build-99',
                  'attributes': {'version': '42', 'processingState': 'VALID'},
                },
              ],
            });
          }
          if (req.method == 'GET' &&
              req.uri.path == '/v1/builds/build-99/betaBuildLocalizations') {
            return _jsonResponse({'data': <Object?>[]});
          }
          if (req.method == 'GET' && req.uri.path == '/v1/betaGroups') {
            return _jsonResponse({
              'data': [
                {
                  'type': 'betaGroups',
                  'id': 'grp-1',
                  'attributes': {'name': 'QA'},
                },
              ],
            });
          }
          if (req.method == 'GET' &&
              req.uri.path == '/v1/apps/987654321/appStoreVersions') {
            return _jsonResponse({
              'data': [
                {
                  'type': 'appStoreVersions',
                  'id': 'ver-1',
                  'attributes': {'versionString': '1.2.3'},
                },
              ],
            });
          }
          if (req.method == 'GET' &&
              req.uri.path ==
                  '/v1/appStoreVersions/ver-1/appStoreVersionLocalizations') {
            return _jsonResponse({'data': <Object?>[]});
          }
          return _okResponse(req);
        }

        const iosApp = AppleApp(
          bundleId: 'com.example.app',
          teamId: 'TEAM123456',
          platform: ApplePlatform.ios,
          ascApiKey: apiKeySpec,
        );

        final verb = appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
          testFlight: const TestFlightOptions(
            betaGroups: ['QA'],
            usesNonExemptEncryption: false,
            releaseNotes: InlineReleaseNotes({'en-US': 'TestFlight notes'}),
            waits: [Duration.zero],
          ),
          appStoreRelease: const AppStoreReleaseOptions(
            releaseNotes: InlineReleaseNotes({'en-US': 'App Store notes'}),
            waits: [Duration.zero],
          ),
          transport: checkedAsc(fakeTransport),
          jwtSigner: _FakeJwtSigner(),
          sleep: (_) async {},
          host: ShipHost.fake(isMacOS: true),
        );

        expect(await verb(ctx), ExitCode.success);
        expect(p8ExistedDuringAltool, isTrue);
        expect(Directory(capturedKeysDir!).existsSync(), isFalse);

        final altoolCmd = commands.singleWhere((c) => c.argv.first == 'xcrun');
        expect(altoolCmd.argv, [
          'xcrun',
          'altool',
          '--upload-package',
          ipa.path,
          '-t',
          'ios',
          '--apple-id',
          '987654321',
          '--bundle-id',
          'com.example.app',
          '--bundle-short-version-string',
          '1.2.3',
          '--bundle-version',
          '42',
          '--apiKey',
          '2X9R4HXF34',
          '--apiIssuer',
          '69a6de70-1234-47e3-e053-5b8c7c11a4d1',
        ]);

        expect(httpCalls, contains('GET /v1/apps'));
        expect(httpCalls, contains('GET /v1/builds'));
        expect(capturedBuildsPlatformFilter, 'IOS');
        expect(httpCalls, contains('PATCH /v1/builds/build-99'));
        expect(
          httpCalls,
          contains('POST /v1/builds/build-99/relationships/betaGroups'),
        );
        expect(
          httpCalls,
          contains('PATCH /v1/appStoreVersions/ver-1/relationships/build'),
        );

        // macOS .pkg upload check
        final pkg = File(p.join(tempRoot.path, 'MyApp.pkg'))
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        final macCommands = <_RecordedCmd>[];
        const macApp = AppleApp(
          bundleId: 'com.example.mac',
          teamId: 'TEAM123456',
          platform: ApplePlatform.macos,
          appleId: '555555555',
          ascApiKey: apiKeySpec,
        );
        final macCode = await uploadToAppStore(
          makeContext(commands: macCommands),
          macApp,
          artifactPath: pkg.path,
          version: const AppVersion(versionName: '3.0.0', buildNumber: 10),
          host: ShipHost.fake(isMacOS: true),
        );
        expect(macCode, ExitCode.success);
        final macAltool = macCommands.singleWhere(
          (c) => c.argv.first == 'xcrun',
        );
        expect(
          macAltool.argv,
          containsAllInOrder([
            'xcrun',
            'altool',
            '--upload-package',
            pkg.path,
            '-t',
            'macos',
            '--apple-id',
            '555555555',
          ]),
        );
      },
    );

    test('preserves ExitCode.missingTool (3) when xcrun is missing', () async {
      final ipa = File(p.join(tempRoot.path, 'app.ipa'));
      _writeValidIpa(ipa);
      const iosApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        appleId: '123456789',
        ascApiKey: apiKeySpec,
      );

      final ctx = makeContext(
        onRun: (argv, {env}) async =>
            argv.first == 'xcrun' ? ExitCode.missingTool : ExitCode.success,
      );

      expect(
        await uploadToAppStore(
          ctx,
          iosApp,
          artifactPath: ipa.path,
          version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
          host: ShipHost.fake(isMacOS: true),
        ),
        ExitCode.missingTool,
      );
    });

    test('returns ExitCode.continuationFailed (4) if upload succeeds and ANY '
        'post-upload step fails without leaking secrets', () async {
      final ipa = File(p.join(tempRoot.path, 'app.ipa'));
      _writeValidIpa(ipa);
      const iosApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        appleId: '123456789',
        ascApiKey: apiKeySpec,
      );

      final logs = <String>[];
      final code = await uploadToAppStore(
        makeContext(logs: logs),
        iosApp,
        artifactPath: ipa.path,
        version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
        testFlight: const TestFlightOptions(
          betaGroups: ['grp-1'],
          waits: [Duration.zero],
        ),
        transport: checkedAsc((req) async {
          if (req.method == 'GET' && req.uri.path == '/v1/builds') {
            return _jsonResponse({
              'data': [
                {
                  'type': 'builds',
                  'id': 'build-42',
                  'attributes': {'version': '42', 'processingState': 'VALID'},
                },
              ],
            });
          }
          // Fail TestFlight group lookup after upload already succeeded!
          return _jsonResponse({
            'errors': [
              {
                'status': '403',
                'code': 'FORBIDDEN',
                'title': 'Not authorized',
                'detail': 'API key lacks TestFlight permission',
              },
            ],
          }, status: 403);
        }),
        jwtSigner: _FakeJwtSigner(),
        sleep: (_) async {},
        host: ShipHost.fake(isMacOS: true),
      );

      expect(code, ExitCode.continuationFailed);
      expect(logs.join('\n'), contains('upload succeeded'));
      expect(logs.join('\n'), isNot(contains('SECRET_KEY_BODY')));
    });

    test(
      'supports --upload-app and validateOnly (--validate-app, skipping '
      'release notes)',
      () async {
        final ipa = File(p.join(tempRoot.path, 'app.ipa'));
        _writeValidIpa(ipa);
        const iosApp = AppleApp(
          bundleId: 'com.example.app',
          teamId: 'TEAM123456',
          platform: ApplePlatform.ios,
          appleId: '123456789',
          ascApiKey: apiKeySpec,
        );

        final uploadAppCmds = <_RecordedCmd>[];
        expect(
          await uploadToAppStore(
            makeContext(commands: uploadAppCmds),
            iosApp,
            artifactPath: ipa.path,
            useUploadApp: true,
            host: ShipHost.fake(isMacOS: true),
          ),
          ExitCode.success,
        );
        expect(
          uploadAppCmds.singleWhere((c) => c.argv.first == 'xcrun').argv,
          containsAllInOrder([
            'xcrun',
            'altool',
            '--upload-app',
            '-f',
            ipa.path,
            '-t',
            'ios',
            '--apiKey',
            '2X9R4HXF34',
            '--apiIssuer',
            '69a6de70-1234-47e3-e053-5b8c7c11a4d1',
          ]),
        );

        // validateOnly MUST use --validate-app (never --validate-package) and
        // MUST skip loading release notes (so ChangelogReleaseNotes without
        // CHANGELOG.md does not fail pre-flight).
        final validateCmds = <_RecordedCmd>[];
        expect(
          await uploadToAppStore(
            makeContext(commands: validateCmds),
            iosApp,
            artifactPath: ipa.path,
            version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
            testFlight: const TestFlightOptions(
              releaseNotes: ChangelogReleaseNotes(),
            ),
            validateOnly: true,
            host: ShipHost.fake(isMacOS: true),
          ),
          ExitCode.success,
        );
        final validateArgv = validateCmds
            .singleWhere((c) => c.argv.first == 'xcrun')
            .argv;
        expect(validateArgv, [
          'xcrun',
          'altool',
          '--validate-app',
          '-f',
          ipa.path,
          '-t',
          'ios',
          '--apiKey',
          '2X9R4HXF34',
          '--apiIssuer',
          '69a6de70-1234-47e3-e053-5b8c7c11a4d1',
        ]);
        expect(validateArgv, isNot(contains('--validate-package')));
      },
    );
  });
}
