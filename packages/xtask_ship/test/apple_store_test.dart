import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/app_store/client.dart';
import 'package:xtask_ship/src/app_store/release.dart';
import 'package:xtask_ship/src/app_store/upload.dart';
import 'package:xtask_ship/src/apple/asc_auth.dart';
import 'package:xtask_ship/src/apple/asc_connection.dart';
import 'package:xtask_ship/src/apple/config.dart';
import 'package:xtask_ship/src/common/errors.dart';
import 'package:xtask_ship/src/common/http_transport.dart';
import 'package:xtask_ship/src/common/platform.dart';
import 'package:xtask_ship/src/common/release_notes.dart';
import 'package:xtask_ship/src/common/secret.dart';
import 'package:xtask_ship/src/common/version.dart';
import 'package:xtask_ship/src/zip/model.dart';

import 'contracts/asc/asc_contract.dart';
import 'support/jwt_signer.dart';
import 'support/verb_context.dart';
import 'support/zip_writer.dart';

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
  if (req.method == 'GET' &&
      segments.length == 2 &&
      segments.first == 'appStoreVersions') {
    return _jsonResponse({
      'data': _appVersion(segments[1], '1.0.0', 'READY_FOR_REVIEW'),
    });
  }
  if (req.method == 'GET' && segments.last == 'buildBetaDetail') {
    return _jsonResponse({
      'data': {
        'type': 'buildBetaDetails',
        'id': 'bbd-1',
        'attributes': {
          'internalBuildState': 'READY_FOR_BETA_TESTING',
          'externalBuildState': 'READY_FOR_BETA_SUBMISSION',
        },
      },
    });
  }
  final type = segments.length.isEven
      ? segments[segments.length - 2]
      : segments.last;
  return _jsonResponse({
    'data': {'type': type, 'id': 'ok'},
  }, status: req.method == 'POST' ? 201 : 200);
}

Map<String, Object?> _appVersion(String id, String version, String state) => {
  'type': 'appStoreVersions',
  'id': id,
  'attributes': {
    'versionString': version,
    'appVersionState': state,
    'platform': 'IOS',
  },
};

void _writeValidIpa(
  File file, {
  String bundleId = 'com.example.app',
  String shortVersion = '1.2.3',
  String bundleVersion = '42',
  String extraPlist = '',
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
  $extraPlist
</dict>
</plist>
''';
  writeZipFile(file, [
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
    String? Function(String name)? locate,
    Map<String, String> env = const {},
  }) => testContext(
    root: tempRoot.path,
    env: env,
    logs: logs,
    isInterrupted: isInterrupted,
    interrupted: interrupted,
    which: (name) => locate == null ? '/usr/bin/$name' : locate(name),
    script: (call) async {
      if (call.kind != VerbCallKind.run) {
        return answer();
      }
      final env = call.env.isEmpty ? null : call.env;
      commands?.add((argv: List<String>.from(call.argv), env: env));
      final code = await onRun?.call(call.argv, env: env);
      return answer(exitCode: code ?? ExitCode.success);
    },
  );

  AppStoreConnectReleaseClient makeReleaseClient(
    ShipHttpTransport transport, {
    bool contract = true,
  }) => AppStoreConnectReleaseClient(
    AscApiClient(
      key: resolvedKey,
      transport: contract ? checkedAsc(transport) : transport,
      signer: FakeJwtSigner(),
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
          releaseNotes: InlineReleaseNotes({
            'en-US': 'Bug fixes',
            'de-DE': 'Fehlerbehebungen',
          }),
          betaGroups: ['Internal QA', 'grp-external'],
          distributeExternal: true,
        ),
      );

      expect(requests.map((r) => '${r.method} ${r.path}').toList(), [
        'GET /v1/builds/build-42/betaBuildLocalizations',
        'POST /v1/betaBuildLocalizations', // de-DE (sorted first)
        'PATCH /v1/betaBuildLocalizations/loc-en', // en-US (existing)
        'GET /v1/betaGroups',
        'POST /v1/builds/build-42/relationships/betaGroups',
        'GET /v1/builds/build-42/betaAppReviewSubmission',
        'POST /v1/betaAppReviewSubmissions',
      ]);

      final attachBody = requests[4].body! as Map<String, Object?>;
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
          // The app has an older version already: not a first release.
          return _jsonResponse({
            'data':
                req.uri.queryParameters.containsKey('filter[appVersionState]')
                ? <Object?>[]
                : [
                    _appVersion('ver-old', '1.0.0', 'READY_FOR_DISTRIBUTION'),
                    _appVersion('ver-100', '2.0.0', 'PREPARE_FOR_SUBMISSION'),
                  ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/appStoreVersions/ver-100') {
          return _jsonResponse({
            'data': _appVersion('ver-100', '2.0.0', 'READY_FOR_REVIEW'),
          });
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
        'METADATA_REJECTED,INVALID_BINARY,READY_FOR_REVIEW,'
        'WAITING_FOR_REVIEW,IN_REVIEW,WAITING_FOR_EXPORT_COMPLIANCE,ACCEPTED,'
        'PENDING_APPLE_RELEASE,PENDING_DEVELOPER_RELEASE,'
        'PROCESSING_FOR_DISTRIBUTION,READY_FOR_DISTRIBUTION,'
        'REPLACED_WITH_NEW_VERSION',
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
      // Submitted only after the version reported READY_FOR_REVIEW.
      final order = requests.map((r) => '${r.method} ${r.path}').toList();
      expect(
        order.indexOf('GET /v1/appStoreVersions/ver-100'),
        lessThan(order.indexOf('PATCH /v1/reviewSubmissions/rev-55')),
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
              if (!req.uri.queryParameters.containsKey(
                'filter[appVersionState]',
              ))
                _appVersion('ver-old', '1.0.0', 'READY_FOR_DISTRIBUTION'),
              _appVersion('ver-existing', '1.9.0', 'PREPARE_FOR_SUBMISSION'),
            ],
          });
        }
        if (req.method == 'GET' &&
            req.uri.path == '/v1/appStoreVersions/ver-existing') {
          return _jsonResponse({
            'data': _appVersion('ver-existing', '2.0.0', 'READY_FOR_REVIEW'),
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

    group('export compliance', () {
      ShipHttpResponse buildResponse(bool? answer) => _jsonResponse({
        'data': {
          'type': 'builds',
          'id': 'build-7',
          'attributes': {
            'version': '7',
            'processingState': 'VALID',
            'usesNonExemptEncryption': ?answer,
          },
        },
      });

      ShipHttpResponse detail(String external) => _jsonResponse({
        'data': {
          'type': 'buildBetaDetails',
          'id': 'bbd-1',
          'attributes': {
            'internalBuildState': 'READY_FOR_BETA_TESTING',
            'externalBuildState': external,
          },
        },
      });

      test('answers an unanswered build, then waits until it no longer '
          'misses compliance', () async {
        final requests = <String>[];
        Object? patched;
        var detailReads = 0;
        final client = makeReleaseClient((req) async {
          requests.add('${req.method} ${req.uri.path}');
          if (req.method == 'GET' && req.uri.path == '/v1/builds/build-7') {
            return buildResponse(null);
          }
          if (req.method == 'PATCH') {
            patched = jsonDecode(utf8.decode(req.bodyBytes!));
          }
          if (req.uri.path == '/v1/builds/build-7/buildBetaDetail') {
            return detail(
              ++detailReads < 3
                  ? 'MISSING_EXPORT_COMPLIANCE'
                  : 'READY_FOR_BETA_SUBMISSION',
            );
          }
          return _okResponse(req);
        });

        await client.ensureExportCompliance(
          makeContext(),
          buildId: 'build-7',
          answer: false,
          required: true,
          waits: const [Duration.zero, Duration.zero, Duration.zero],
        );

        expect(requests, [
          'GET /v1/builds/build-7',
          'PATCH /v1/builds/build-7',
          'GET /v1/builds/build-7/buildBetaDetail',
          'GET /v1/builds/build-7/buildBetaDetail',
          'GET /v1/builds/build-7/buildBetaDetail',
        ]);
        expect(
          ((patched! as Map<String, Object?>)['data']!
              as Map<String, Object?>)['attributes'],
          {'usesNonExemptEncryption': false},
        );
      });

      test('times out when the build keeps missing compliance', () async {
        final client = makeReleaseClient((req) async {
          if (req.uri.path == '/v1/builds/build-7') {
            return buildResponse(null);
          }
          if (req.uri.path == '/v1/builds/build-7/buildBetaDetail') {
            return detail('MISSING_EXPORT_COMPLIANCE');
          }
          return _okResponse(req);
        });
        await expectLater(
          client.ensureExportCompliance(
            makeContext(),
            buildId: 'build-7',
            answer: true,
            required: true,
            waits: const [Duration.zero, Duration.zero],
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.message,
              'message',
              contains('export compliance'),
            ),
          ),
        );
      });

      test('keeps the answer the build already has and logs the '
          'difference', () async {
        final requests = <String>[];
        final logs = <String>[];
        final client = makeReleaseClient((req) async {
          requests.add('${req.method} ${req.uri.path}');
          return buildResponse(true);
        });
        await client.ensureExportCompliance(
          makeContext(logs: logs),
          buildId: 'build-7',
          answer: false,
          required: true,
        );
        expect(requests, ['GET /v1/builds/build-7']);
        expect(logs.join('\n'), contains('usesNonExemptEncryption=true'));
        expect(logs.join('\n'), contains('keeping it'));
      });

      test('fails naming the Info.plist key when a required answer is '
          'missing, and never invents one', () async {
        final requests = <String>[];
        final client = makeReleaseClient((req) async {
          requests.add('${req.method} ${req.uri.path}');
          return buildResponse(null);
        });
        await expectLater(
          client.ensureExportCompliance(
            makeContext(),
            buildId: 'build-7',
            answer: null,
            required: true,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.message,
              'message',
              contains('ITSAppUsesNonExemptEncryption'),
            ),
          ),
        );
        expect(requests, ['GET /v1/builds/build-7'], reason: 'no PATCH');

        // Not required and no answer: nothing is read or written.
        requests.clear();
        await client.ensureExportCompliance(
          makeContext(),
          buildId: 'build-7',
          answer: null,
          required: false,
        );
        expect(requests, isEmpty);
      });
    });

    group('rerun and submission', () {
      /// A fake where the app has [versions] and the version list answers
      /// them; `GET /appStoreVersions/{id}` answers [versionStates] in turn.
      ({
        ShipHttpTransport transport,
        List<String> requests,
        List<String> versionReads,
      })
      fake({
        required List<Map<String, Object?>> versions,
        List<String> versionStates = const ['READY_FOR_REVIEW'],
        String? linkedBuild,
        int totalVersions = 2,
      }) {
        final requests = <String>[];
        final versionReads = <String>[];
        var read = 0;
        return (
          requests: requests,
          versionReads: versionReads,
          transport: (req) async {
            requests.add('${req.method} ${req.uri.path}');
            final path = req.uri.path;
            if (req.method == 'GET' &&
                path == '/v1/apps/app-1/appStoreVersions') {
              return _jsonResponse({
                'data':
                    req.uri.queryParameters.containsKey(
                      'filter[appVersionState]',
                    )
                    ? versions
                    : [
                        for (var i = 0; i < totalVersions; i++)
                          _appVersion(
                            'v$i',
                            '0.$i.0',
                            'READY_FOR_DISTRIBUTION',
                          ),
                      ],
              });
            }
            if (req.method == 'GET' && path == '/v1/appStoreVersions/ver-1') {
              final state =
                  versionStates[read < versionStates.length
                      ? read
                      : versionStates.length - 1];
              read++;
              versionReads.add(state);
              return _jsonResponse({
                'data': _appVersion('ver-1', '2.0.0', state),
              });
            }
            if (req.method == 'GET' &&
                path == '/v1/appStoreVersions/ver-1/relationships/build') {
              return _jsonResponse({
                'data': linkedBuild == null
                    ? null
                    : {'type': 'builds', 'id': linkedBuild},
              });
            }
            if (req.method == 'GET' &&
                path == '/v1/apps/app-1/reviewSubmissions') {
              return _jsonResponse({'data': <Object?>[]});
            }
            if (req.method == 'POST' && path == '/v1/reviewSubmissions') {
              return _jsonResponse({
                'data': {'type': 'reviewSubmissions', 'id': 'rev-1'},
              }, status: 201);
            }
            return _okResponse(req);
          },
        );
      }

      Future<AppStoreReleaseResult> prepare(
        AppStoreConnectReleaseClient client, {
        VerbContext? context,
        AppStoreReleaseOptions options = const AppStoreReleaseOptions(
          submitForReview: true,
          readyForReviewWaits: [Duration.zero, Duration.zero, Duration.zero],
        ),
        Future<void> Function(Duration)? sleep,
      }) => client.prepareAppStoreRelease(
        context ?? makeContext(),
        appId: 'app-1',
        buildId: 'build-1',
        platform: ApplePlatform.ios,
        version: '2.0.0',
        options: options,
        sleep: sleep,
      );

      test('reuses a READY_FOR_REVIEW draft instead of creating a second '
          'version with the same string', () async {
        final f = fake(
          versions: [_appVersion('ver-1', '2.0.0', 'READY_FOR_REVIEW')],
        );
        final result = await prepare(makeReleaseClient(f.transport));
        expect(result.appStoreVersionId, 'ver-1');
        expect(result.createdVersion, isFalse);
        expect(result.alreadySubmitted, isFalse);
        expect(f.requests, isNot(contains('POST /v1/appStoreVersions')));
        expect(f.requests, contains('PATCH /v1/reviewSubmissions/rev-1'));
      });

      test('reports a version already waiting for review with this build '
          'and changes nothing', () async {
        for (final state in ['WAITING_FOR_REVIEW', 'IN_REVIEW']) {
          final logs = <String>[];
          final f = fake(
            versions: [_appVersion('ver-1', '2.0.0', state)],
            linkedBuild: 'build-1',
          );
          final result = await prepare(
            makeReleaseClient(f.transport),
            context: makeContext(logs: logs),
          );
          expect(result.alreadySubmitted, isTrue, reason: state);
          expect(result.appStoreVersionId, 'ver-1');
          expect(
            f.requests.where((r) => !r.startsWith('GET ')),
            isEmpty,
            reason: '$state: no write',
          );
          expect(logs.join('\n'), contains('already $state'));
        }
      });

      test('refuses a version in review with a different build', () async {
        final f = fake(
          versions: [_appVersion('ver-1', '2.0.0', 'IN_REVIEW')],
          linkedBuild: 'build-OTHER',
        );
        await expectLater(
          prepare(makeReleaseClient(f.transport)),
          throwsA(
            isA<ShipException>().having(
              (e) => e.message,
              'message',
              allOf(contains('IN_REVIEW'), contains('build-OTHER')),
            ),
          ),
        );
        expect(f.requests.where((r) => !r.startsWith('GET ')), isEmpty);
      });

      test('waits for READY_FOR_REVIEW before submitting', () async {
        final f = fake(
          versions: [_appVersion('ver-1', '2.0.0', 'PREPARE_FOR_SUBMISSION')],
          versionStates: const [
            'PREPARE_FOR_SUBMISSION',
            'PREPARE_FOR_SUBMISSION',
            'READY_FOR_REVIEW',
          ],
        );
        final sleeps = <Duration>[];
        await prepare(
          makeReleaseClient(f.transport),
          options: const AppStoreReleaseOptions(
            submitForReview: true,
            readyForReviewWaits: [
              Duration.zero,
              Duration(seconds: 15),
              Duration(seconds: 15),
            ],
          ),
          sleep: (d) async => sleeps.add(d),
        );
        expect(f.versionReads, [
          'PREPARE_FOR_SUBMISSION',
          'PREPARE_FOR_SUBMISSION',
          'READY_FOR_REVIEW',
        ]);
        expect(sleeps.where((d) => d > Duration.zero), [
          const Duration(seconds: 15),
          const Duration(seconds: 15),
        ]);
        expect(
          f.requests.lastIndexOf('GET /v1/appStoreVersions/ver-1'),
          lessThan(f.requests.indexOf('PATCH /v1/reviewSubmissions/rev-1')),
        );
      });

      test('logs the timeout and submits anyway when the version never '
          'reaches READY_FOR_REVIEW', () async {
        final f = fake(
          versions: [_appVersion('ver-1', '2.0.0', 'PREPARE_FOR_SUBMISSION')],
          versionStates: const ['PREPARE_FOR_SUBMISSION'],
        );
        final logs = <String>[];
        final result = await prepare(
          makeReleaseClient(f.transport),
          context: makeContext(logs: logs),
        );
        expect(result.reviewSubmissionId, 'rev-1');
        expect(f.requests, contains('PATCH /v1/reviewSubmissions/rev-1'));
        expect(logs.join('\n'), contains('submitting anyway'));
      });

      test('skips "What\'s New" for the first version of an app and says '
          'so', () async {
        final f = fake(
          versions: [_appVersion('ver-1', '2.0.0', 'PREPARE_FOR_SUBMISSION')],
          totalVersions: 1,
        );
        final logs = <String>[];
        await prepare(
          makeReleaseClient(f.transport),
          context: makeContext(logs: logs),
          options: const AppStoreReleaseOptions(
            releaseNotes: InlineReleaseNotes({'en-US': 'Hello'}),
          ),
        );
        expect(
          f.requests.where((r) => r.contains('appStoreVersionLocalizations')),
          isEmpty,
        );
        expect(logs.join('\n'), contains('first version'));
      });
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
        await appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          host: ShipHost.fake(isLinux: true),
        )(makeContext()),
        ExitCode.invalidFile,
      );

      // Wrong extension (.pkg for iOS)
      final pkg = File(p.join(tempRoot.path, 'app.pkg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final commands = <_RecordedCmd>[];
      expect(
        await appStoreUpload(
          iosApp,
          artifactPath: pkg.path,
          host: ShipHost.fake(isMacOS: true),
        )(makeContext(commands: commands)),
        ExitCode.invalidFile,
      );
      expect(commands, isEmpty);

      // Oversized TestFlight release notes rejected BEFORE altool upload
      expect(
        await appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
          testFlight: TestFlightOptions(
            releaseNotes: InlineReleaseNotes({
              'en-US': 'a' * (appStoreReleaseNotesMaxChars + 1),
            }),
          ),
          host: ShipHost.fake(isMacOS: true),
        )(makeContext(commands: commands)),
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
                {
                  'type': 'apps',
                  'id': '987654321',
                  'attributes': {'bundleId': 'com.example.app'},
                },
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
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: checkedAsc(fakeTransport),
            jwtSigner: FakeJwtSigner(),
            sleep: (_) async {},
          ),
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
        final macCode = await appStoreUpload(
          macApp,
          artifactPath: pkg.path,
          version: const AppVersion(versionName: '3.0.0', buildNumber: 10),
          host: ShipHost.fake(isMacOS: true),
        )(makeContext(commands: macCommands));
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
        await appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
          host: ShipHost.fake(isMacOS: true),
        )(ctx),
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
      final code = await appStoreUpload(
        iosApp,
        artifactPath: ipa.path,
        version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
        testFlight: const TestFlightOptions(
          betaGroups: ['grp-1'],
          waits: [Duration.zero],
        ),
        host: ShipHost.fake(isMacOS: true),
        connection: AscConnection(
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
          jwtSigner: FakeJwtSigner(),
          sleep: (_) async {},
        ),
      )(makeContext(logs: logs));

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
          await appStoreUpload(
            iosApp,
            artifactPath: ipa.path,
            useUploadApp: true,
            host: ShipHost.fake(isMacOS: true),
          )(makeContext(commands: uploadAppCmds)),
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
          await appStoreUpload(
            iosApp,
            artifactPath: ipa.path,
            version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
            testFlight: const TestFlightOptions(
              releaseNotes: ChangelogReleaseNotes(),
            ),
            validateOnly: true,
            host: ShipHost.fake(isMacOS: true),
          )(makeContext(commands: validateCmds)),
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

    group('export compliance before and after the upload', () {
      const iosApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        appleId: '123456789',
        ascApiKey: apiKeySpec,
      );
      const version = AppVersion(versionName: '1.2.3', buildNumber: 42);

      File ipaWith(String extraPlist) {
        final file = File(p.join(tempRoot.path, 'enc.ipa'));
        _writeValidIpa(file, extraPlist: extraPlist);
        return file;
      }

      ShipHttpTransport ascFake({
        required List<String> calls,
        bool? buildAnswer,
        List<String>? patchBodies,
        String processingState = 'VALID',
      }) {
        var detailReads = 0;
        var patched = false;
        return checkedAsc((req) async {
          calls.add('${req.method} ${req.uri.path}');
          final path = req.uri.path;
          Map<String, Object?> build() => {
            'type': 'builds',
            'id': 'build-42',
            'attributes': {
              'version': '42',
              'processingState': processingState,
              'usesNonExemptEncryption':
                  ?(buildAnswer ?? (patched ? false : null)),
            },
          };
          if (req.method == 'GET' && path == '/v1/builds') {
            return _jsonResponse({
              'data': [build()],
            });
          }
          if (req.method == 'GET' && path == '/v1/builds/build-42') {
            return _jsonResponse({'data': build()});
          }
          if (req.method == 'PATCH' && path == '/v1/builds/build-42') {
            patched = true;
            patchBodies?.add(utf8.decode(req.bodyBytes!));
            return _okResponse(req);
          }
          if (path == '/v1/builds/build-42/buildBetaDetail') {
            return _jsonResponse({
              'data': {
                'type': 'buildBetaDetails',
                'id': 'bbd-1',
                'attributes': {
                  'externalBuildState': ++detailReads < 2
                      ? 'MISSING_EXPORT_COMPLIANCE'
                      : 'READY_FOR_BETA_SUBMISSION',
                },
              },
            });
          }
          if (path == '/v1/builds/build-42/betaAppReviewSubmission') {
            return _notFound();
          }
          return _okResponse(req);
        });
      }

      test(
        'refuses an .ipa without ITSAppUsesNonExemptEncryption and without '
        'an option BEFORE uploading, for review and external testers',
        () async {
          final ipa = ipaWith('');
          for (final submit in [true, false]) {
            final commands = <_RecordedCmd>[];
            final logs = <String>[];
            var http = 0;
            final code = await appStoreUpload(
              iosApp,
              artifactPath: ipa.path,
              version: version,
              testFlight: submit
                  ? null
                  : const TestFlightOptions(distributeExternal: true),
              appStoreRelease: submit
                  ? const AppStoreReleaseOptions(submitForReview: true)
                  : null,
              host: ShipHost.fake(isMacOS: true),
              connection: AscConnection(
                transport: (_) async {
                  http++;
                  return _jsonResponse({'data': <Object?>[]});
                },
                jwtSigner: FakeJwtSigner(),
              ),
            )(makeContext(commands: commands, logs: logs));
            expect(code, ExitCode.invalidFile, reason: 'submit=$submit');
            expect(commands, isEmpty, reason: 'no altool');
            expect(http, 0);
            expect(logs.join('\n'), contains('ITSAppUsesNonExemptEncryption'));
            expect(logs.join('\n'), contains('usesNonExemptEncryption'));
          }
        },
      );

      test('uploads when the option answers, and sets the answer on an '
          'unanswered build, waiting for compliance to clear', () async {
        final ipa = ipaWith('');
        final commands = <_RecordedCmd>[];
        final calls = <String>[];
        final patches = <String>[];
        final code = await appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          version: version,
          testFlight: const TestFlightOptions(
            distributeExternal: true,
            usesNonExemptEncryption: false,
            waits: [Duration.zero, Duration.zero],
          ),
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: ascFake(calls: calls, patchBodies: patches),
            jwtSigner: FakeJwtSigner(),
            sleep: (_) async {},
          ),
        )(makeContext(commands: commands));
        expect(code, ExitCode.success);
        expect(commands.where((c) => c.argv.first == 'xcrun'), hasLength(1));
        expect(patches, hasLength(1));
        expect(patches.single, contains('"usesNonExemptEncryption":false'));
        expect(
          calls.where((c) => c.endsWith('buildBetaDetail')),
          hasLength(2),
        );
      });

      test('uploads without an option when Info.plist answers, and leaves '
          'the build alone', () async {
        final ipa = ipaWith(
          '<key>ITSAppUsesNonExemptEncryption</key><false/>',
        );
        final calls = <String>[];
        final code = await appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          version: version,
          testFlight: const TestFlightOptions(
            distributeExternal: true,
            waits: [Duration.zero],
          ),
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: ascFake(calls: calls, buildAnswer: false),
            jwtSigner: FakeJwtSigner(),
            sleep: (_) async {},
          ),
        )(makeContext());
        expect(code, ExitCode.success);
        expect(calls.where((c) => c.startsWith('PATCH')), isEmpty);
      });

      test(
        'without waiting for processing, an Info.plist answer is not '
        'taken for a missing one while the build is still processing',
        () async {
          final ipa = ipaWith(
            '<key>ITSAppUsesNonExemptEncryption</key><false/>',
          );
          final calls = <String>[];
          final code = await appStoreUpload(
            iosApp,
            artifactPath: ipa.path,
            version: version,
            testFlight: const TestFlightOptions(
              distributeExternal: true,
              waitForProcessing: false,
            ),
            host: ShipHost.fake(isMacOS: true),
            connection: AscConnection(
              transport: ascFake(calls: calls, processingState: 'PROCESSING'),
              jwtSigner: FakeJwtSigner(),
              sleep: (_) async {},
            ),
          )(makeContext());
          expect(code, ExitCode.success);
          expect(calls.where((c) => c.startsWith('PATCH')), isEmpty);
        },
      );

      test('an Info.plist answer stands even when the processed build does '
          'not show it through the API', () async {
        final ipa = ipaWith('<key>ITSAppUsesNonExemptEncryption</key><true/>');
        final calls = <String>[];
        final code = await appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          version: version,
          testFlight: const TestFlightOptions(
            distributeExternal: true,
            waits: [Duration.zero],
          ),
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: ascFake(calls: calls),
            jwtSigner: FakeJwtSigner(),
            sleep: (_) async {},
          ),
        )(makeContext());
        expect(code, ExitCode.success);
        expect(calls, isNot(contains('PATCH /v1/builds/build-42')));
      });

      test('without waiting for processing, a .pkg build still processing is '
          'not checked yet, and the log says so', () async {
        final pkg = File(p.join(tempRoot.path, 'app.pkg'))
          ..writeAsBytesSync([1, 2, 3]);
        const macApp = AppleApp(
          bundleId: 'com.example.app',
          teamId: 'TEAM123456',
          platform: ApplePlatform.macos,
          appleId: '123456789',
          ascApiKey: apiKeySpec,
        );
        final logs = <String>[];
        final calls = <String>[];
        final code = await appStoreUpload(
          macApp,
          artifactPath: pkg.path,
          version: version,
          testFlight: const TestFlightOptions(
            distributeExternal: true,
            waitForProcessing: false,
          ),
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: ascFake(calls: calls, processingState: 'PROCESSING'),
            jwtSigner: FakeJwtSigner(),
            sleep: (_) async {},
          ),
        )(makeContext(logs: logs));
        expect(code, ExitCode.success);
        expect(calls.where((c) => c.startsWith('PATCH')), isEmpty);
        expect(
          logs.join('\n'),
          allOf(contains('PROCESSING'), contains('export-compliance')),
        );
      });

      test('for a .pkg the answer is only checked after the upload: exit 4 '
          'naming the key', () async {
        final pkg = File(p.join(tempRoot.path, 'app.pkg'))
          ..writeAsBytesSync([1, 2, 3]);
        const macApp = AppleApp(
          bundleId: 'com.example.app',
          teamId: 'TEAM123456',
          platform: ApplePlatform.macos,
          appleId: '123456789',
          ascApiKey: apiKeySpec,
        );
        final commands = <_RecordedCmd>[];
        final logs = <String>[];
        final code = await appStoreUpload(
          macApp,
          artifactPath: pkg.path,
          version: version,
          appStoreRelease: const AppStoreReleaseOptions(
            submitForReview: true,
            waits: [Duration.zero],
          ),
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: ascFake(calls: <String>[]),
            jwtSigner: FakeJwtSigner(),
            sleep: (_) async {},
          ),
        )(makeContext(commands: commands, logs: logs));
        expect(code, ExitCode.continuationFailed);
        expect(commands.where((c) => c.argv.first == 'xcrun'), hasLength(1));
        expect(logs.join('\n'), contains('ITSAppUsesNonExemptEncryption'));
      });
    });

    group('the app is looked up by its exact bundle id', () {
      const iosApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        ascApiKey: apiKeySpec,
      );

      Map<String, Object?> ascApp(String id, String bundleId) => {
        'type': 'apps',
        'id': id,
        'attributes': {'bundleId': bundleId},
      };

      Future<int> upload(
        ShipHttpTransport transport, {
        required List<_RecordedCmd> commands,
        required List<String> logs,
      }) {
        final ipa = File(p.join(tempRoot.path, 'app.ipa'));
        _writeValidIpa(ipa);
        return appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
          testFlight: const TestFlightOptions(waits: [Duration.zero]),
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: checkedAsc(transport),
            jwtSigner: FakeJwtSigner(),
            sleep: (_) async {},
          ),
        )(makeContext(commands: commands, logs: logs));
      }

      test(
        'takes the exact match over a longer id, on a later page too',
        () async {
          final commands = <_RecordedCmd>[];
          final code = await upload(
            (req) async {
              if (req.uri.path == '/v1/apps') {
                if (req.uri.queryParameters['cursor'] == null) {
                  return _jsonResponse({
                    'data': [ascApp('111', 'com.example.app.dev')],
                    'links': {
                      'next':
                          'https://api.appstoreconnect.apple.com/v1/apps?cursor=2',
                    },
                  });
                }
                return _jsonResponse({
                  'data': [ascApp('222', 'com.example.app')],
                });
              }
              return _jsonResponse({
                'data': [
                  {
                    'type': 'builds',
                    'id': 'build-42',
                    'attributes': {'version': '42', 'processingState': 'VALID'},
                  },
                ],
              });
            },
            commands: commands,
            logs: [],
          );
          expect(code, ExitCode.success);
          expect(
            commands.singleWhere((c) => c.argv.first == 'xcrun').argv,
            containsAllInOrder(['--apple-id', '222']),
          );
        },
      );

      test('refuses before the upload when no app matches exactly', () async {
        final commands = <_RecordedCmd>[];
        final logs = <String>[];
        final code = await upload(
          (req) async => _jsonResponse({
            'data': [ascApp('111', 'com.example.app.dev')],
          }),
          commands: commands,
          logs: logs,
        );
        expect(code, ExitCode.invalidFile);
        expect(commands.where((c) => c.argv.first == 'xcrun'), isEmpty);
        expect(
          logs.join('\n'),
          allOf(contains('`com.example.app`'), contains('AppleApp.appleId')),
        );
      });
    });

    group('without waiting for processing', () {
      const iosApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        appleId: '123456789',
        ascApiKey: apiKeySpec,
      );

      /// Lists the build, still processing, from the read number [visibleAt].
      ShipHttpTransport builds(List<String> calls, {required int visibleAt}) {
        var reads = 0;
        return checkedAsc((req) async {
          calls.add('${req.method} ${req.uri.path}');
          return _jsonResponse({
            'data': [
              if (++reads >= visibleAt)
                {
                  'type': 'builds',
                  'id': 'build-42',
                  'attributes': {
                    'version': '42',
                    'processingState': 'PROCESSING',
                  },
                },
            ],
          });
        });
      }

      Future<int> upload(
        VerbContext context,
        ShipHttpTransport transport, {
        Future<void> Function(Duration)? sleep,
      }) {
        final ipa = File(p.join(tempRoot.path, 'app.ipa'));
        _writeValidIpa(ipa);
        return appStoreUpload(
          iosApp,
          artifactPath: ipa.path,
          version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
          testFlight: const TestFlightOptions(
            waitForProcessing: false,
            waits: [Duration.zero, Duration.zero, Duration.zero],
          ),
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: transport,
            jwtSigner: FakeJwtSigner(),
            sleep: sleep ?? (_) async {},
          ),
        )(context);
      }

      test('waits for the build to show up, not for it to be VALID', () async {
        final calls = <String>[];
        final code = await upload(makeContext(), builds(calls, visibleAt: 3));
        expect(code, ExitCode.success);
        expect(calls.where((c) => c == 'GET /v1/builds'), hasLength(3));
      });

      test('answers 4 and says the upload happened when the build never '
          'shows up', () async {
        final logs = <String>[];
        final calls = <String>[];
        final code = await upload(
          makeContext(logs: logs),
          builds(calls, visibleAt: 100),
        );
        expect(code, ExitCode.continuationFailed);
        expect(calls.where((c) => c == 'GET /v1/builds'), hasLength(3));
        expect(
          logs.join('\n'),
          allOf(
            contains('upload succeeded'),
            contains('timed out waiting for build 1.2.3 (42) to appear'),
            contains('finish'),
          ),
        );
      });

      test('answers 4 when interrupted while waiting', () async {
        var interrupted = false;
        final logs = <String>[];
        final calls = <String>[];
        final transport = builds(calls, visibleAt: 100);
        final code = await upload(
          makeContext(logs: logs, isInterrupted: () => interrupted),
          (req) async {
            final response = await transport(req);
            interrupted = true;
            return response;
          },
        );
        expect(code, ExitCode.continuationFailed);
        expect(calls, hasLength(1));
        expect(
          logs.join('\n'),
          allOf(contains('upload succeeded'), contains('interrupted')),
        );
      });
    });

    group('skipUploadIfPresent', () {
      const version = AppVersion(versionName: '1.2.3', buildNumber: 42);
      const app = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        appleId: '123456789',
        ascApiKey: apiKeySpec,
      );

      Map<String, Object?> build(String state, {bool expired = false}) => {
        'type': 'builds',
        'id': 'build-42',
        'attributes': {
          'version': '42',
          'processingState': state,
          'expired': expired,
          'usesNonExemptEncryption': false,
        },
      };

      /// What App Store Connect lists for the build, one list per read; the
      /// last one stays. Every request is recorded in [calls].
      ShipHttpTransport asc(
        List<String> calls, {
        List<List<Map<String, Object?>>>? reads,
        List<Uri>? buildQueries,
        List<Map<String, Object?>> versions = const [],
        String linkedBuild = 'build-42',
        bool refuseGroups = false,
      }) {
        var read = 0;
        final listed =
            reads ??
            [
              [build('VALID')],
            ];
        return checkedAsc((req) async {
          final path = req.uri.path;
          calls.add('${req.method} $path');
          if (req.method == 'GET' && path == '/v1/builds') {
            buildQueries?.add(req.uri);
            return _jsonResponse({
              'data': listed[read < listed.length ? read++ : read - 1],
            });
          }
          if (req.method == 'GET' && path == '/v1/betaGroups') {
            if (refuseGroups) {
              return _jsonResponse({
                'errors': [
                  {
                    'status': '403',
                    'code': 'FORBIDDEN',
                    'title': 'No',
                    'detail': 'No',
                  },
                ],
              }, status: 403);
            }
            return _jsonResponse({
              'data': [
                {
                  'type': 'betaGroups',
                  'id': 'grp-1',
                  'attributes': {'name': 'Testers'},
                },
              ],
            });
          }
          if (req.method == 'GET' &&
              path == '/v1/apps/123456789/appStoreVersions') {
            return _jsonResponse({'data': versions});
          }
          if (req.method == 'GET' && path.endsWith('/relationships/build')) {
            return _jsonResponse({
              'data': {'type': 'builds', 'id': linkedBuild},
            });
          }
          if (req.method == 'GET' && path.endsWith('/reviewSubmissions')) {
            return _jsonResponse({'data': <Object?>[]});
          }
          return _okResponse(req);
        });
      }

      Future<int> run(
        ShipHttpTransport transport, {
        required List<String> logs,
        required List<_RecordedCmd> commands,
        TestFlightOptions? testFlight,
        AppStoreReleaseOptions? appStoreRelease,
        bool skip = true,
        bool validateOnly = false,
        int altoolExit = ExitCode.success,
      }) {
        final ipa = File(p.join(tempRoot.path, 'app.ipa'));
        _writeValidIpa(ipa);
        return appStoreUpload(
          app,
          artifactPath: ipa.path,
          version: version,
          testFlight: testFlight,
          appStoreRelease: appStoreRelease,
          skipUploadIfPresent: skip,
          validateOnly: validateOnly,
          host: ShipHost.fake(isMacOS: true),
          connection: AscConnection(
            transport: transport,
            jwtSigner: FakeJwtSigner(),
            sleep: (_) async {},
          ),
        )(
          makeContext(
            logs: logs,
            commands: commands,
            onRun: (argv, {env}) async =>
                argv.first == 'xcrun' ? altoolExit : ExitCode.success,
          ),
        );
      }

      const testers = TestFlightOptions(
        betaGroups: ['Testers'],
        waits: [Duration.zero, Duration.zero],
      );
      const release = AppStoreReleaseOptions(
        submitForReview: true,
        usesNonExemptEncryption: false,
        waits: [Duration.zero],
        readyForReviewWaits: [Duration.zero],
      );

      bool uploaded(List<_RecordedCmd> commands) =>
          commands.any((c) => c.argv.first == 'xcrun');

      test('skips the upload of a build App Store Connect has, and does the '
          'TestFlight steps', () async {
        final calls = <String>[];
        final logs = <String>[];
        final commands = <_RecordedCmd>[];
        final queries = <Uri>[];
        final code = await run(
          asc(calls, buildQueries: queries),
          logs: logs,
          commands: commands,
          testFlight: testers,
        );
        expect(code, ExitCode.success, reason: logs.join('\n'));
        expect(uploaded(commands), isFalse);
        expect(
          calls,
          contains('POST /v1/builds/build-42/relationships/betaGroups'),
        );
        expect(
          queries.first.queryParameters,
          containsPair('filter[app]', '123456789'),
        );
        expect(
          queries.first.queryParameters,
          containsPair('filter[version]', '42'),
        );
        expect(
          queries.first.queryParameters,
          containsPair('filter[preReleaseVersion.version]', '1.2.3'),
        );
        expect(
          queries.first.queryParameters,
          containsPair('filter[preReleaseVersion.platform]', 'IOS'),
        );
        expect(
          logs.join('\n'),
          allOf(
            contains('already has build 1.2.3 (42)'),
            contains('not compared'),
            isNot(contains('upload succeeded')),
          ),
        );
      });

      test('uploads a build App Store Connect does not list', () async {
        final calls = <String>[];
        final logs = <String>[];
        final commands = <_RecordedCmd>[];
        final code = await run(
          asc(
            calls,
            reads: [
              [],
              [build('VALID')],
            ],
          ),
          logs: logs,
          commands: commands,
          testFlight: testers,
        );
        expect(code, ExitCode.success, reason: logs.join('\n'));
        expect(uploaded(commands), isTrue);
        expect(logs.join('\n'), contains('upload succeeded'));
      });

      test('is off by default: the upload is tried before the build is looked '
          'for', () async {
        final calls = <String>[];
        final commands = <_RecordedCmd>[];
        final code = await run(
          asc(calls),
          logs: [],
          commands: commands,
          testFlight: testers,
          skip: false,
        );
        expect(code, ExitCode.success);
        expect(uploaded(commands), isTrue);
        expect(calls.where((c) => c == 'GET /v1/builds'), hasLength(1));
      });

      for (final state in ['INVALID', 'FAILED']) {
        test('refuses a build Apple marked $state, asking for a new build '
            'number', () async {
          for (final options in [testers, null]) {
            final calls = <String>[];
            final logs = <String>[];
            final commands = <_RecordedCmd>[];
            final code = await run(
              asc(
                calls,
                reads: [
                  [build(state)],
                ],
              ),
              logs: logs,
              commands: commands,
              testFlight: options,
            );
            expect(code, ExitCode.invalidFile, reason: logs.join('\n'));
            expect(uploaded(commands), isFalse);
            expect(calls, ['GET /v1/builds']);
            expect(
              logs.join('\n'),
              allOf(contains(state), contains('higher build number')),
            );
          }
        });
      }

      test('refuses an expired build for TestFlight, and leaves it to Apple '
          'for a release alone', () async {
        final expired = [
          [build('VALID', expired: true)],
        ];
        final logs = <String>[];
        final commands = <_RecordedCmd>[];
        final calls = <String>[];
        expect(
          await run(
            asc(calls, reads: expired),
            logs: logs,
            commands: commands,
            testFlight: testers,
          ),
          ExitCode.invalidFile,
        );
        expect(calls, ['GET /v1/builds']);
        expect(logs.join('\n'), contains('expired'));

        final releaseLogs = <String>[];
        expect(
          await run(
            asc([], reads: expired),
            logs: releaseLogs,
            commands: commands,
            appStoreRelease: release,
          ),
          ExitCode.success,
          reason: releaseLogs.join('\n'),
        );
        expect(uploaded(commands), isFalse);
        expect(releaseLogs.join('\n'), contains('expired'));
      });

      test('waits for a skipped build that is still processing', () async {
        final calls = <String>[];
        final logs = <String>[];
        final commands = <_RecordedCmd>[];
        final code = await run(
          asc(
            calls,
            reads: [
              [build('PROCESSING')],
              [build('PROCESSING')],
              [build('VALID')],
            ],
          ),
          logs: logs,
          commands: commands,
          testFlight: testers,
        );
        expect(code, ExitCode.success, reason: logs.join('\n'));
        expect(uploaded(commands), isFalse);
        expect(calls.where((c) => c == 'GET /v1/builds'), hasLength(3));
      });

      test('answers 4 when a step fails for a skipped build, without saying '
          'this run uploaded it', () async {
        final logs = <String>[];
        final code = await run(
          asc([], refuseGroups: true),
          logs: logs,
          commands: [],
          testFlight: testers,
        );
        expect(code, ExitCode.continuationFailed);
        expect(logs.last, contains('uploaded earlier'));
        expect(logs.last, contains('skipUploadIfPresent'));
        expect(logs.join('\n'), isNot(contains('upload succeeded')));
      });

      test('without testFlight or appStoreRelease, only skips the '
          'upload', () async {
        final calls = <String>[];
        final logs = <String>[];
        final commands = <_RecordedCmd>[];
        expect(
          await run(asc(calls), logs: logs, commands: commands),
          ExitCode.success,
          reason: logs.join('\n'),
        );
        expect(uploaded(commands), isFalse);
        expect(calls, ['GET /v1/builds']);
        expect(logs.join('\n'), contains('not uploading'));

        final newCalls = <String>[];
        expect(
          await run(
            asc(newCalls, reads: [[]]),
            logs: [],
            commands: commands,
          ),
          ExitCode.success,
        );
        expect(uploaded(commands), isTrue);
        expect(newCalls, ['GET /v1/builds']);
      });

      test('has no effect with validateOnly, and says so', () async {
        final calls = <String>[];
        final logs = <String>[];
        final commands = <_RecordedCmd>[];
        expect(
          await run(
            asc(calls),
            logs: logs,
            commands: commands,
            testFlight: testers,
            validateOnly: true,
          ),
          ExitCode.success,
        );
        expect(calls, isEmpty);
        expect(uploaded(commands), isTrue);
        expect(logs.join('\n'), contains('skipUploadIfPresent'));
      });

      test('says what to do when altool refuses a build that is not listed '
          'yet', () async {
        final logs = <String>[];
        final code = await run(
          asc([], reads: [[]]),
          logs: logs,
          commands: [],
          testFlight: testers,
          altoolExit: ExitCode.taskFailed,
        );
        expect(code, ExitCode.taskFailed);
        expect(
          logs.last,
          allOf(contains('already uploaded'), contains('run again')),
        );
      });

      for (final state in [
        'WAITING_FOR_REVIEW',
        'PENDING_DEVELOPER_RELEASE',
        'READY_FOR_DISTRIBUTION',
      ]) {
        test('a second run finds the version $state and changes '
            'nothing', () async {
          final calls = <String>[];
          final logs = <String>[];
          final code = await run(
            asc(calls, versions: [_appVersion('ver-1', '1.2.3', state)]),
            logs: logs,
            commands: [],
            appStoreRelease: release,
          );
          expect(code, ExitCode.success, reason: logs.join('\n'));
          // The one write is the compliance answer of the build.
          expect(calls.where((c) => !c.startsWith('GET ')), [
            'PATCH /v1/builds/build-42',
          ]);
          expect(logs.join('\n'), contains('nothing to submit'));
        });
      }
    });

    group('audit regressions', () {
      const version = AppVersion(versionName: '1.2.3', buildNumber: 42);

      for (final (validateOnly, altoolExit, expected) in [
        (true, ExitCode.success, ExitCode.taskFailed),
        (true, ExitCode.taskFailed, ExitCode.taskFailed),
        (false, ExitCode.success, ExitCode.continuationFailed),
        (false, ExitCode.taskFailed, ExitCode.continuationFailed),
      ]) {
        test('Ctrl-C with altool exiting $altoolExit answers $expected when '
            'validateOnly is $validateOnly', () async {
          final ipa = File(p.join(tempRoot.path, 'app.ipa'));
          _writeValidIpa(ipa);
          final logs = <String>[];
          var interrupted = false;
          final code =
              await appStoreUpload(
                const AppleApp(
                  bundleId: 'com.example.app',
                  teamId: 'TEAM123456',
                  platform: ApplePlatform.ios,
                  appleId: '123456789',
                  ascApiKey: apiKeySpec,
                ),
                artifactPath: ipa.path,
                version: version,
                validateOnly: validateOnly,
                host: ShipHost.fake(isMacOS: true),
              )(
                makeContext(
                  logs: logs,
                  isInterrupted: () => interrupted,
                  onRun: (argv, {env}) async {
                    if (argv.first != 'xcrun') {
                      return ExitCode.success;
                    }
                    interrupted = true;
                    return altoolExit;
                  },
                ),
              );
          expect(code, expected);
          final output = logs.join('\n');
          if (validateOnly) {
            expect(output, isNot(contains('upload succeeded')));
            expect(output, contains('nothing was uploaded'));
          } else {
            expect(output, contains('check App Store Connect'));
          }
        });
      }

      /// A release client whose review submission `PATCH` gets [submit].
      AppStoreConnectReleaseClient submitting(
        Future<ShipHttpResponse> Function() submit,
      ) => makeReleaseClient(contract: false, (req) async {
        final path = req.uri.path;
        if (req.method == 'PATCH' && path == '/v1/reviewSubmissions/rev-1') {
          return submit();
        }
        return switch ((req.method, path)) {
          ('GET', '/v1/appStoreVersions/ver-1') => _jsonResponse({
            'data': {
              'id': 'ver-1',
              'attributes': {'appVersionState': 'READY_FOR_REVIEW'},
            },
          }),
          ('GET', _) => _jsonResponse({'data': <Object?>[]}),
          ('POST', '/v1/appStoreVersions') => _jsonResponse({
            'data': {'id': 'ver-1'},
          }, status: 201),
          ('POST', '/v1/reviewSubmissions') => _jsonResponse({
            'data': {'id': 'rev-1'},
          }, status: 201),
          _ => _jsonResponse(<String, Object?>{}),
        };
      });

      Future<AppStoreReleaseResult> submit(
        AppStoreConnectReleaseClient client,
        VerbContext context,
      ) => client.prepareAppStoreRelease(
        context,
        appId: 'app-1',
        buildId: 'build-1',
        platform: ApplePlatform.ios,
        version: '2.0.0',
        options: const AppStoreReleaseOptions(submitForReview: true),
      );

      test('a 2xx on the review submission is a submission, whatever its body '
          'says', () async {
        final client = submitting(
          () async => ShipHttpResponse(
            statusCode: 200,
            bodyBytes: Uint8List.fromList(utf8.encode('<html>OK</html>')),
          ),
        );
        final result = await submit(client, makeContext());
        expect(result.reviewSubmissionId, 'rev-1');
      });

      test(
        'an unanswered review submission answers 4, a refused one 1',
        () async {
          var interrupted = false;
          for (final (answer, expected) in [
            (
              () => Future.value(ShipHttpResponse(statusCode: 500)),
              ExitCode.continuationFailed,
            ),
            (
              () => Future<ShipHttpResponse>.error(
                const ShipHttpException('timed out'),
              ),
              ExitCode.continuationFailed,
            ),
            (
              () {
                interrupted = true;
                return Future.value(_jsonResponse(<String, Object?>{}));
              },
              ExitCode.continuationFailed,
            ),
            (
              () => Future.value(
                _jsonResponse(<String, Object?>{}, status: 409),
              ),
              ExitCode.taskFailed,
            ),
          ]) {
            interrupted = false;
            await expectLater(
              submit(
                submitting(answer),
                makeContext(isInterrupted: () => interrupted),
              ),
              throwsA(
                isA<ShipException>().having(
                  (e) => e.exitCode,
                  'exitCode',
                  expected,
                ),
              ),
            );
          }
        },
      );
      test('uploadToAppStore returns exit 4 on interruption right after '
          'altool exit 0 and rejects leading-dash bundleId', () async {
        final pkg = File(p.join(tempRoot.path, 'race.pkg'))
          ..writeAsBytesSync([1, 2, 3]);
        const macApp = AppleApp(
          bundleId: 'com.example.app',
          teamId: 'TEAM123456',
          platform: ApplePlatform.macos,
          appleId: '123456789',
          ascApiKey: apiKeySpec,
        );
        var interrupted = false;
        final ctx = testContext(
          root: tempRoot.path,
          isInterrupted: () => interrupted,
          script: (call) {
            if (call.argv.first == 'xcrun') {
              interrupted = true;
            }
            return call.kind == VerbCallKind.run ? answer() : null;
          },
        );
        final code = await appStoreUpload(
          macApp,
          artifactPath: pkg.path,
          version: version,
          host: ShipHost.fake(isMacOS: true),
        )(ctx);
        expect(code, ExitCode.continuationFailed);

        const badApp = AppleApp(
          bundleId: '--bundle-id-evil',
          teamId: 'TEAM123456',
          platform: ApplePlatform.macos,
          appleId: '123456789',
          ascApiKey: apiKeySpec,
        );
        expect(
          await appStoreUpload(
            badApp,
            artifactPath: pkg.path,
            version: version,
            host: ShipHost.fake(isMacOS: true),
          )(makeContext()),
          ExitCode.invalidFile,
        );
      });

      test(
        'prepareAppStoreRelease paginates versions/submissions and creates '
        'a new submission instead of attaching to a foreign open one',
        () async {
          final queries = <String>[];
          var createdSubmission = false;
          final client = AppStoreConnectReleaseClient(
            AscApiClient(
              key: const ResolvedAscApiKey(
                keyId: 'K',
                issuerId: 'I',
                privateKeyPem:
                    '-----BEGIN PRIVATE KEY-----\nx\n-----END PRIVATE KEY-----',
              ),
              signer: FakeJwtSigner(),
              transport: (request) async {
                queries.add(request.uri.toString());
                final path = request.uri.path;
                if (request.method == 'GET' &&
                    path.endsWith('/appStoreVersions')) {
                  return ShipHttpResponse(
                    statusCode: 200,
                    headers: const {'content-type': 'application/json'},
                    bodyBytes: Uint8List.fromList(
                      utf8.encode(
                        jsonEncode({
                          'data': [
                            {
                              'id': 'V_OURS',
                              'type': 'appStoreVersions',
                              'attributes': {
                                'versionString': '1.2.3',
                                'appVersionState': 'PREPARE_FOR_SUBMISSION',
                              },
                            },
                          ],
                        }),
                      ),
                    ),
                  );
                }
                if (request.method == 'GET' &&
                    path.endsWith('/reviewSubmissions')) {
                  return ShipHttpResponse(
                    statusCode: 200,
                    headers: const {'content-type': 'application/json'},
                    bodyBytes: Uint8List.fromList(
                      utf8.encode(
                        jsonEncode({
                          'data': [
                            {
                              'id': 'SUB_FOREIGN',
                              'type': 'reviewSubmissions',
                              'attributes': {'state': 'READY_FOR_REVIEW'},
                            },
                          ],
                        }),
                      ),
                    ),
                  );
                }
                if (request.method == 'GET' &&
                    path.endsWith('/SUB_FOREIGN/items')) {
                  return ShipHttpResponse(
                    statusCode: 200,
                    headers: const {'content-type': 'application/json'},
                    bodyBytes: Uint8List.fromList(
                      utf8.encode(
                        jsonEncode({
                          'data': [
                            {
                              'id': 'ITEM_OTHER',
                              'type': 'reviewSubmissionItems',
                              'attributes': {'state': 'READY_FOR_REVIEW'},
                              'relationships': {
                                'appStoreVersion': {
                                  'data': {
                                    'type': 'appStoreVersions',
                                    'id': 'V_OTHER',
                                  },
                                },
                              },
                            },
                          ],
                        }),
                      ),
                    ),
                  );
                }
                if (request.method == 'POST' &&
                    path.endsWith('/reviewSubmissions')) {
                  createdSubmission = true;
                  return ShipHttpResponse(
                    statusCode: 201,
                    headers: const {'content-type': 'application/json'},
                    bodyBytes: Uint8List.fromList(
                      utf8.encode(
                        jsonEncode({
                          'data': {
                            'id': 'SUB_NEW',
                            'type': 'reviewSubmissions',
                            'attributes': {'state': 'READY_FOR_REVIEW'},
                          },
                        }),
                      ),
                    ),
                  );
                }
                if (request.method == 'POST' &&
                    path.endsWith('/reviewSubmissionItems')) {
                  return ShipHttpResponse(
                    statusCode: 201,
                    headers: const {'content-type': 'application/json'},
                    bodyBytes: Uint8List.fromList(
                      utf8.encode(
                        jsonEncode({
                          'data': {
                            'id': 'ITEM_NEW',
                            'type': 'reviewSubmissionItems',
                          },
                        }),
                      ),
                    ),
                  );
                }
                if (request.method == 'PATCH' &&
                    path.endsWith('/appStoreVersions/V_OURS')) {
                  return ShipHttpResponse(
                    statusCode: 200,
                    headers: const {'content-type': 'application/json'},
                    bodyBytes: Uint8List.fromList(
                      utf8.encode(
                        jsonEncode({
                          'data': {'id': 'V_OURS', 'type': 'appStoreVersions'},
                        }),
                      ),
                    ),
                  );
                }
                if (request.method == 'PATCH' && path.endsWith('/SUB_NEW')) {
                  return ShipHttpResponse(
                    statusCode: 200,
                    headers: const {'content-type': 'application/json'},
                    bodyBytes: Uint8List.fromList(
                      utf8.encode(
                        jsonEncode({
                          'data': {
                            'id': 'SUB_NEW',
                            'type': 'reviewSubmissions',
                          },
                        }),
                      ),
                    ),
                  );
                }
                return ShipHttpResponse(
                  statusCode: 200,
                  headers: const {'content-type': 'application/json'},
                  bodyBytes: Uint8List.fromList(
                    utf8.encode(jsonEncode({'data': null})),
                  ),
                );
              },
            ),
          );
          final res = await client.prepareAppStoreRelease(
            makeContext(),
            appId: 'APP1',
            buildId: 'BLD1',
            platform: ApplePlatform.ios,
            version: '1.2.3',
            options: const AppStoreReleaseOptions(submitForReview: true),
            sleep: (_) async {},
          );
          expect(createdSubmission, isTrue);
          expect(res.reviewSubmissionId, 'SUB_NEW');
          expect(
            queries.any(
              (u) =>
                  u.contains('/appStoreVersions?') && u.contains('limit=200'),
            ),
            isTrue,
          );
          expect(
            queries.any(
              (u) =>
                  u.contains('/reviewSubmissions?') && u.contains('limit=200'),
            ),
            isTrue,
          );
        },
      );
    });
  });

  group('what a shared helper must not change', () {
    ({ShipHttpTransport transport, List<String> requests, List<Object?> bodies})
    recorded(Future<ShipHttpResponse?> Function(ShipHttpRequest) answer) {
      final requests = <String>[];
      final bodies = <Object?>[];
      return (
        transport: (req) async {
          requests.add('${req.method} ${req.uri.path}');
          bodies.add(
            req.bodyBytes == null
                ? null
                : jsonDecode(utf8.decode(req.bodyBytes!)),
          );
          return await answer(req) ?? _okResponse(req);
        },
        requests: requests,
        bodies: bodies,
      );
    }

    ShipHttpResponse localizations(String type, Map<String, String> ids) =>
        _jsonResponse({
          'data': [
            for (final MapEntry(key: locale, value: id) in ids.entries)
              {
                'type': type,
                'id': id,
                'attributes': {'locale': locale},
              },
          ],
        });

    const notes = InlineReleaseNotes({
      'fr-FR': 'fr',
      'de-DE': 'de',
      'en-US': 'en',
    });

    Map<String, Object?> patchOf(String type, String id, String whatsNew) => {
      'data': {
        'type': type,
        'id': id,
        'attributes': {'whatsNew': whatsNew},
      },
    };

    Map<String, Object?> postOf(
      String type,
      String relationship,
      String parentType,
      String parentId,
    ) => {
      'data': {
        'type': type,
        'attributes': {'locale': 'de-DE', 'whatsNew': 'de'},
        'relationships': {
          relationship: {
            'data': {'type': parentType, 'id': parentId},
          },
        },
      },
    };

    test('TestFlight localizations are written in locale order, under the '
        'build', () async {
      const type = 'betaBuildLocalizations';
      final f = recorded(
        (req) async => req.method == 'GET'
            ? localizations(type, {'en-US': 'loc-en', 'fr-FR': 'loc-fr'})
            : null,
      );
      await makeReleaseClient(f.transport).configureTestFlight(
        makeContext(),
        buildId: 'build-1',
        version: '1.0.0',
        options: const TestFlightOptions(releaseNotes: notes),
      );
      expect(f.requests, [
        'GET /v1/builds/build-1/$type',
        'POST /v1/$type',
        'PATCH /v1/$type/loc-en',
        'PATCH /v1/$type/loc-fr',
      ]);
      expect(f.bodies.sublist(1), [
        postOf(type, 'build', 'builds', 'build-1'),
        patchOf(type, 'loc-en', 'en'),
        patchOf(type, 'loc-fr', 'fr'),
      ]);
    });

    test('App Store localizations are written in locale order, under the '
        'version', () async {
      const type = 'appStoreVersionLocalizations';
      final f = recorded((req) async {
        if (req.uri.path == '/v1/apps/app-1/appStoreVersions') {
          return _jsonResponse({
            'data':
                req.uri.queryParameters.containsKey(
                  'filter[appVersionState]',
                )
                ? <Object?>[]
                : [
                    _appVersion('v-old', '1.0.0', 'READY_FOR_DISTRIBUTION'),
                    _appVersion('ok', '2.0.0', 'PREPARE_FOR_SUBMISSION'),
                  ],
          });
        }
        return req.method == 'GET'
            ? localizations(type, {'en-US': 'loc-en', 'fr-FR': 'loc-fr'})
            : null;
      });
      await makeReleaseClient(f.transport).prepareAppStoreRelease(
        makeContext(),
        appId: 'app-1',
        buildId: 'build-1',
        platform: ApplePlatform.ios,
        version: '2.0.0',
        options: const AppStoreReleaseOptions(releaseNotes: notes),
      );
      final from = f.requests.indexOf('GET /v1/appStoreVersions/ok/$type');
      expect(f.requests.sublist(from), [
        'GET /v1/appStoreVersions/ok/$type',
        'POST /v1/$type',
        'PATCH /v1/$type/loc-en',
        'PATCH /v1/$type/loc-fr',
      ]);
      expect(f.bodies.sublist(from + 1), [
        postOf(type, 'appStoreVersion', 'appStoreVersions', 'ok'),
        patchOf(type, 'loc-en', 'en'),
        patchOf(type, 'loc-fr', 'fr'),
      ]);
    });

    test('a localization id that is no id is refused under its own name', () {
      final f = recorded(
        (req) async => req.method == 'GET'
            ? localizations('betaBuildLocalizations', {'en-US': '..'})
            : null,
      );
      return expectLater(
        makeReleaseClient(f.transport, contract: false).configureTestFlight(
          makeContext(),
          buildId: 'build-1',
          version: '1.0.0',
          options: const TestFlightOptions(releaseNotes: notes),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.message,
            'message',
            contains('betaBuildLocalizationId'),
          ),
        ),
      );
    });

    ShipHttpResponse forbidden() => _jsonResponse({
      'errors': [
        {
          'status': '403',
          'code': 'FORBIDDEN',
          'title': 'Not authorized',
          'detail': 'no',
        },
      ],
    }, status: 403);

    final refused = throwsA(
      isA<ShipHttpException>().having((e) => e.statusCode, 'status', 403),
    );

    test('only a 404 means there is no beta review submission', () async {
      final f = recorded(
        (req) async => req.method == 'GET' ? forbidden() : null,
      );
      await expectLater(
        makeReleaseClient(f.transport).configureTestFlight(
          makeContext(),
          buildId: 'build-1',
          version: '1.0.0',
          options: const TestFlightOptions(distributeExternal: true),
        ),
        refused,
      );
      expect(f.requests, ['GET /v1/builds/build-1/betaAppReviewSubmission']);
    });

    test('only a 404 means there is no phased release', () async {
      final f = recorded((req) async {
        if (req.uri.path.endsWith('/appStoreVersionPhasedRelease')) {
          return forbidden();
        }
        if (req.method == 'GET') {
          return _jsonResponse({'data': <Object?>[]});
        }
        return null;
      });
      await expectLater(
        makeReleaseClient(f.transport).prepareAppStoreRelease(
          makeContext(),
          appId: 'app-1',
          buildId: 'build-1',
          platform: ApplePlatform.ios,
          version: '2.0.0',
          options: const AppStoreReleaseOptions(phasedRelease: true),
        ),
        refused,
      );
      expect(
        f.requests.last,
        'GET /v1/appStoreVersions/ok/appStoreVersionPhasedRelease',
      );
    });

    for (final (status, matcher) in [
      (404, completes),
      (403, refused),
    ]) {
      test('a $status for the beta detail while export compliance '
          'clears', () async {
        final f = recorded((req) async {
          if (req.uri.path.endsWith('/buildBetaDetail')) {
            return status == 404 ? _notFound() : forbidden();
          }
          if (req.method == 'GET') {
            return _jsonResponse({
              'data': {
                'type': 'builds',
                'id': 'build-1',
                'attributes': {'version': '1', 'processingState': 'VALID'},
              },
            });
          }
          return null;
        });
        await expectLater(
          makeReleaseClient(f.transport).ensureExportCompliance(
            makeContext(),
            buildId: 'build-1',
            answer: false,
            required: true,
            waits: const [Duration.zero, Duration.zero],
            sleep: (_) async {},
          ),
          matcher,
        );
        expect(
          f.requests.where((r) => r.endsWith('buildBetaDetail')),
          hasLength(1),
        );
      });
    }

    const uploadApp = AppleApp(
      bundleId: 'com.example.app',
      teamId: 'TEAM123456',
      platform: ApplePlatform.ios,
      appleId: '123456789',
      ascApiKey: apiKeySpec,
    );

    ShipHttpResponse validBuild() => _jsonResponse({
      'data': [
        {
          'type': 'builds',
          'id': 'build-42',
          'attributes': {'version': '42', 'processingState': 'VALID'},
        },
      ],
    });

    test('notes are read before the upload, and what was read then is what '
        'is published', () async {
      final ipa = File(p.join(tempRoot.path, 'app.ipa'));
      _writeValidIpa(ipa);
      final changelog = File(p.join(tempRoot.path, 'CHANGELOG.md'))
        ..writeAsStringSync('## 1.2.3\n\nread before the upload\n');
      final f = recorded((req) async {
        if (req.uri.path == '/v1/builds') {
          return validBuild();
        }
        if (req.uri.path == '/v1/apps/123456789/appStoreVersions') {
          return _jsonResponse({
            'data':
                req.uri.queryParameters.containsKey(
                  'filter[appVersionState]',
                )
                ? <Object?>[]
                : [
                    _appVersion('v-old', '1.0.0', 'READY_FOR_DISTRIBUTION'),
                    _appVersion('ok', '1.2.3', 'PREPARE_FOR_SUBMISSION'),
                  ],
          });
        }
        return req.method == 'GET'
            ? _jsonResponse({'data': <Object?>[]})
            : null;
      });
      final logs = <String>[];
      final code =
          await appStoreUpload(
            uploadApp,
            artifactPath: ipa.path,
            version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
            testFlight: const TestFlightOptions(
              releaseNotes: ChangelogReleaseNotes(),
              waits: [Duration.zero],
            ),
            appStoreRelease: const AppStoreReleaseOptions(
              releaseNotes: ChangelogReleaseNotes(),
            ),
            host: ShipHost.fake(isMacOS: true),
            connection: AscConnection(
              transport: checkedAsc(f.transport),
              jwtSigner: FakeJwtSigner(),
              sleep: (_) async {},
            ),
          )(
            makeContext(
              logs: logs,
              onRun: (argv, {env}) async {
                if (argv.contains('altool')) {
                  changelog.deleteSync();
                }
                return ExitCode.success;
              },
            ),
          );
      expect(code, ExitCode.success, reason: logs.join('\n'));
      expect(
        [
          for (final body in f.bodies)
            if (body case {
              'data': {'attributes': {'whatsNew': final String text}},
            })
              text,
        ],
        ['read before the upload', 'read before the upload'],
      );
    });

    test('notes passed in are published instead of the configured source, '
        'and are held to the limit', () async {
      final f = recorded(
        (req) async =>
            req.method == 'GET' ? _jsonResponse({'data': <Object?>[]}) : null,
      );
      Future<void> configure(String text) =>
          makeReleaseClient(f.transport).configureTestFlight(
            makeContext(),
            buildId: 'build-1',
            version: '1.0.0',
            options: const TestFlightOptions(
              releaseNotes: ChangelogReleaseNotes(),
            ),
            notes: LocalizedNotes({'de-DE': text}),
          );
      await expectLater(
        configure('x' * (appStoreReleaseNotesMaxChars + 1)),
        throwsA(isA<ShipException>()),
      );
      expect(f.requests, isEmpty);
      await configure('de');
      expect(f.bodies.last, containsPair('data', contains('attributes')));
    });

    Future<int> run(
      VerbContext context,
      ShipHttpTransport transport, {
      AppleApp app = uploadApp,
      TestFlightOptions testFlight = const TestFlightOptions(
        betaGroups: ['grp-1'],
        waits: [Duration.zero],
      ),
      ShipHost? host,
    }) {
      final ipa = File(p.join(tempRoot.path, 'app.ipa'));
      _writeValidIpa(ipa);
      return appStoreUpload(
        app,
        artifactPath: ipa.path,
        version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
        testFlight: testFlight,
        host: host ?? ShipHost.fake(isMacOS: true),
        connection: AscConnection(
          transport: transport,
          jwtSigner: FakeJwtSigner(),
          sleep: (_) async {},
        ),
      )(context);
    }

    /// Answers the build and its beta group, noting each request.
    ShipHttpTransport postUpload(
      List<String> requests, {
      void Function(ShipHttpRequest)? on,
    }) => checkedAsc((req) async {
      requests.add('${req.method} ${req.uri.path}');
      on?.call(req);
      if (req.uri.path == '/v1/builds') {
        return validBuild();
      }
      if (req.uri.path == '/v1/betaGroups') {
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
      return _okResponse(req);
    });

    test('the private key is masked in the CI log before anything is '
        'sent', () async {
      final logs = <String>[];
      final maskedAtFirstRequest = <bool>[];
      final code = await run(
        makeContext(logs: logs, env: const {'GITHUB_ACTIONS': 'true'}),
        postUpload(
          [],
          on: (_) => maskedAtFirstRequest.add(
            logs.any((line) => line.startsWith('::add-mask::')),
          ),
        ),
      );
      expect(code, ExitCode.success, reason: logs.join('\n'));
      expect(maskedAtFirstRequest.first, isTrue);
    });

    test('a post-upload failure that carries the key is logged without '
        'it', () async {
      final logs = <String>[];
      final code = await run(
        makeContext(logs: logs),
        (req) async => throw StateError(resolvedKey.privateKeyPem),
      );
      expect(code, ExitCode.continuationFailed);
      expect(logs.join('\n'), contains('post-upload step failed'));
      expect(logs.join('\n'), isNot(contains('SECRET_KEY_BODY')));
    });

    test('without xcrun the app is still looked up, and nothing is '
        'run', () async {
      final requests = <String>[];
      final commands = <_RecordedCmd>[];
      final code = await run(
        makeContext(commands: commands, locate: (_) => null),
        checkedAsc((req) async {
          requests.add('${req.method} ${req.uri.path}');
          return _jsonResponse({
            'data': [
              {
                'type': 'apps',
                'id': '123456789',
                'attributes': {'bundleId': 'com.example.app'},
              },
            ],
          });
        }),
        app: const AppleApp(
          bundleId: 'com.example.app',
          teamId: 'TEAM123456',
          platform: ApplePlatform.ios,
          ascApiKey: apiKeySpec,
        ),
      );
      expect(code, ExitCode.missingTool);
      expect(requests, ['GET /v1/apps']);
      expect(commands, isEmpty);
    });

    test('an interrupt between the upload and the first post-upload step '
        'answers 4 with nothing sent', () async {
      var interrupted = false;
      final logs = <String>[];
      final requests = <String>[];
      final context = testContext(
        root: tempRoot.path,
        logs: logs,
        isInterrupted: () => interrupted |= logs.any(
          (line) => line.startsWith('App Store Connect upload succeeded'),
        ),
        which: (name) => '/usr/bin/$name',
      );
      final code = await run(context, postUpload(requests));
      expect(code, ExitCode.continuationFailed);
      expect(requests, isEmpty);
      expect(logs.last, contains('post-upload configuration was interrupted'));
    });

    test('an interrupt after the last post-upload step answers 4', () async {
      var interrupted = false;
      final logs = <String>[];
      final code = await run(
        makeContext(
          logs: logs,
          // The line the last step ends with: no request follows it.
          isInterrupted: () =>
              interrupted |= logs.any((l) => l.contains('is VALID')),
        ),
        postUpload([]),
        testFlight: const TestFlightOptions(waits: [Duration.zero]),
      );
      expect(code, ExitCode.continuationFailed);
      expect(logs.last, contains('post-upload step was interrupted'));
    });

    test('a client the upload opened itself stays open until the post-upload '
        'steps end', () async {
      final ipa = File(p.join(tempRoot.path, 'app.ipa'));
      _writeValidIpa(ipa);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      server.listen((request) async {
        requests.add('${request.method} ${request.uri.path}');
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.add(validBuild().bodyBytes);
        await request.response.close();
      });
      final logs = <String>[];
      final code = await appStoreUpload(
        uploadApp,
        artifactPath: ipa.path,
        version: const AppVersion(versionName: '1.2.3', buildNumber: 42),
        testFlight: const TestFlightOptions(waits: [Duration.zero]),
        host: ShipHost.fake(isMacOS: true),
        connection: AscConnection(
          baseUri: Uri.parse('http://127.0.0.1:${server.port}/v1'),
          jwtSigner: FakeJwtSigner(),
          sleep: (_) async {},
        ),
      )(makeContext(logs: logs));
      expect(code, ExitCode.success, reason: logs.join('\n'));
      expect(requests, ['GET /v1/builds']);
    });
  });
}
