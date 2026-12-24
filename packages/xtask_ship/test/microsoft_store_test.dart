import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/testing.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/http_transport.dart';
import 'package:xtask_ship/src/microsoft_store.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/release_notes.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/ship_verb.dart';
import 'package:xtask_ship/src/windows_config.dart';
import 'package:xtask_ship/src/zip.dart';

import 'contracts/msstore/msstore_contract.dart';
import 'support/zip_writer.dart';

Future<Uint8List> _readRequestBody(ShipHttpRequest request) async {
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
  Map<String, Object?> body,
) => ShipHttpResponse(
  statusCode: statusCode,
  headers: const {'content-type': 'application/json'},
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

/// An `applicationPackages` item as the Store returns it for an uploaded
/// package: every field of the Application package resource, not a subset.
Map<String, Object?> _storePackage({
  required String fileName,
  String id = 'pkg-1',
  String version = '1.0.0.0',
  String architecture = 'X64',
}) => {
  'fileName': fileName,
  'fileStatus': 'Uploaded',
  'id': id,
  'version': version,
  'architecture': architecture,
  'languages': ['en-US'],
  'capabilities': <String>[],
  'minimumDirectXVersion': 'None',
  'minimumSystemRam': 'None',
  'targetDeviceFamilies': ['Windows.Desktop min version 10.0.17763.0'],
};

/// The exit code [run] answers with as a verb, its message in the log.
Future<int> _exitCode(
  RecordingVerbContext verb,
  Future<void> Function(VerbContext context) run,
) => shipVerb('upload', run)(verb.context);

void _exitCodeTests() {
  group('what msstore publish answers', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('xtask_ship_msstore_codes_');
      File(p.join(root.path, 'setup.exe')).writeAsBytesSync([1]);
    });

    tearDown(() => root.deleteSync(recursive: true));

    for (final (name, input, appId, flightId, rollout) in [
      ('an empty input', ' ', null, null, null),
      ('a flag for input', '--x', null, null, null),
      ('a plain http URL', 'http://example.com/a.exe', null, null, null),
      ('a missing input', 'none.exe', null, null, null),
      ('an empty appId', 'setup.exe', ' ', null, null),
      ('a flag for flightId', 'setup.exe', null, '-x', null),
      ('a rollout of 0', 'setup.exe', null, null, 0),
    ]) {
      test('$name: 2, nothing started', () async {
        final verb = RecordingVerbContext(
          root: root.path,
          which: (name) => name,
        );
        final code = await _exitCode(
          verb,
          (c) => uploadWithMsstoreCli(
            c,
            inputPath: input,
            appId: appId,
            flightId: flightId,
            packageRolloutPercentage: rollout,
          ),
        );
        expect(code, ExitCode.invalidFile);
        expect(verb.calls, isEmpty);
      });
    }

    for (final (name, child, stops, noCommit, code, says) in [
      ('msstore fails', 70, false, false, 1, ''),
      ('msstore cannot start', 3, false, false, 1, ''),
      ('Ctrl-C, msstore never started', 3, true, false, 1, ''),
      ('Ctrl-C while committing', 0, true, false, 4, 'check Partner Center'),
      ('Ctrl-C without a commit', 0, true, true, 1, ''),
    ]) {
      test('$name: $code', () async {
        late final RecordingVerbContext verb;
        verb = RecordingVerbContext(
          root: root.path,
          which: (name) => name,
          script: (call) {
            if (stops) {
              verb.interrupt();
            }
            return answer(exitCode: child);
          },
        );
        final answered = await _exitCode(
          verb,
          (c) => uploadWithMsstoreCli(
            c,
            inputPath: 'setup.exe',
            noCommit: noCommit,
          ),
        );
        expect(answered, code);
        expect(verb.logged.join('\n'), contains(says));
      });
    }
  });
}

void main() {
  _exitCodeTests();

  late Directory root;
  late List<String> logs;

  // Every request the code sends and every response a fake returns is checked
  // against the Store/Entra/Blob contract excerpt (see msstore_contract.dart).
  final contract = MsStoreContract.load();
  ShipHttpTransport checked(ShipHttpTransport inner) => contract.wrap(inner);

  const testAuth = MicrosoftStoreAuth(
    tenantId: InlineSecret('tenant-1234'),
    clientId: InlineSecret('client-abcd'),
    clientSecret: InlineSecret('sec+ret/val&ue=42!'),
  );

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_msstore_root_');
    logs = <String>[];
    contract.reset();
  });

  tearDown(() {
    // A violation thrown inside production code may have been caught there.
    expect(contract.violations, isEmpty);
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    Map<String, String> env = const {},
    Map<String, String?> tools = const {},
    Future<int> Function(List<String> argv, String? workingDirectory)? onRun,
    bool Function()? isInterrupted,
    Future<void>? interrupted,
  }) => VerbContext(
    args: const [],
    env: env,
    root: root.path,
    workingDirectory: root.path,
    log: logs.add,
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
          if (onRun != null) {
            return onRun(List<String>.from(argv), workingDirectory);
          }
          return ExitCode.success;
        },
    locateWith:
        (
          name, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
        }) => tools[name],
    isInterrupted: isInterrupted,
    interrupted: interrupted,
  );

  /// A file that does exist, beside the repository, and the relative path
  /// that climbs to it: nothing but the containment check can refuse it.
  ({File file, String path}) outsideRoot(String name) {
    final outside = Directory.systemTemp.createTempSync(
      'xtask_ship_msstore_out_',
    );
    addTearDown(() => outside.deleteSync(recursive: true));
    final file = File(p.join(outside.path, name))..writeAsBytesSync([1]);
    return (file: file, path: p.relative(file.path, from: root.path));
  }

  Matcher refusedAsOutside(String label) => throwsA(
    isA<ShipException>()
        .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
        .having(
          (e) => e.message,
          'message',
          allOf(
            startsWith('invalid $label '),
            contains('outside the repository'),
          ),
        ),
  );

  File writeSampleMsix(String name) {
    final file = File(p.join(root.path, name));
    writeZipFile(file, [
      ZipEntry(
        name: 'AppxManifest.xml',
        bytes: Uint8List.fromList(utf8.encode('<Package />')),
      ),
    ]);
    return file;
  }

  group('MicrosoftStoreClient OAuth2 & SAS security', () {
    test(
      'exchanges URL-encoded client_credentials, caches token, refreshes near '
      'expiry, masks secrets, and redacts errors',
      () async {
        var now = DateTime.utc(2026, 6, 1, 12);
        var tokenCalls = 0;
        String? capturedForm;

        final client = MicrosoftStoreClient(
          auth: testAuth,
          now: () => now,
          sleep: (_) async {},
          host: ShipHost.fake(isLinux: true),
          transport: checked((request) async {
            if (request.uri.host == 'login.microsoftonline.com') {
              tokenCalls++;
              expect(request.method, 'POST');
              expect(request.uri.path, '/tenant-1234/oauth2/token');
              expect(
                request.headers['Content-Type'],
                'application/x-www-form-urlencoded',
              );
              capturedForm = utf8.decode(await _readRequestBody(request));
              return _jsonResponse(200, {
                'access_token': 'token-v$tokenCalls-secret',
                'expires_in': '3600',
              });
            }
            return _jsonResponse(200, {'id': 'app-1'});
          }),
        );

        final ctx = makeContext(env: const {'GITHUB_ACTIONS': 'true'});
        final tok1 = await client.acquireAccessToken(ctx);
        final tok2 = await client.acquireAccessToken(ctx);
        expect(tok1, 'token-v1-secret');
        expect(tok2, 'token-v1-secret');
        expect(tokenCalls, 1);

        // Verify URL-encoded client_secret and Partner Center resource.
        expect(capturedForm, contains('grant_type=client_credentials'));
        expect(capturedForm, contains('client_id=client-abcd'));
        expect(
          capturedForm,
          contains(
            'client_secret=${Uri.encodeQueryComponent('sec+ret/val&ue=42!')}',
          ),
        );
        final encodedResource = Uri.encodeQueryComponent(
          'https://manage.devcenter.microsoft.com',
        );
        expect(capturedForm, contains('resource=$encodedResource'));

        // CI masking emitted for both clientSecret and accessToken.
        expect(logs, contains('::add-mask::sec+ret/val&ue=42!'));
        expect(logs, contains('::add-mask::token-v1-secret'));

        // Advance past refresh leeway (3540s) -> must refresh token.
        now = now.add(const Duration(seconds: 3550));
        final tok3 = await client.acquireAccessToken(ctx);
        expect(tok3, 'token-v2-secret');
        expect(tokenCalls, 2);
      },
    );

    test('redacts a secret lying where an error body is cut', () async {
      // `sec+ret/val&ue=42!` is the client secret of `testAuth`; the body is
      // cut at 300 characters, which leaves its start.
      final client = MicrosoftStoreClient(
        auth: testAuth,
        sleep: (_) async {},
        transport: checked(
          (_) async => ShipHttpResponse(
            statusCode: 400,
            bodyBytes: Uint8List.fromList(
              utf8.encode('${'x' * 290} sec+ret/val&ue=42!'),
            ),
          ),
        ),
      );

      await expectLater(
        client.acquireAccessToken(makeContext()),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'no leak',
            isNot(contains('sec+ret')),
          ),
        ),
      );
    });

    test(
      'refuses non-HTTPS SAS URL and redacts SAS query on failure',
      () async {
        final zipFile = writeSampleMsix('app.msix');
        final client = MicrosoftStoreClient(
          auth: testAuth,
          sleep: (_) async {},
          transport: checked(
            (_) async => ShipHttpResponse(
              statusCode: 403,
              bodyBytes: Uint8List.fromList(
                utf8.encode('Signature SUPERSECRETSIG123 invalid'),
              ),
            ),
          ),
        );
        final ctx = makeContext();

        await expectLater(
          client.uploadPackageBlob(
            ctx,
            Uri.parse('http://storage.blob.core.windows.net/blob?sig=abc'),
            zipFile,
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
          client.uploadPackageBlob(
            ctx,
            Uri.parse(
              'https://storage.blob.core.windows.net/blob'
              '?sv=2024-01-01&sig=SUPERSECRETSIG123',
            ),
            zipFile,
          ),
          throwsA(
            isA<ShipHttpException>()
                .having((e) => e.statusCode, 'statusCode', 403)
                .having(
                  (e) => e.message,
                  'no SAS signature leak',
                  isNot(contains('SUPERSECRETSIG123')),
                ),
          ),
        );
      },
    );

    test(
      'normalizes literal + in Azure SAS query string to %2B without '
      'double-encoding',
      () async {
        final zipFile = writeSampleMsix('app.msix');
        Uri? observedUri;
        final client = MicrosoftStoreClient(
          auth: testAuth,
          sleep: (_) async {},
          transport: checked((req) async {
            observedUri = req.uri;
            await _readRequestBody(req);
            return ShipHttpResponse(statusCode: 201);
          }),
        );
        final ctx = makeContext();

        await client.uploadPackageBlob(
          ctx,
          Uri.parse(
            'https://storage.blob.core.windows.net/uploads/app.zip'
            '?sv=2024-01-01&sig=abc+def%2Fghi%3D%3D&sp=rw',
          ),
          zipFile,
        );

        expect(
          observedUri.toString(),
          'https://storage.blob.core.windows.net/uploads/app.zip'
          '?sv=2024-01-01&sig=abc%2Bdef%2Fghi%3D%3D&sp=rw',
        );
      },
    );

    test(
      'streams large blobs via Azure Put Block + Put Block List above '
      'chunkThresholdBytes with zero Authorization header',
      () async {
        final bigPayload = Uint8List.fromList(
          List<int>.generate(2500, (i) => (i * 31) & 0xff),
        );
        final bigFile = File(p.join(root.path, 'large.msixupload'))
          ..writeAsBytesSync(bigPayload);

        final uploadedBlocks = <String, Uint8List>{};
        final blockOrder = <String>[];
        String? blockListXml;
        final requestUris = <String>[];

        final client = MicrosoftStoreClient(
          auth: testAuth,
          sleep: (_) async {},
          chunkThresholdBytes: 1000,
          chunkSizeBytes: 1000,
          transport: checked((req) async {
            requestUris.add(req.uri.toString());
            expect(req.method, 'PUT');
            expect(
              req.headers.keys.map((k) => k.toLowerCase()),
              isNot(contains('authorization')),
            );
            expect(req.uri.query, contains('sig=tok%2Bplus'));
            expect(req.uri.query, isNot(contains('+')));

            final comp = req.uri.queryParameters['comp'];
            if (comp == 'block') {
              expect(req.bodyStream, isNotNull);
              expect(req.bodyBytes, isNull);
              final blockId = req.uri.queryParameters['blockid']!;
              final body = await _readRequestBody(req);
              expect(req.contentLength, body.length);
              uploadedBlocks[blockId] = body;
              blockOrder.add(blockId);
              return ShipHttpResponse(statusCode: 201);
            }
            if (comp == 'blocklist') {
              expect(req.headers['Content-Type'], contains('application/xml'));
              blockListXml = utf8.decode(await _readRequestBody(req));
              return ShipHttpResponse(statusCode: 201);
            }
            fail('unexpected Azure Blob request: ${req.uri}');
          }),
        );

        await client.uploadPackageBlob(
          makeContext(),
          Uri.parse(
            'https://blob.core.windows.net/uploads/big.msixupload'
            '?sv=2024-01-01&sig=tok+plus',
          ),
          bigFile,
        );

        // 2500 bytes at 1000-byte chunks = 3 Put Block calls + 1 Put Block List
        expect(requestUris, hasLength(4));
        expect(blockOrder, hasLength(3));
        // All decoded block IDs must have identical byte length (Azure rule).
        final decodedLens = blockOrder
            .map((id) => base64.decode(id).length)
            .toSet();
        expect(decodedLens, hasLength(1));

        // Verify XML BlockList and exact byte reassembly.
        expect(
          blockListXml,
          '<?xml version="1.0" encoding="utf-8"?><BlockList>'
          '${blockOrder.map((id) => '<Latest>$id</Latest>').join()}'
          '</BlockList>',
        );
        final reassembled = BytesBuilder(copy: false);
        for (final id in blockOrder) {
          reassembled.add(uploadedBlocks[id]!);
        }
        expect(reassembled.takeBytes(), bigPayload);
      },
    );

    test(
      'uses contentLength: 0 and maxAttempts: 1 for non-idempotent POST '
      'submissions and commit calls',
      () async {
        var createCalls = 0;
        var commitCalls = 0;

        final client = MicrosoftStoreClient(
          auth: testAuth,
          sleep: (_) async {},
          transport: checked((req) async {
            if (req.uri.host == 'login.microsoftonline.com') {
              return _jsonResponse(200, {
                'access_token': 'tok-1234',
                'expires_in': '3600',
              });
            }
            if (req.method == 'POST' && req.uri.path.endsWith('/submissions')) {
              createCalls++;
              expect(req.resolvedContentLength, 0);
              return ShipHttpResponse(statusCode: 503);
            }
            if (req.method == 'POST' && req.uri.path.endsWith('/commit')) {
              commitCalls++;
              expect(req.resolvedContentLength, 0);
              return ShipHttpResponse(statusCode: 500);
            }
            fail('unexpected ${req.method} ${req.uri}');
          }),
        );

        final ctx = makeContext();
        await expectLater(
          client.createSubmission(ctx, '9APP'),
          throwsA(
            isA<ShipHttpException>().having((e) => e.statusCode, 'code', 503),
          ),
        );
        expect(createCalls, 1);

        await expectLater(
          client.commitSubmission(ctx, '9APP', 'sub-1'),
          throwsA(
            isA<ShipHttpException>().having((e) => e.statusCode, 'code', 500),
          ),
        );
        expect(commitCalls, 1);
      },
    );
  });

  group('uploadToMicrosoftStore full Partner Center flow', () {
    test(
      'executes full submission lifecycle, streams .msixupload without Bearer '
      'header on SAS URL, updates packages & listings, and polls to Published',
      () async {
        final msix = writeSampleMsix('MyApp_1.4.0.0_x64.msix');
        final requests = <String>[];
        Map<String, Object?>? putSubmissionPayload;
        Map<String, String>? sasHeaders;
        Uri? sasRequestUri;
        Uint8List? uploadedBlobBytes;
        int? uploadedContentLength;
        var statusPollCount = 0;

        Future<ShipHttpResponse> transport(ShipHttpRequest req) async {
          requests.add('${req.method} ${req.uri.host}${req.uri.path}');

          if (req.uri.host == 'login.microsoftonline.com') {
            return _jsonResponse(200, {
              'access_token': 'partner-center-bearer-999',
              'expires_in': '3600',
            });
          }

          if (req.uri.host == 'blob.core.windows.net') {
            // CRITICAL: Bearer token must NEVER leak to Azure Blob SAS URL!
            sasHeaders = Map<String, String>.from(req.headers);
            sasRequestUri = req.uri;
            expect(req.bodyStream, isNotNull);
            expect(req.bodyBytes, isNull);
            uploadedContentLength = req.contentLength;
            uploadedBlobBytes = await _readRequestBody(req);
            return ShipHttpResponse(statusCode: 201);
          }

          expect(
            req.headers['Authorization'],
            'Bearer partner-center-bearer-999',
          );

          if (req.method == 'GET' &&
              req.uri.path == '/v1.0/my/applications/9NBLGGH4R315') {
            return _jsonResponse(200, {
              'id': '9NBLGGH4R315',
              'pendingApplicationSubmission': null,
            });
          }

          if (req.method == 'POST' &&
              req.uri.path ==
                  '/v1.0/my/applications/9NBLGGH4R315/submissions') {
            expect(req.resolvedContentLength, 0);
            return _jsonResponse(201, {
              'id': 'sub-42',
              'fileUploadUrl':
                  'https://blob.core.windows.net/uploads/sub42.zip'
                  '?sig=SAS+KEY==',
              'packageDeliveryOptions': {'isMandatoryUpdate': false},
              'applicationPackages': [
                _storePackage(
                  id: 'old-pkg-1',
                  fileName: 'MyApp_1.3.0.0_x64.msix',
                  version: '1.3.0.0',
                ),
              ],
              'listings': {
                'en-us': {
                  'baseListing': {
                    'title': 'My App',
                    'releaseNotes': 'Old notes',
                  },
                },
              },
            });
          }

          if (req.method == 'PUT' &&
              req.uri.path ==
                  '/v1.0/my/applications/9NBLGGH4R315/submissions/sub-42') {
            final raw = utf8.decode(await _readRequestBody(req));
            putSubmissionPayload = jsonDecode(raw) as Map<String, Object?>;
            return _jsonResponse(200, putSubmissionPayload!);
          }

          if (req.method == 'POST' &&
              req.uri.path ==
                  '/v1.0/my/applications/9NBLGGH4R315/submissions/sub-42/commit') {
            expect(req.resolvedContentLength, 0);
            return _jsonResponse(202, {'status': 'CommitStarted'});
          }

          if (req.method == 'GET' &&
              req.uri.path ==
                  '/v1.0/my/applications/9NBLGGH4R315/submissions/sub-42/status') {
            statusPollCount++;
            return switch (statusPollCount) {
              1 => _jsonResponse(200, {'status': 'PreProcessing'}),
              2 => _jsonResponse(200, {'status': 'Certification'}),
              _ => _jsonResponse(200, {'status': 'Published'}),
            };
          }

          fail('unexpected HTTP request: ${req.method} ${req.uri}');
        }

        final ctx = makeContext();
        final publishDate = DateTime.utc(2026, 7, 1, 15, 30);
        final result = await uploadToMicrosoftStore(
          ctx,
          target: MicrosoftStoreTarget(
            applicationId: '9NBLGGH4R315',
            auth: testAuth,
            publishMode: MicrosoftStorePublishMode.specificDate,
            targetPublishDate: publishDate,
            gradualRolloutPercentage: 25,
            releaseNotes: const InlineReleaseNotes({
              'en-US': 'Bug fixes and speed improvements.',
              'de-DE': 'Fehlerbehebungen.',
            }),
            waitForCertification: true,
            waits: const [Duration.zero, Duration.zero, Duration.zero],
          ),
          packagePath: msix.path,
          transport: checked(transport),
          sleep: (_) async {},
        );

        expect(result.applicationId, '9NBLGGH4R315');
        expect(result.submissionId, 'sub-42');
        expect(result.packageFileName, 'MyApp_1.4.0.0_x64.msix');
        expect(result.committed, isTrue);
        expect(result.finalStatus?.isPublished, isTrue);

        // Verify exact request order.
        expect(requests, [
          'POST login.microsoftonline.com/tenant-1234/oauth2/token',
          'GET manage.devcenter.microsoft.com/v1.0/my/applications/9NBLGGH4R315',
          'POST manage.devcenter.microsoft.com/v1.0/my/applications/9NBLGGH4R315/submissions',
          'PUT manage.devcenter.microsoft.com/v1.0/my/applications/9NBLGGH4R315/submissions/sub-42',
          'PUT blob.core.windows.net/uploads/sub42.zip',
          'POST manage.devcenter.microsoft.com/v1.0/my/applications/9NBLGGH4R315/submissions/sub-42/commit',
          'GET manage.devcenter.microsoft.com/v1.0/my/applications/9NBLGGH4R315/submissions/sub-42/status',
          'GET manage.devcenter.microsoft.com/v1.0/my/applications/9NBLGGH4R315/submissions/sub-42/status',
          'GET manage.devcenter.microsoft.com/v1.0/my/applications/9NBLGGH4R315/submissions/sub-42/status',
        ]);

        // Verify SAS upload headers had BlockBlob, normalized + -> %2B, and NO
        // Authorization header.
        expect(sasRequestUri?.query, 'sig=SAS%2BKEY==');
        expect(sasHeaders?['x-ms-blob-type'], 'BlockBlob');
        expect(
          sasHeaders?.keys.map((k) => k.toLowerCase()),
          isNot(contains('authorization')),
        );
        expect(uploadedContentLength, uploadedBlobBytes!.length);

        // Verify uploaded blob is a valid .msixupload ZIP containing the MSIX.
        final uploadedZip = ZipReader.fromBytes(uploadedBlobBytes!);
        expect(uploadedZip.containsEntry('MyApp_1.4.0.0_x64.msix'), isTrue);
        expect(
          uploadedZip.readEntry('MyApp_1.4.0.0_x64.msix')!.bytes,
          msix.readAsBytesSync(),
        );

        // Verify PUT payload updated packages, release notes, publish mode &
        // rollout nested under packageDeliveryOptions.
        final pkgs =
            putSubmissionPayload!['applicationPackages']! as List<Object?>;
        expect(pkgs, hasLength(2));
        expect(
          (pkgs[0]! as Map<String, Object?>)['fileStatus'],
          'PendingDelete',
        );
        expect(
          (pkgs[1]! as Map<String, Object?>)['fileName'],
          'MyApp_1.4.0.0_x64.msix',
        );
        expect(
          (pkgs[1]! as Map<String, Object?>)['fileStatus'],
          'PendingUpload',
        );

        // Only existing listing `en-us` is patched; unmatched `de-DE` is
        // skipped with a warning (never synthesized as an invalid skeleton).
        final listings =
            putSubmissionPayload!['listings']! as Map<String, Object?>;
        expect(
          ((listings['en-us']! as Map<String, Object?>)['baseListing']!
              as Map<String, Object?>)['releaseNotes'],
          'Bug fixes and speed improvements.',
        );
        expect(listings.containsKey('de-de'), isFalse);
        expect(
          logs.any((l) => l.contains('de-DE') && l.contains('warning')),
          isTrue,
        );

        expect(putSubmissionPayload!['targetPublishMode'], 'SpecificDate');
        expect(
          putSubmissionPayload!['targetPublishDate'],
          publishDate.toIso8601String(),
        );
        expect(putSubmissionPayload!.containsKey('packageRollout'), isFalse);
        expect(putSubmissionPayload!['packageDeliveryOptions'], {
          'isMandatoryUpdate': false,
          'packageRollout': {
            'isPackageRollout': true,
            'packageRolloutPercentage': 25.0,
          },
        });
      },
    );

    test(
      'clears targetPublishDate for non-specificDate modes, treats '
      'PendingPublication as success for Manual/SpecificDate, and rejects '
      'zero-match release notes locales',
      () async {
        final msix = writeSampleMsix('app.msix');
        Map<String, Object?>? capturedPut;
        var putCalled = false;

        ShipHttpTransport makeTransport({
          required String finalStatus,
          Map<String, Object?>? listings,
        }) => (req) async {
          if (req.uri.host == 'login.microsoftonline.com') {
            return _jsonResponse(200, {
              'access_token': 'tok-1234',
              'expires_in': '3600',
            });
          }
          if (req.uri.host == 'blob.core.windows.net') {
            await _readRequestBody(req);
            return ShipHttpResponse(statusCode: 201);
          }
          if (req.method == 'GET' && req.uri.path.endsWith('/9APP')) {
            return _jsonResponse(200, {'id': '9APP'});
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/submissions')) {
            return _jsonResponse(201, {
              'id': 'sub-9',
              'fileUploadUrl': 'https://blob.core.windows.net/u.zip?sig=x',
              'targetPublishDate': '2020-01-01T00:00:00Z',
              'listings': ?listings,
            });
          }
          if (req.method == 'PUT') {
            putCalled = true;
            capturedPut =
                jsonDecode(utf8.decode(await _readRequestBody(req)))
                    as Map<String, Object?>;
            return _jsonResponse(200, capturedPut!);
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/commit')) {
            return _jsonResponse(202, {});
          }
          if (req.method == 'GET' && req.uri.path.endsWith('/status')) {
            return _jsonResponse(200, {'status': finalStatus});
          }
          fail('unexpected ${req.method} ${req.uri}');
        };

        // 1. Manual publishMode: clears stale targetPublishDate to null and
        // succeeds when status reaches PendingPublication.
        final manualResult = await uploadToMicrosoftStore(
          makeContext(),
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            publishMode: MicrosoftStorePublishMode.manual,
            waitForCertification: true,
            waits: [Duration.zero],
          ),
          packagePath: msix.path,
          transport: checked(makeTransport(finalStatus: 'PendingPublication')),
          sleep: (_) async {},
        );
        expect(capturedPut!['targetPublishMode'], 'Manual');
        expect(capturedPut!.containsKey('targetPublishDate'), isTrue);
        expect(capturedPut!['targetPublishDate'], isNull);
        expect(manualResult.finalStatus?.isPendingPublication, isTrue);
        expect(manualResult.finalStatus?.isPublished, isFalse);

        // 2. Immediate publishMode: PendingPublication is still pending, so
        // polling times out with ExitCode.continuationFailed rather than
        // claiming Published.
        final immediateVerb = microsoftStoreUpload(
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            waitForCertification: true,
            waits: [Duration.zero],
          ),
          packagePath: msix.path,
          transport: checked(makeTransport(finalStatus: 'PendingPublication')),
          sleep: (_) async {},
        );
        expect(
          await immediateVerb(makeContext()),
          ExitCode.continuationFailed,
        );

        // 3. Zero provided locales matching non-empty created['listings']
        // throws ShipException(invalidFile) before PUT.
        putCalled = false;
        await expectLater(
          uploadToMicrosoftStore(
            makeContext(),
            target: const MicrosoftStoreTarget(
              applicationId: '9APP',
              auth: testAuth,
              releaseNotes: InlineReleaseNotes({'fr-FR': 'Notes'}),
            ),
            packagePath: msix.path,
            transport: checked(
              makeTransport(
                finalStatus: 'Published',
                listings: {
                  'en-us': {
                    'baseListing': {'title': 'App'},
                  },
                },
              ),
            ),
            sleep: (_) async {},
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
        expect(putCalled, isFalse);
      },
    );

    test(
      'refuses pending submission by default and deletes when '
      'deletePendingSubmission: true',
      () async {
        final msix = writeSampleMsix('app.msix');
        var deletedId = '';

        Future<ShipHttpResponse> transport(ShipHttpRequest req) async {
          if (req.uri.host == 'login.microsoftonline.com') {
            return _jsonResponse(200, {
              'access_token': 'tok',
              'expires_in': '3600',
            });
          }
          if (req.uri.host == 'blob.core.windows.net') {
            await _readRequestBody(req);
            return ShipHttpResponse(statusCode: 201);
          }
          if (req.method == 'GET' &&
              req.uri.path == '/v1.0/my/applications/9APP') {
            return _jsonResponse(200, {
              'id': '9APP',
              'pendingApplicationSubmission': {'id': 'pending-99'},
            });
          }
          if (req.method == 'DELETE' &&
              req.uri.path ==
                  '/v1.0/my/applications/9APP/submissions/pending-99') {
            deletedId = 'pending-99';
            return ShipHttpResponse(statusCode: 204);
          }
          if (req.method == 'POST' &&
              req.uri.path == '/v1.0/my/applications/9APP/submissions') {
            return _jsonResponse(201, {
              'id': 'sub-100',
              'fileUploadUrl': 'https://blob.core.windows.net/u.zip?sig=x',
              'applicationPackages': <Object?>[],
            });
          }
          if (req.method == 'PUT') {
            return _jsonResponse(200, {});
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/commit')) {
            return _jsonResponse(202, {});
          }
          if (req.method == 'GET' && req.uri.path.endsWith('/status')) {
            return _jsonResponse(200, {'status': 'PreProcessing'});
          }
          fail('unexpected ${req.method} ${req.uri}');
        }

        final ctx = makeContext();

        // Refuses when deletePendingSubmission == false.
        await expectLater(
          uploadToMicrosoftStore(
            ctx,
            target: const MicrosoftStoreTarget(
              applicationId: '9APP',
              auth: testAuth,
            ),
            packagePath: msix.path,
            transport: checked(transport),
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having((e) => e.message, 'pending id', contains('pending-99')),
          ),
        );
        expect(deletedId, isEmpty);

        // Deletes pending submission and commits when deletePendingSubmission
        // is true.
        final res = await uploadToMicrosoftStore(
          ctx,
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            deletePendingSubmission: true,
          ),
          packagePath: msix.path,
          transport: checked(transport),
        );
        expect(deletedId, 'pending-99');
        expect(res.submissionId, 'sub-100');
      },
    );

    test(
      'refuses release notes > 1500 chars BEFORE making any HTTP calls',
      () async {
        final msix = writeSampleMsix('app.msix');
        var httpCalls = 0;

        final verb = microsoftStoreUpload(
          target: MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            releaseNotes: InlineReleaseNotes({
              'en-US': 'a' * (microsoftStoreReleaseNotesMaxChars + 1),
            }),
          ),
          packagePath: msix.path,
          transport: checked((_) async {
            httpCalls++;
            return _jsonResponse(200, {});
          }),
        );

        final ctx = makeContext();
        expect(await verb(ctx), ExitCode.invalidFile);
        expect(httpCalls, 0);
      },
    );

    test(
      'returns ExitCode.continuationFailed (4) on PublishFailed, timeout, and '
      'interrupt after commit',
      () async {
        final msix = writeSampleMsix('app.msix');

        ShipHttpTransport makeTransport(
          Map<String, Object?> statusPayload, {
          int statusCode = 200,
        }) => (req) async {
          if (req.uri.host == 'login.microsoftonline.com') {
            return _jsonResponse(200, {
              'access_token': 'tok',
              'expires_in': '3600',
            });
          }
          if (req.uri.host == 'blob.core.windows.net') {
            await _readRequestBody(req);
            return ShipHttpResponse(statusCode: 201);
          }
          if (req.method == 'GET' && req.uri.path.endsWith('/9APP')) {
            return _jsonResponse(200, {'id': '9APP'});
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/submissions')) {
            return _jsonResponse(201, {
              'id': 'sub-7',
              'fileUploadUrl': 'https://blob.core.windows.net/u.zip?sig=x',
            });
          }
          if (req.method == 'PUT') {
            return _jsonResponse(200, {});
          }
          if (req.method == 'POST' && req.uri.path.endsWith('/commit')) {
            return _jsonResponse(202, {});
          }
          if (req.method == 'GET' && req.uri.path.endsWith('/status')) {
            return _jsonResponse(statusCode, statusPayload);
          }
          fail('unexpected ${req.method} ${req.uri}');
        };

        // 1. PublishFailed -> ExitCode.continuationFailed (4)
        final failVerb = microsoftStoreUpload(
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            waitForCertification: true,
            waits: [Duration.zero],
          ),
          packagePath: msix.path,
          transport: checked(
            makeTransport({
              'status': 'PublishFailed',
              'statusDetails': {
                'errors': [
                  {'code': 'InvalidPackage', 'details': 'Cert check failed'},
                ],
              },
            }),
          ),
          sleep: (_) async {},
        );
        expect(await failVerb(makeContext()), ExitCode.continuationFailed);

        // 2. Timeout -> ExitCode.continuationFailed (4)
        final timeoutVerb = microsoftStoreUpload(
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            waitForCertification: true,
            waits: [Duration.zero, Duration.zero],
          ),
          packagePath: msix.path,
          transport: checked(makeTransport({'status': 'Certification'})),
          sleep: (_) async {},
        );
        expect(await timeoutVerb(makeContext()), ExitCode.continuationFailed);

        // 3. Interrupted during post-commit polling -> ExitCode 4.
        var interrupted = false;
        final interruptSignal = Completer<void>();
        final interruptCtx = makeContext(
          isInterrupted: () => interrupted,
          interrupted: interruptSignal.future,
        );
        final interruptVerb = microsoftStoreUpload(
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            waitForCertification: true,
            waits: [Duration.zero, Duration(seconds: 10)],
          ),
          packagePath: msix.path,
          transport: checked((req) async {
            final res = await makeTransport({'status': 'PreProcessing'})(req);
            if (req.uri.path.endsWith('/status')) {
              interrupted = true;
              if (!interruptSignal.isCompleted) {
                interruptSignal.complete();
              }
            }
            return res;
          }),
          sleep: (_) async {},
        );
        expect(await interruptVerb(interruptCtx), ExitCode.continuationFailed);

        // 4. HTTP error while polling after commit -> ExitCode 4.
        final httpErrVerb = microsoftStoreUpload(
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            waitForCertification: true,
            waits: [Duration.zero],
          ),
          packagePath: msix.path,
          transport: checked(
            makeTransport({
              'message': 'submission not found',
            }, statusCode: 404),
          ),
          sleep: (_) async {},
        );
        expect(await httpErrVerb(makeContext()), ExitCode.continuationFailed);
      },
    );
  });

  group('a commit nobody can vouch for', () {
    /// Runs an upload whose `:commit` answers with [commit] and whose status
    /// reads get [status]; records the requests.
    Future<(int, List<String>)> upload({
      required Future<ShipHttpResponse> Function() commit,
      int status = 200,
      bool Function()? isInterrupted,
    }) async {
      final msix = writeSampleMsix('app.msix');
      final calls = <String>[];
      final verb = microsoftStoreUpload(
        target: const MicrosoftStoreTarget(
          applicationId: '9APP',
          auth: testAuth,
        ),
        packagePath: msix.path,
        sleep: (_) async {},
        transport: (req) async {
          final path = req.uri.path;
          calls.add('${req.method} $path');
          if (req.uri.host == 'login.microsoftonline.com') {
            return _jsonResponse(200, {
              'access_token': 'tok',
              'expires_in': '3600',
            });
          }
          if (req.uri.host == 'blob.core.windows.net') {
            await _readRequestBody(req);
            return ShipHttpResponse(statusCode: 201);
          }
          if (req.method == 'POST' && path.endsWith('/commit')) {
            return commit();
          }
          if (path.endsWith('/status')) {
            return _jsonResponse(status, {'status': 'PendingCommit'});
          }
          if (req.method == 'POST' && path.endsWith('/submissions')) {
            return _jsonResponse(201, {
              'id': 'sub-7',
              'fileUploadUrl': 'https://blob.core.windows.net/u.zip?sig=x',
            });
          }
          return _jsonResponse(200, {'id': '9APP'});
        },
      );
      final code = await verb(makeContext(isInterrupted: isInterrupted));
      return (code, calls);
    }

    test(
      'answers 4 and keeps the submission when Ctrl-C meets the commit',
      () async {
        var interrupted = false;
        final (code, calls) = await upload(
          isInterrupted: () => interrupted,
          commit: () async {
            interrupted = true;
            return _jsonResponse(202, {});
          },
        );
        expect(code, ExitCode.continuationFailed);
        expect(calls.where((c) => c.startsWith('DELETE')), isEmpty);
        expect(logs.join('\n'), contains('check Partner Center'));
      },
    );

    test('answers 4 and keeps the submission when the commit got no answer '
        'and the status cannot be read', () async {
      final (code, calls) = await upload(
        commit: () async => ShipHttpResponse(statusCode: 500),
        status: 403,
      );
      expect(code, ExitCode.continuationFailed);
      expect(calls.where((c) => c.startsWith('DELETE')), isEmpty);
      expect(logs.join('\n'), contains('check Partner Center'));
    });
  });

  group('uploadWithMsstoreCli & microsoftStoreCliUpload', () {
    for (final (noCommit, cliExit, expected) in [
      (false, ExitCode.success, ExitCode.continuationFailed),
      (false, ExitCode.taskFailed, ExitCode.continuationFailed),
      (true, ExitCode.success, ExitCode.taskFailed),
    ]) {
      test('Ctrl-C with msstore exiting $cliExit answers $expected when '
          'noCommit is $noCommit', () async {
        final exe = File(p.join(root.path, 'setup.exe'))..writeAsBytesSync([1]);
        var interrupted = false;
        final code =
            await shipVerb(
              'upload',
              (c) => uploadWithMsstoreCli(
                c,
                inputPath: exe.path,
                noCommit: noCommit,
              ),
            )(
              makeContext(
                tools: {'msstore': 'msstore'},
                isInterrupted: () => interrupted,
                onRun: (argv, cwd) async {
                  interrupted = true;
                  return cliExit;
                },
              ),
            );
        expect(code, expected);
        if (!noCommit) {
          expect(logs.join('\n'), contains('check Partner Center'));
        }
      });
    }

    test('does not start msstore when already interrupted', () async {
      final exe = File(p.join(root.path, 'setup.exe'))..writeAsBytesSync([1]);
      var ran = false;
      final code =
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(
              c,
              inputPath: exe.path,
            ),
          )(
            makeContext(
              tools: {'msstore': 'msstore'},
              isInterrupted: () => true,
              onRun: (argv, cwd) async {
                ran = true;
                return ExitCode.success;
              },
            ),
          );
      expect(code, ExitCode.taskFailed);
      expect(ran, isFalse);
    });

    test('returns ExitCode.missingTool (3) when msstore is absent', () async {
      final exe = File(p.join(root.path, 'setup.exe'))..writeAsBytesSync([1]);
      final ctx = makeContext();
      final verb = microsoftStoreCliUpload(inputPath: exe.path);
      expect(await verb(ctx), ExitCode.missingTool);
    });

    test('invokes msstore publish with product/flight/rollout flags', () async {
      final exe = File(p.join(root.path, 'setup.exe'))..writeAsBytesSync([1]);
      final ran = <List<String>>[];
      final ctx = makeContext(
        tools: {'msstore': r'C:\Tools\msstore.exe'},
        onRun: (argv, cwd) async {
          ran.add(argv);
          return ExitCode.success;
        },
      );

      final code = await shipVerb(
        'upload',
        (c) => uploadWithMsstoreCli(
          c,
          inputPath: exe.path,
          appId: '9NBLGGH4R315',
          flightId: 'flight-beta',
          packageRolloutPercentage: 15,
          noCommit: true,
        ),
      )(ctx);

      expect(code, ExitCode.success);
      expect(ran.single, [
        r'C:\Tools\msstore.exe',
        'publish',
        exe.path,
        '-id',
        '9NBLGGH4R315',
        '-f',
        'flight-beta',
        '-prp',
        '15',
        '--noCommit',
      ]);
    });

    test(
      'passes the package positionally (never -i), allows HTTPS URLs, and '
      'normalizes non-zero msstore exit codes to ExitCode.taskFailed',
      () async {
        final msix = writeSampleMsix('app.msix');
        final uploadZip = File(p.join(root.path, 'app.msixupload'))
          ..writeAsBytesSync([1, 2, 3]);
        final ran = <List<String>>[];
        var nextExitCode = ExitCode.success;
        final ctx = makeContext(
          tools: {'msstore': r'C:\Tools\msstore.exe'},
          onRun: (argv, cwd) async {
            ran.add(argv);
            return nextExitCode;
          },
        );

        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(c, inputPath: msix.path, appId: '9APP'),
          )(ctx),
          ExitCode.success,
        );
        expect(ran.last, [
          r'C:\Tools\msstore.exe',
          'publish',
          msix.path,
          '-id',
          '9APP',
        ]);

        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(c, inputPath: uploadZip.path),
          )(ctx),
          ExitCode.success,
        );
        expect(ran.last, [
          r'C:\Tools\msstore.exe',
          'publish',
          uploadZip.path,
        ]);

        // Developer-hosted HTTPS URL is accepted without local file lookup.
        const httpsUrl = 'https://downloads.example.com/myapp-setup.exe';
        expect(
          await shipVerb(
            'upload',
            (c) =>
                uploadWithMsstoreCli(c, inputPath: httpsUrl, appId: '9WIN32'),
          )(ctx),
          ExitCode.success,
        );
        expect(ran.last, [
          r'C:\Tools\msstore.exe',
          'publish',
          httpsUrl,
          '-id',
          '9WIN32',
        ]);

        // Non-zero exit codes (including 3, which collides with missingTool!)
        // normalize to ExitCode.taskFailed.
        nextExitCode = 3;
        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(c, inputPath: msix.path),
          )(ctx),
          ExitCode.taskFailed,
        );
        nextExitCode = 42;
        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(c, inputPath: msix.path),
          )(ctx),
          ExitCode.taskFailed,
        );
      },
    );

    test(
      'returns ExitCode.invalidFile (2) on missing input, insecure HTTP URL, '
      'flag-like arg, or out-of-range rollout percentage',
      () async {
        final exe = File(p.join(root.path, 'setup.exe'))..writeAsBytesSync([1]);
        final ctx = makeContext(tools: {'msstore': '/usr/bin/msstore'});
        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(c, inputPath: 'does-not-exist.exe'),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(c, inputPath: '--evil-flag'),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(
              c,
              inputPath: 'http://insecure.example.com/setup.exe',
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(
              c,
              inputPath: exe.path,
              packageRolloutPercentage: 0,
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
        expect(
          await shipVerb(
            'upload',
            (c) => uploadWithMsstoreCli(
              c,
              inputPath: exe.path,
              packageRolloutPercentage: 101,
            ),
          )(ctx),
          ExitCode.invalidFile,
        );
      },
    );
  });

  group('a path that leaves the repository is refused', () {
    test('Microsoft Store package', () async {
      final outside = outsideRoot('app.msix');
      var requests = 0;

      await expectLater(
        uploadToMicrosoftStore(
          makeContext(),
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
          ),
          packagePath: outside.path,
          transport: (req) async {
            requests++;
            return ShipHttpResponse(statusCode: 500);
          },
          sleep: (_) async {},
        ),
        refusedAsOutside('Microsoft Store package'),
      );
      expect(requests, 0);
    });

    test('msstore inputPath', () async {
      final outside = outsideRoot('app.msix');
      final ctx = makeContext(tools: {'msstore': '/usr/bin/msstore'});

      await expectLater(
        uploadWithMsstoreCli(ctx, inputPath: outside.path),
        refusedAsOutside('msstore inputPath'),
      );
    });
  });

  group('uploadToMicrosoftStore failure handling', () {
    File writeVersionedMsix(String version) {
      final file = File(p.join(root.path, 'app.msix'));
      writeZipFile(file, [
        ZipEntry(
          name: 'AppxManifest.xml',
          bytes: Uint8List.fromList(
            utf8.encode(
              '<Package><Identity Name="A" Version="$version" '
              'ProcessorArchitecture="x64" /></Package>',
            ),
          ),
        ),
      ]);
      return file;
    }

    /// A Partner Center double. [calls] holds `METHOD path` per request.
    ({
      Future<ShipHttpResponse> Function(ShipHttpRequest) transport,
      List<String> calls,
    })
    fakeStore({
      List<Object?> packages = const [],
      int blobStatus = 201,
      Exception? blobError,
      ShipHttpResponse Function()? commit,
      List<String> statuses = const [],
      int deleteStatus = 204,
    }) {
      final calls = <String>[];
      var statusIndex = 0;
      Future<ShipHttpResponse> transport(ShipHttpRequest req) async {
        calls.add('${req.method} ${req.uri.host}${req.uri.path}');
        if (req.uri.host == 'login.microsoftonline.com') {
          return _jsonResponse(200, {'access_token': 'tok'});
        }
        if (req.uri.host == 'blob.core.windows.net') {
          await _readRequestBody(req);
          if (blobError != null) {
            throw blobError;
          }
          return ShipHttpResponse(statusCode: blobStatus);
        }
        final path = req.uri.path;
        if (req.method == 'GET' && path == '/v1.0/my/applications/9APP') {
          return _jsonResponse(200, {'id': '9APP'});
        }
        if (req.method == 'POST' &&
            path == '/v1.0/my/applications/9APP/submissions') {
          return _jsonResponse(201, {
            'id': 'sub-100',
            'fileUploadUrl': 'https://blob.core.windows.net/u.zip?sig=x',
            'applicationPackages': packages,
          });
        }
        if (req.method == 'DELETE') {
          return ShipHttpResponse(statusCode: deleteStatus);
        }
        if (req.method == 'PUT') {
          return _jsonResponse(200, {});
        }
        if (path.endsWith('/commit')) {
          return commit?.call() ?? _jsonResponse(202, {});
        }
        if (path.endsWith('/status')) {
          // Past the list, the Store has taken the commit and is checking
          // the package.
          final status = statuses.isEmpty
              ? 'PreProcessing'
              : statuses[statusIndex < statuses.length
                    ? statusIndex++
                    : statuses.length - 1];
          return _jsonResponse(200, {'status': status});
        }
        fail('unexpected ${req.method} ${req.uri}');
      }

      return (transport: transport, calls: calls);
    }

    Future<Object?> upload(
      File msix,
      Future<ShipHttpResponse> Function(ShipHttpRequest) transport, {
      bool wait = false,
    }) async {
      try {
        return await uploadToMicrosoftStore(
          makeContext(),
          target: MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            waitForCertification: wait,
            waits: const [Duration.zero, Duration.zero],
          ),
          packagePath: msix.path,
          transport: checked(transport),
          sleep: (_) async {},
        );
      } on ShipException catch (error) {
        return error;
      }
    }

    const apiHost = 'manage.devcenter.microsoft.com';
    const deleteCall =
        'DELETE $apiHost/v1.0/my/applications/9APP/submissions/sub-100';

    test('deletes its own submission when the blob upload fails', () async {
      final store = fakeStore(blobStatus: 403);
      final result = await upload(writeSampleMsix('app.msix'), store.transport);
      expect(result, isA<ShipException>());
      expect((result! as ShipException).exitCode, ExitCode.taskFailed);
      expect(store.calls, contains(deleteCall));
      expect(store.calls.where((c) => c.contains('/commit')), isEmpty);
    });

    test('names the submission when deleting it fails too', () async {
      final store = fakeStore(blobStatus: 403, deleteStatus: 500);
      final result = await upload(writeSampleMsix('app.msix'), store.transport);
      final error = result! as ShipException;
      expect(error.exitCode, ExitCode.taskFailed);
      expect(error.message, contains('sub-100'));
      expect(error.message, contains('remove it in Partner Center'));
    });

    // A full disk or an unreadable package is not a `ShipException`.
    const diskFull = FileSystemException('No space left on device');

    for (final (name, deleteStatus, expected) in [
      ('deletes the submission', 204, 'No space left on device'),
      ('names the submission it could not delete', 500, 'sub-100'),
    ]) {
      test('$name when the upload fails with a file error', () async {
        final store = fakeStore(
          blobError: diskFull,
          deleteStatus: deleteStatus,
        );
        final result = await upload(
          writeSampleMsix('app.msix'),
          store.transport,
        );
        final error = result! as ShipException;
        expect(error.exitCode, ExitCode.taskFailed);
        expect(error.message, contains(expected));
        expect(error.cause, same(diskFull));
        expect(store.calls, contains(deleteCall));
        expect(store.calls.where((c) => c.contains('/commit')), isEmpty);
      });
    }

    test('deletes the submission and exits 1 when commit is refused', () async {
      final store = fakeStore(commit: () => _jsonResponse(400, {'code': 'x'}));
      final result = await upload(writeSampleMsix('app.msix'), store.transport);
      expect((result! as ShipException).exitCode, ExitCode.taskFailed);
      expect(store.calls, contains(deleteCall));
    });

    test('commit 5xx with status PendingCommit is exit 1 and deleted, '
        'commit sent once', () async {
      final store = fakeStore(
        commit: () => _jsonResponse(503, {}),
        statuses: const ['PendingCommit'],
      );
      final result = await upload(writeSampleMsix('app.msix'), store.transport);
      expect((result! as ShipException).exitCode, ExitCode.taskFailed);
      expect(store.calls.where((c) => c.contains('/commit')), hasLength(1));
      expect(store.calls, contains(deleteCall));
    });

    test('commit 5xx with status CommitStarted counts as committed', () async {
      final store = fakeStore(
        commit: () => _jsonResponse(504, {}),
        statuses: const ['CommitStarted', 'PreProcessing'],
      );
      final result = await upload(writeSampleMsix('app.msix'), store.transport);
      expect(result, isA<MicrosoftStoreUploadResult>());
      expect(store.calls, isNot(contains(deleteCall)));
    });

    test('without waiting for certification, still waits until the Store '
        'has taken the commit, and deletes a commit it refused', () async {
      // The commit call answers with CommitStarted; CommitFailed can follow
      // (submission status docs, msstore-cli polls out of CommitStarted).
      final refused = fakeStore(
        statuses: const ['CommitStarted', 'CommitFailed'],
      );
      final refusedResult = await upload(
        writeSampleMsix('app.msix'),
        refused.transport,
      );
      expect((refusedResult! as ShipException).exitCode, ExitCode.taskFailed);
      expect(refused.calls, contains(deleteCall));

      final taken = fakeStore(
        statuses: const ['CommitStarted', 'PreProcessing'],
      );
      final takenResult = await upload(
        writeSampleMsix('app.msix'),
        taken.transport,
      );
      expect(
        (takenResult! as MicrosoftStoreUploadResult).finalStatus?.status,
        'PreProcessing',
      );
      expect(taken.calls, isNot(contains(deleteCall)));

      final stuck = fakeStore(statuses: const ['CommitStarted']);
      final stuckResult = await upload(
        writeSampleMsix('app.msix'),
        stuck.transport,
      );
      final stuckError = stuckResult! as ShipException;
      expect(stuckError.exitCode, ExitCode.continuationFailed);
      expect(stuckError.message, contains('did not finish taking the commit'));
      expect(stuck.calls, isNot(contains(deleteCall)));
    });

    for (final failed in ['CommitFailed', 'PreProcessingFailed']) {
      test('$failed after commit is exit 1, not 4', () async {
        final store = fakeStore(statuses: [failed]);
        final result = await upload(
          writeSampleMsix('app.msix'),
          store.transport,
          wait: true,
        );
        expect((result! as ShipException).exitCode, ExitCode.taskFailed);
      });
    }

    test('other terminal failures after commit stay exit 4', () async {
      final store = fakeStore(statuses: const ['CertificationFailed']);
      final result = await upload(
        writeSampleMsix('app.msix'),
        store.transport,
        wait: true,
      );
      expect(
        (result! as ShipException).exitCode,
        ExitCode.continuationFailed,
      );
    });

    test('says how to name the version of changelog notes when there is no '
        'pubspec to read it from', () async {
      final store = fakeStore();
      await expectLater(
        uploadToMicrosoftStore(
          makeContext(),
          target: const MicrosoftStoreTarget(
            applicationId: '9APP',
            auth: testAuth,
            releaseNotes: ChangelogReleaseNotes(),
          ),
          packagePath: writeSampleMsix('app.msix').path,
          transport: checked(store.transport),
        ),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having(
                (e) => e.message,
                'message',
                allOf(contains('requires `version`'), contains('pubspec.yaml')),
              ),
        ),
      );
      expect(store.calls, isEmpty);
    });

    test('refuses `client` with what only a client of its own would take, '
        'and keeps `sleep`, which the certification wait uses', () async {
      final store = fakeStore();
      final client = MicrosoftStoreClient(
        auth: testAuth,
        transport: checked(store.transport),
      );
      var waited = 0;
      Future<Object?> run({
        ShipHttpTransport? transport,
        ShipHost? host,
        DateTime Function()? now,
      }) => uploadToMicrosoftStore(
        makeContext(),
        target: const MicrosoftStoreTarget(
          applicationId: '9APP',
          auth: testAuth,
          waits: [Duration(seconds: 1)],
        ),
        packagePath: writeSampleMsix('app.msix').path,
        client: client,
        transport: transport,
        host: host,
        now: now,
        sleep: (_) async => waited++,
      );

      for (final (name, call) in [
        ('transport', () => run(transport: store.transport)),
        ('host', () => run(host: ShipHost.fake(isLinux: true))),
        ('now', () => run(now: DateTime.now)),
      ]) {
        await expectLater(
          call(),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              'cannot specify both `client` and `$name`',
            ),
          ),
        );
      }
      expect(store.calls, isEmpty);

      await run();
      expect(waited, 1);
    });

    test('answers 4 and keeps the submission when Ctrl-C meets the wait '
        'between two status reads', () async {
      final store = fakeStore();
      var interrupted = false;
      final result = await uploadToMicrosoftStore(
        makeContext(isInterrupted: () => interrupted),
        target: const MicrosoftStoreTarget(
          applicationId: '9APP',
          auth: testAuth,
          waitForCertification: true,
          waits: [Duration(seconds: 1)],
        ),
        packagePath: writeSampleMsix('app.msix').path,
        transport: checked(store.transport),
        sleep: (_) async => interrupted = true,
      ).then<Object>((r) => r, onError: (Object e) => e);
      final error = result as ShipException;
      expect(error.exitCode, ExitCode.continuationFailed);
      expect(error.message, contains('certification polling was interrupted'));
      expect(store.calls, isNot(contains(deleteCall)));
    });

    test('refuses a version already in the cloned packages before upload, '
        'exit 2', () async {
      final store = fakeStore(
        packages: [
          _storePackage(
            fileName: 'a.msix',
            version: '1.2.3.0',
          ),
        ],
      );
      final result = await upload(
        writeVersionedMsix('1.2.3.0'),
        store.transport,
      );
      final error = result! as ShipException;
      expect(error.exitCode, ExitCode.invalidFile);
      expect(error.message, contains('raise the version'));
      expect(
        store.calls.where((c) => c.contains('blob.core.windows.net')),
        isEmpty,
      );
      expect(store.calls, contains(deleteCall));
    });

    // Each is an identity the check has to read to refuse it.
    for (final MapEntry(key: name, value: identity) in const {
      'a `>` inside an attribute':
          '<Identity Name="A" Publisher="CN=a>b" Version="1.2.3.0" '
          'ProcessorArchitecture="x64" />',
      'an escaped version':
          '<Identity Name="A" Version="1.2.3&#46;0" '
          'ProcessorArchitecture="x64" />',
      'an escaped architecture':
          '<Identity Name="A" Version="1.2.3.0" '
          'ProcessorArchitecture="x&#54;4" />',
      'spaces around `=`':
          '<Identity Name="A" Version = "1.2.3.0" '
          'ProcessorArchitecture = "x64" />',
      'a namespace prefix':
          '<f:Identity Name="A" Version="1.2.3.0" '
          'ProcessorArchitecture="x64" />',
      'another letter case':
          '<identity name="A" version="1.2.3.0" '
          'processorarchitecture="x64" />',
    }.entries) {
      test('reads the identity of a manifest with $name and refuses the '
          'version the submission holds', () async {
        final file = File(p.join(root.path, 'app.msix'));
        writeZipFile(file, [
          ZipEntry(
            name: 'AppxManifest.xml',
            bytes: Uint8List.fromList(
              utf8.encode('<Package>$identity</Package>'),
            ),
          ),
        ]);
        final store = fakeStore(
          packages: [_storePackage(fileName: 'a.msix', version: '1.2.3.0')],
        );

        final result = await upload(file, store.transport);

        expect(result, isA<ShipException>());
        expect((result! as ShipException).message, contains('raise the'));
        expect(store.calls.where((c) => c.startsWith('PUT ')), isEmpty);
      });
    }

    test('a version of one part is not a package version: the check is '
        'skipped', () async {
      final store = fakeStore(
        packages: [_storePackage(fileName: 'a.msix', version: '1')],
      );
      final result = await upload(writeVersionedMsix('1'), store.transport);
      expect(result, isA<MicrosoftStoreUploadResult>());
    });

    test('an empty ProcessorArchitecture is compared with every '
        'architecture', () async {
      final file = File(p.join(root.path, 'app.msix'));
      writeZipFile(file, [
        ZipEntry(
          name: 'AppxManifest.xml',
          bytes: Uint8List.fromList(
            utf8.encode(
              '<Package><Identity Name="A" Version="1.2.3.0" '
              'ProcessorArchitecture="" /></Package>',
            ),
          ),
        ),
      ]);
      final store = fakeStore(
        packages: [_storePackage(fileName: 'a.msix', version: '1.2.3.0')],
      );
      final result = await upload(file, store.transport);
      expect((result! as ShipException).message, contains('raise the'));
    });

    // Every extension the Store takes, bare and inside an `.msixupload`.
    for (final ext in const ['.msix', '.msixbundle', '.appx', '.appxbundle']) {
      for (final wrapped in const [false, true]) {
        final what = wrapped ? '`$ext` in an `.msixupload`' : 'a bare `$ext`';
        test('takes $what and reads its version', () async {
          var file = File(p.join(root.path, 'app$ext'));
          final bytes = writeVersionedMsix('1.2.3.0').readAsBytesSync();
          file.writeAsBytesSync(bytes);
          if (wrapped) {
            file = File(p.join(root.path, 'app.msixupload'));
            writeZipFile(file, [
              ZipEntry(name: 'app$ext', bytes: bytes),
            ]);
          }
          final store = fakeStore(
            packages: [_storePackage(fileName: 'a.msix', version: '1.2.3.0')],
          );

          final result = await upload(file, store.transport);

          expect((result! as ShipException).message, contains('raise the'));
        });
      }
    }

    test('accepts a version below the cloned package: the Store takes '
        'packages in any order (package-version-numbering)', () async {
      final store = fakeStore(
        packages: [
          _storePackage(fileName: 'a.msix', version: '1.2.3.0'),
        ],
      );
      final result = await upload(
        writeVersionedMsix('1.2.2.0'),
        store.transport,
      );
      expect(result, isA<MicrosoftStoreUploadResult>());
    });

    test('accepts a higher version and ignores other architectures', () async {
      final store = fakeStore(
        packages: [
          _storePackage(
            fileName: 'a_arm64.msix',
            version: '1.2.3.0',
            architecture: 'Arm64',
          ),
          _storePackage(
            id: 'pkg-2',
            fileName: 'a_x64.msix',
            version: '1.2.2.0',
          ),
        ],
      );
      final result = await upload(
        writeVersionedMsix('1.2.3.0'),
        store.transport,
      );
      expect(result, isA<MicrosoftStoreUploadResult>());
    });

    test(
      'token exchange is repeated after 503, submission create is not',
      () async {
        var tokenCalls = 0;
        var createCalls = 0;
        Future<ShipHttpResponse> transport(ShipHttpRequest req) async {
          if (req.uri.host == 'login.microsoftonline.com') {
            return ++tokenCalls == 1
                ? ShipHttpResponse(statusCode: 503)
                : _jsonResponse(200, {'access_token': 'tok'});
          }
          if (req.method == 'GET') {
            return _jsonResponse(200, {'id': '9APP'});
          }
          createCalls++;
          return ShipHttpResponse(statusCode: 503);
        }

        final result = await upload(writeSampleMsix('app.msix'), transport);
        expect(result, isA<ShipException>());
        expect(tokenCalls, 2);
        expect(createCalls, 1);
      },
    );

    test('reads the version from AppxMetadata/AppxBundleManifest.xml in a '
        '.msixbundle inside .msixupload, not from a comment, and refuses one '
        'the submission already holds', () async {
      final bundleBytes = writeZipBytes([
        ZipEntry(
          name: 'AppxMetadata/AppxBundleManifest.xml',
          bytes: Uint8List.fromList(
            utf8.encode(
              "<?xml version='1.0'?> "
              '<!-- <Identity Version="9.9.9.0" /> --> '
              "<Bundle><Identity Version='1.2.3.0' "
              "ProcessorArchitecture='x64' /></Bundle>",
            ),
          ),
        ),
      ]);
      final uploadZip = File(p.join(root.path, 'app.msixupload'))
        ..writeAsBytesSync(
          writeZipBytes([
            ZipEntry(name: 'app.msixbundle', bytes: bundleBytes),
          ]),
        );
      final store = fakeStore(
        packages: [_storePackage(fileName: 'old.msix', version: '1.2.3.0')],
      );

      final result = await upload(uploadZip, store.transport);

      expect(result, isA<ShipException>());
      final error = result! as ShipException;
      expect(error.exitCode, ExitCode.invalidFile);
      expect(error.message, contains('1.2.3.0'));
      expect(store.calls.where((c) => c.startsWith('PUT ')), isEmpty);
      expect(store.calls, contains(deleteCall));
    });

    test('returns exit 4 without deleting on post-5xx CertificationFailed '
        'for a .msixupload', () async {
      final uploadZip = File(p.join(root.path, 'app.msixupload'))
        ..writeAsBytesSync(
          writeZipBytes([
            ZipEntry(
              name: 'app.msix',
              bytes: writeSampleMsix('app.msix').readAsBytesSync(),
            ),
          ]),
        );
      var deleted = false;
      Future<ShipHttpResponse> transport(ShipHttpRequest req) async {
        if (req.uri.host == 'login.microsoftonline.com') {
          return _jsonResponse(200, {'access_token': 'tok'});
        }
        if (req.method == 'GET' && req.uri.path.endsWith('/status')) {
          return _jsonResponse(200, {'status': 'CertificationFailed'});
        }
        if (req.method == 'GET') {
          return _jsonResponse(200, {'id': '9APP'});
        }
        if (req.method == 'POST' && req.uri.path.endsWith('/commit')) {
          return ShipHttpResponse(statusCode: 503);
        }
        if (req.method == 'POST') {
          return _jsonResponse(201, {
            'id': 'SUB1',
            'status': 'PendingCommit',
            'fileUploadUrl': 'https://blob.example.com/pkg?sig=s',
          });
        }
        if (req.method == 'PUT' && req.uri.host == 'blob.example.com') {
          return ShipHttpResponse(statusCode: 201);
        }
        if (req.method == 'PUT') {
          return _jsonResponse(200, {'id': 'SUB1', 'status': 'PendingCommit'});
        }
        if (req.method == 'DELETE') {
          deleted = true;
          return ShipHttpResponse(statusCode: 200);
        }
        return _jsonResponse(200, {});
      }

      final result = await upload(uploadZip, transport);
      expect(
        result,
        isA<ShipException>().having(
          (e) => e.exitCode,
          'exitCode',
          ExitCode.continuationFailed,
        ),
      );
      expect(deleted, isFalse);
    });
  });

  // Last in the file, so it sees every test above; a run narrowed with
  // `--name` skips it rather than failing on the tests it left out.
  test('the tests above exercise every operation of the contract', () {
    // Otherwise the fixture describes calls nothing checks.
    expect(
      contract.operationIds.toSet().difference(contract.seenOperations),
      isEmpty,
      reason: 'operations in the contract that no test exercised',
    );
  });
}
