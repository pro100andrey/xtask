// A fake HttpClientRequest is an IOSink, and closing it is the job of the code
// under test.
// ignore_for_file: close_sinks

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/http_transport.dart';

void main() {
  VerbContext makeContext({
    required List<String> logs,
    bool Function()? isInterrupted,
    Future<void>? interrupted,
  }) => VerbContext(
    args: const [],
    env: const {},
    root: '/tmp',
    workingDirectory: '/tmp',
    log: logs.add,
    start: (_, {workingDirectory}) async => ExitCode.success,
    isInterrupted: isInterrupted,
    interrupted: interrupted,
  );

  group('ShipHttpRequest & ShipHttpResponse', () {
    test('validates request invariants', () {
      expect(
        () => ShipHttpRequest(method: ' ', uri: Uri.parse('https://a.test')),
        throwsArgumentError,
      );
      expect(
        () => ShipHttpRequest(
          method: 'POST',
          uri: Uri.parse('https://a.test'),
          bodyBytes: Uint8List(1),
          bodyStream: const Stream.empty(),
        ),
        throwsArgumentError,
      );
      expect(
        () => ShipHttpRequest(
          method: 'PUT',
          uri: Uri.parse('https://a.test'),
          contentLength: -1,
        ),
        throwsArgumentError,
      );
      expect(
        () => ShipHttpRequest(
          method: 'GET',
          uri: Uri.parse('https://a.test'),
          timeout: Duration.zero,
        ),
        throwsArgumentError,
      );
      expect(
        () => ShipHttpRequest(
          method: 'POST',
          uri: Uri.parse('https://a.test'),
          bodyBytes: Uint8List(4),
          contentLength: 5,
        ),
        throwsArgumentError,
      );
      expect(
        () => DartIoShipHttpClient(connectionTimeout: Duration.zero),
        throwsArgumentError,
      );
      expect(
        () => DartIoShipHttpClient(defaultTimeout: Duration.zero),
        throwsArgumentError,
      );
    });

    test('normalizes headers and parses bodyText / jsonMap', () {
      final response = ShipHttpResponse(
        statusCode: 201,
        headers: const {'Content-Type': 'application/json', 'Retry-After': '3'},
        bodyBytes: Uint8List.fromList(utf8.encode('{"id":"abc","ok":true}')),
      );
      expect(response.isSuccess, isTrue);
      expect(response.header('CONTENT-TYPE'), 'application/json');
      expect(response.header('retry-after'), '3');
      expect(response.bodyText, '{"id":"abc","ok":true}');
      expect(response.jsonMap(), {'id': 'abc', 'ok': true});

      final arrayResponse = ShipHttpResponse(
        statusCode: 200,
        bodyBytes: Uint8List.fromList(utf8.encode('[1, 2, 3]')),
      );
      expect(arrayResponse.jsonMap, throwsFormatException);
    });
  });

  group('parseRetryAfter', () {
    test('parses delta-seconds and HTTP-date values', () {
      expect(parseRetryAfter('5'), const Duration(seconds: 5));
      expect(parseRetryAfter(' 0 '), Duration.zero);
      expect(parseRetryAfter('-3'), Duration.zero);
      expect(parseRetryAfter(null), isNull);
      expect(parseRetryAfter('invalid'), isNull);
      expect(parseRetryAfter('0x10'), isNull);

      final now = DateTime.utc(2026, 12, 2, 10);
      final futureDate = HttpDate.format(now.add(const Duration(seconds: 12)));
      expect(
        parseRetryAfter(futureDate, now: now),
        const Duration(seconds: 12),
      );

      final pastDate = HttpDate.format(
        now.subtract(const Duration(seconds: 5)),
      );
      expect(parseRetryAfter(pastDate, now: now), Duration.zero);

      // Huge 64-bit integer seconds must clamp cleanly instead of overflowing.
      expect(
        parseRetryAfter('9223372036854775807'),
        const Duration(seconds: maxRetryAfterSeconds),
      );
      expect(
        parseRetryAfter('999999999999999'),
        const Duration(seconds: maxRetryAfterSeconds),
      );
    });
  });

  group('DartIoShipHttpClient over loopback HttpServer', () {
    late HttpServer server;
    late DartIoShipHttpClient client;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      client = DartIoShipHttpClient(
        defaultTimeout: const Duration(seconds: 5),
      );
    });

    tearDown(() async {
      client.close(force: true);
      await server.close(force: true);
    });

    test('handles GET JSON, POST bodyBytes, and streaming file PUT with '
        'explicit Content-Length', () async {
      final received = <String, ({int contentLength, List<int> bytes})>{};
      server.listen((req) async {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in req) {
          builder.add(chunk);
        }
        final bytes = builder.takeBytes();
        received[req.uri.path] = (
          contentLength: req.contentLength,
          bytes: bytes,
        );
        if (req.uri.path == '/json') {
          final custom = req.headers.value('x-custom');
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.set('X-Test-Header', 'ok')
            ..write('{"method":"${req.method}","echo":"$custom"}');
          await req.response.close();
        } else if (req.uri.path == '/post') {
          req.response
            ..statusCode = HttpStatus.ok
            ..write('{"received":${jsonEncode(utf8.decode(bytes))}}');
          await req.response.close();
        } else if (req.uri.path == '/upload') {
          req.response
            ..statusCode = HttpStatus.created
            ..write('{"size":${bytes.length}}');
          await req.response.close();
        } else {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        }
      });

      final base = Uri.parse('http://127.0.0.1:${server.port}');
      final getRes = await client.send(
        ShipHttpRequest(
          method: 'GET',
          uri: base.resolve('/json'),
          headers: const {'X-Custom': 'ship'},
        ),
      );
      expect(getRes.statusCode, 200);
      expect(getRes.header('x-test-header'), 'ok');
      expect(getRes.jsonMap(), {'method': 'GET', 'echo': 'ship'});

      final postRes = await client.send(
        ShipHttpRequest(
          method: 'POST',
          uri: base.resolve('/post'),
          headers: const {'Content-Type': 'text/plain'},
          bodyBytes: Uint8List.fromList(utf8.encode('hello-bytes')),
        ),
      );
      expect(postRes.statusCode, 200);
      expect(postRes.jsonMap(), {'received': 'hello-bytes'});
      expect(received['/post']!.contentLength, 'hello-bytes'.length);

      final tempDir = Directory.systemTemp.createTempSync('xtask_ship_http_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final payload = Uint8List.fromList(
        List.generate(64 * 1024, (i) => i % 251),
      );
      final uploadFile = File(p.join(tempDir.path, 'app.aab'))
        ..writeAsBytesSync(payload);

      final putRes = await client(
        ShipHttpRequest(
          method: 'PUT',
          uri: base.resolve('/upload'),
          headers: const {'Content-Type': 'application/octet-stream'},
          bodyStream: uploadFile.openRead(),
          contentLength: payload.length,
        ),
      );
      expect(putRes.statusCode, 201);
      expect(putRes.jsonMap(), {'size': payload.length});
      expect(received['/upload']!.contentLength, payload.length);
      expect(received['/upload']!.bytes, payload);
    });

    test('enforces single total deadline on trickling responses and formats '
        'sub-second timeouts cleanly while redacting query tokens', () async {
      server.listen((req) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..bufferOutput = false;
        try {
          for (var i = 0; i < 40; i++) {
            req.response.add(const [0x61]);
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          await req.response.close();
        } on Object {
          // Client aborted on deadline.
        }
      });

      final secretUrl = Uri.parse(
        'http://127.0.0.1:${server.port}/blob?sv=2022&sig=SUPER_SECRET_SAS',
      );
      final stopwatch = Stopwatch()..start();
      await expectLater(
        client.send(
          ShipHttpRequest(
            method: 'PUT',
            uri: secretUrl,
            timeout: const Duration(milliseconds: 90),
          ),
        ),
        throwsA(
          isA<ShipHttpException>()
              .having((e) => e.isTransient, 'isTransient', isTrue)
              .having((e) => e.message, 'message', contains('/blob'))
              .having((e) => e.message, 'sub-second delay', contains('90ms'))
              .having(
                (e) => e.message,
                'redacted query',
                isNot(contains('SUPER_SECRET_SAS')),
              ),
        ),
      );
      stopwatch.stop();
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('lets a streaming upload outlast defaultTimeout while bytes move, '
        'and abandons one that stalls for idleTimeout', () async {
      server.listen((req) async {
        try {
          final bytes = await req.expand((chunk) => chunk).toList();
          req.response
            ..statusCode = HttpStatus.ok
            ..write('${bytes.length}');
          await req.response.close();
        } on HttpException {
          // The client abandoned the stalled upload.
        }
      });
      final slowClient = DartIoShipHttpClient(
        defaultTimeout: const Duration(milliseconds: 150),
        idleTimeout: const Duration(milliseconds: 150),
      );
      addTearDown(() => slowClient.close(force: true));
      final uri = Uri.parse('http://127.0.0.1:${server.port}/upload');

      Stream<List<int>> trickle() async* {
        for (var i = 0; i < 10; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          yield List<int>.filled(1024, i);
        }
      }

      final healthy = await slowClient.send(
        ShipHttpRequest(
          method: 'PUT',
          uri: uri,
          bodyStream: trickle(),
          contentLength: 10 * 1024,
        ),
      );
      expect(healthy.statusCode, 200);
      expect(healthy.bodyText, '${10 * 1024}');

      Stream<List<int>> stall() async* {
        yield List<int>.filled(1024, 1);
        await Future<void>.delayed(const Duration(seconds: 3));
        yield List<int>.filled(1024, 2);
      }

      final stopwatch = Stopwatch()..start();
      await expectLater(
        slowClient.send(
          ShipHttpRequest(
            method: 'PUT',
            uri: uri,
            bodyStream: stall(),
            contentLength: 2 * 1024,
          ),
        ),
        throwsA(
          isA<ShipHttpException>()
              .having((e) => e.isTransient, 'isTransient', isTrue)
              .having((e) => e.message, 'message', contains('no progress')),
        ),
      );
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test(
      'aborts in-flight HTTP request immediately when cancel completes',
      () async {
        server.listen((req) async {
          await Future<void>.delayed(const Duration(seconds: 5));
          try {
            await req.response.close();
          } on Object {
            // Client aborted on cancel.
          }
        });

        final cancel = Completer<void>();
        Timer(const Duration(milliseconds: 25), cancel.complete);
        final stopwatch = Stopwatch()..start();

        await expectLater(
          client.send(
            ShipHttpRequest(
              method: 'GET',
              uri: Uri.parse('http://127.0.0.1:${server.port}/hang?sig=SECRET'),
              timeout: const Duration(seconds: 10),
              cancel: cancel.future,
            ),
          ),
          throwsA(
            isA<ShipHttpException>()
                .having((e) => e.isTransient, 'isTransient', isFalse)
                .having((e) => e.message, 'cancelled', contains('cancelled'))
                .having(
                  (e) => e.message,
                  'redacted',
                  isNot(contains('SECRET')),
                ),
          ),
        );
        stopwatch.stop();
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      },
    );

    test('cancels upload bodyStream subscription immediately on abort and '
        'handles errored cancel futures safely', () async {
      server.listen((req) async {
        try {
          await req.drain<void>();
          await req.response.close();
        } on Object {
          // Client aborted mid-upload.
        }
      });

      final cancelled = Completer<void>();
      final cancelTrigger = Completer<void>();
      // The cancel follows the subscription, not a fixed delay: a request
      // cancelled before its connection opens never listens to the body, and
      // closing a controller nobody listened to never completes.
      final controller = StreamController<List<int>>(
        onListen: () => Timer(Duration.zero, () {
          cancelTrigger.completeError(StateError('cancel signal error'));
        }),
        onCancel: () {
          if (!cancelled.isCompleted) {
            cancelled.complete();
          }
        },
      );
      addTearDown(controller.close);
      // Emit an initial chunk, then stall waiting for cancel.
      controller.add(List<int>.filled(1024, 0x41));

      await expectLater(
        client.send(
          ShipHttpRequest(
            method: 'PUT',
            uri: Uri.parse('http://127.0.0.1:${server.port}/upload'),
            bodyStream: controller.stream,
            contentLength: 1024 * 1024,
            timeout: const Duration(seconds: 5),
            cancel: cancelTrigger.future,
          ),
        ),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'cancelled',
            contains('cancelled'),
          ),
        ),
      );
      await cancelled.future.timeout(const Duration(seconds: 2));
    });

    test('handles synchronous StreamController(sync: true) and broadcast '
        'bodyStream uploads without LateInitializationError or flush/close '
        'races', () async {
      final received = <String, List<int>>{};
      server.listen((req) async {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in req) {
          builder.add(chunk);
        }
        received[req.uri.path] = builder.takeBytes();
        req.response
          ..statusCode = HttpStatus.created
          ..write('ok');
        await req.response.close();
      });

      final base = Uri.parse('http://127.0.0.1:${server.port}');
      final syncChunk1 = utf8.encode('sync-chunk-1-');
      final syncChunk2 = utf8.encode('sync-chunk-2');
      late final StreamController<List<int>> syncController;
      syncController = StreamController<List<int>>(
        sync: true,
        onListen: () {
          syncController
            ..add(syncChunk1)
            ..add(syncChunk2);
          unawaited(syncController.close());
        },
      );

      final syncRes = await client.send(
        ShipHttpRequest(
          method: 'PUT',
          uri: base.resolve('/sync-upload'),
          bodyStream: syncController.stream,
          contentLength: syncChunk1.length + syncChunk2.length,
        ),
      );
      expect(syncRes.statusCode, HttpStatus.created);
      expect(
        utf8.decode(received['/sync-upload']!),
        'sync-chunk-1-sync-chunk-2',
      );

      // Broadcast stream where pause() is a no-op and onDone fires while
      // opened.flush() is still in flight.
      final bChunk1 = List<int>.filled(8192, 0x42);
      final bChunk2 = List<int>.filled(8192, 0x43);
      late final StreamController<List<int>> broadcastController;
      broadcastController = StreamController<List<int>>.broadcast(
        sync: true,
        onListen: () {
          broadcastController
            ..add(bChunk1)
            ..add(bChunk2);
          unawaited(broadcastController.close());
        },
      );

      final bRes = await client.send(
        ShipHttpRequest(
          method: 'PUT',
          uri: base.resolve('/broadcast-upload'),
          bodyStream: broadcastController.stream,
          contentLength: bChunk1.length + bChunk2.length,
        ),
      );
      expect(bRes.statusCode, HttpStatus.created);
      expect(received['/broadcast-upload'], [...bChunk1, ...bChunk2]);
    });

    test('redacts URI userInfo credentials from transport errors', () async {
      final unusedPort = server.port;
      await server.close(force: true);
      final credUri = Uri.parse(
        'http://deployuser:SUPER_SECRET_PASS@127.0.0.1:$unusedPort/upload',
      );
      await expectLater(
        client.send(ShipHttpRequest(method: 'GET', uri: credUri)),
        throwsA(
          isA<ShipHttpException>()
              .having(
                (e) => e.message,
                'no password',
                isNot(contains('SUPER_SECRET_PASS')),
              )
              .having(
                (e) => e.message,
                'no userinfo',
                isNot(contains('deployuser')),
              ),
        ),
      );
    });
  });

  group('sendWithRetry', () {
    test('retries transient status codes, honors Retry-After, rebuilds stream '
        'requests, and redacts query strings in logs', () async {
      final logs = <String>[];
      final sleeps = <Duration>[];
      var attempts = 0;

      final responses = [
        ShipHttpResponse(statusCode: 429, headers: const {'Retry-After': '4'}),
        ShipHttpResponse(statusCode: 503),
        ShipHttpResponse(
          statusCode: 200,
          bodyBytes: Uint8List.fromList(utf8.encode('{"ok":true}')),
        ),
      ];

      final res = await sendWithRetry(
        makeContext(logs: logs),
        (request) async {
          // Consume stream to prove buildRequest created a fresh one each time.
          final received = await request.bodyStream!.expand((c) => c).toList();
          expect(utf8.decode(received), 'stream-body');
          return responses[attempts++];
        },
        () => ShipHttpRequest(
          method: 'PUT',
          uri: Uri.parse('https://upload.example.com/pkg?sig=TOP_SECRET_TOKEN'),
          bodyStream: Stream.value(utf8.encode('stream-body')),
          contentLength: 11,
        ),
        sleep: (delay) async => sleeps.add(delay),
      );

      expect(res.statusCode, 200);
      expect(attempts, 3);
      expect(sleeps, const [
        Duration(seconds: 4), // Retry-After: 4
        Duration(
          seconds: 2,
        ), // exponential backoff for attempt 2 (1s * 2^(2-1))
      ]);
      expect(logs, hasLength(2));
      for (final line in logs) {
        expect(line, isNot(contains('TOP_SECRET_TOKEN')));
      }
    });

    test(
      'does not retry non-transient 4xx responses or non-transient errors',
      () async {
        final logs = <String>[];
        var attempts = 0;

        final res = await sendWithRetry(
          makeContext(logs: logs),
          (_) async {
            attempts++;
            return ShipHttpResponse(statusCode: 403);
          },
          () => ShipHttpRequest(
            method: 'GET',
            uri: Uri.parse('https://api.example.com/apps'),
          ),
          sleep: (_) async {},
        );
        expect(attempts, 1);
        expect(res.statusCode, 403);

        attempts = 0;
        await expectLater(
          sendWithRetry(
            makeContext(logs: logs),
            (_) {
              attempts++;
              return Future<ShipHttpResponse>.error(
                const ShipHttpException('TLS certificate invalid'),
              );
            },
            () => ShipHttpRequest(
              method: 'GET',
              uri: Uri.parse('https://api.example.com/apps'),
            ),
            sleep: (_) async {},
          ),
          throwsA(isA<ShipHttpException>()),
        );
        expect(attempts, 1);
      },
    );

    test(
      'retries transient transport exceptions for idempotent methods',
      () async {
        final logs = <String>[];
        final sleeps = <Duration>[];
        var attempts = 0;

        final res = await sendWithRetry(
          makeContext(logs: logs),
          (_) async {
            attempts++;
            if (attempts == 1) {
              throw const SocketException('connection reset');
            }
            return ShipHttpResponse(statusCode: 200);
          },
          () => ShipHttpRequest(
            method: 'GET',
            uri: Uri.parse('https://api.example.com/apps'),
          ),
          maxAttempts: 3,
          sleep: (delay) async => sleeps.add(delay),
        );

        expect(res.statusCode, 200);
        expect(attempts, 2);
        expect(sleeps, const [Duration(seconds: 1)]);
      },
    );

    test('does not repeat POST or PATCH after a 5xx or a transport failure, '
        'which the server may already have acted on', () async {
      final logs = <String>[];
      var attempts = 0;

      final res = await sendWithRetry(
        makeContext(logs: logs),
        (_) async {
          attempts++;
          return ShipHttpResponse(statusCode: 503);
        },
        () => ShipHttpRequest(
          method: 'POST',
          uri: Uri.parse('https://api.example.com/v1/certificates'),
        ),
        sleep: (_) async {},
      );
      expect(res.statusCode, 503);
      expect(attempts, 1);

      for (final error in <Exception>[
        const SocketException('connection reset'),
        const ShipHttpException('timed out', isTransient: true),
        TimeoutException('slow'),
      ]) {
        attempts = 0;
        await expectLater(
          sendWithRetry(
            makeContext(logs: logs),
            (_) {
              attempts++;
              return Future<ShipHttpResponse>.error(error);
            },
            () => ShipHttpRequest(
              method: 'PATCH',
              uri: Uri.parse('https://api.example.com/v1/reviewSubmissions/1'),
            ),
            sleep: (_) async {},
          ),
          throwsA(isA<ShipHttpException>()),
        );
        expect(attempts, 1, reason: '$error');
      }
      expect(logs, isEmpty);
    });

    test('repeats any method on 429, and POST on 5xx when the caller says it '
        'is safe to repeat', () async {
      final logs = <String>[];
      var attempts = 0;

      final throttled = await sendWithRetry(
        makeContext(logs: logs),
        (_) async {
          attempts++;
          return ShipHttpResponse(statusCode: attempts == 1 ? 429 : 201);
        },
        () => ShipHttpRequest(
          method: 'POST',
          uri: Uri.parse('https://api.example.com/v1/devices'),
        ),
        sleep: (_) async {},
      );
      expect(throttled.statusCode, 201);
      expect(attempts, 2);

      attempts = 0;
      final token = await sendWithRetry(
        makeContext(logs: logs),
        (_) async {
          attempts++;
          return ShipHttpResponse(statusCode: attempts == 1 ? 502 : 200);
        },
        () => ShipHttpRequest(
          method: 'POST',
          uri: Uri.parse('https://oauth2.example.com/token'),
        ),
        retryNonIdempotent: true,
        sleep: (_) async {},
      );
      expect(token.statusCode, 200);
      expect(attempts, 2);
    });

    test('waits the whole Retry-After even past maxBackoff, and returns a '
        'response that asks for longer than maxRetryAfter', () async {
      final logs = <String>[];
      final sleeps = <Duration>[];
      var attempts = 0;

      final res = await sendWithRetry(
        makeContext(logs: logs),
        (_) async {
          attempts++;
          return attempts == 1
              ? ShipHttpResponse(
                  statusCode: 429,
                  headers: const {'retry-after': '60'},
                )
              : ShipHttpResponse(statusCode: 200);
        },
        () => ShipHttpRequest(
          method: 'GET',
          uri: Uri.parse('https://api.example.com/apps'),
        ),
        maxBackoff: const Duration(seconds: 15),
        sleep: (delay) async => sleeps.add(delay),
      );
      expect(res.statusCode, 200);
      expect(sleeps, const [Duration(seconds: 60)]);

      attempts = 0;
      sleeps.clear();
      final tooLong = await sendWithRetry(
        makeContext(logs: logs),
        (_) async {
          attempts++;
          return ShipHttpResponse(
            statusCode: 429,
            headers: const {'retry-after': '9999'},
          );
        },
        () => ShipHttpRequest(
          method: 'GET',
          uri: Uri.parse('https://api.example.com/apps'),
        ),
        sleep: (delay) async => sleeps.add(delay),
      );
      expect(tooLong.statusCode, 429);
      expect(attempts, 1);
      expect(sleeps, isEmpty);
      expect(logs.last, contains('not retrying'));
    });

    test(
      'cancels immediately on context.interrupted during backoff sleep',
      () async {
        final logs = <String>[];
        var stopped = false;
        final interrupt = Completer<void>();

        Timer(const Duration(milliseconds: 25), () {
          stopped = true;
          interrupt.complete();
        });

        final stopwatch = Stopwatch()..start();
        var attempts = 0;
        await expectLater(
          sendWithRetry(
            makeContext(
              logs: logs,
              isInterrupted: () => stopped,
              interrupted: interrupt.future,
            ),
            (_) async {
              attempts++;
              return ShipHttpResponse(
                statusCode: 429,
                headers: const {'Retry-After': '600'},
              );
            },
            () => ShipHttpRequest(
              method: 'GET',
              uri: Uri.parse('https://api.example.com/poll'),
            ),
            maxRetryAfter: const Duration(minutes: 10),
          ),
          throwsA(
            isA<ShipHttpException>().having(
              (e) => e.message,
              'message',
              contains('interrupted'),
            ),
          ),
        );
        stopwatch.stop();

        expect(attempts, 1);
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
      },
    );

    test(
      'races in-flight transport against context.interrupted and absorbs '
      'late orphaned errors',
      () async {
        final logs = <String>[];
        var stopped = false;
        final interrupt = Completer<void>();
        final lateTransport = Completer<ShipHttpResponse>();

        Timer(const Duration(milliseconds: 25), () {
          stopped = true;
          interrupt.complete();
        });

        final stopwatch = Stopwatch()..start();
        await expectLater(
          sendWithRetry(
            makeContext(
              logs: logs,
              isInterrupted: () => stopped,
              interrupted: interrupt.future,
            ),
            (request) {
              expect(request.cancel, isNotNull);
              return lateTransport.future;
            },
            () => ShipHttpRequest(
              method: 'GET',
              uri: Uri.parse('https://api.example.com/slow'),
            ),
          ),
          throwsA(
            isA<ShipHttpException>().having(
              (e) => e.message,
              'message',
              contains('interrupted'),
            ),
          ),
        );
        stopwatch.stop();
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));

        // Late failure on the orphaned transport future must not leak
        // unhandled.
        lateTransport.completeError(
          const SocketException('late socket reset'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
      },
    );
  });

  group('audit regressions', () {
    test('enforces maxResponseBytes before buffering whole body', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((req) async {
        req.response.write('A' * 1024);
        await req.response.close();
      });
      final client = DartIoShipHttpClient(maxResponseBytes: 128);
      addTearDown(client.close);

      await expectLater(
        client.send(
          ShipHttpRequest(
            method: 'GET',
            uri: Uri.parse('http://127.0.0.1:${server.port}/big'),
          ),
        ),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'message',
            contains('maxResponseBytes'),
          ),
        ),
      );
    });

    test(
      'marks local FileSystemException from bodyStream as non-transient',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(server.close);
        server.listen((req) async {
          await req.drain<void>();
          await req.response.close();
        });
        final client = DartIoShipHttpClient();
        addTearDown(client.close);

        await expectLater(
          client.send(
            ShipHttpRequest(
              method: 'PUT',
              uri: Uri.parse('http://127.0.0.1:${server.port}/upload'),
              bodyStream: Stream<List<int>>.error(
                const FileSystemException('gone'),
              ),
              contentLength: 10,
            ),
          ),
          throwsA(
            isA<ShipHttpException>()
                .having((e) => e.isTransient, 'isTransient', isFalse)
                .having((e) => e.message, 'message', contains('local file')),
          ),
        );
      },
    );

    test('redacts fragment, decoded userInfo password, and individual query '
        'parameter values in socket error messages', () async {
      final mockClient = _ErrorThrowingHttpClient(
        const SocketException(
          'failed with p@ssword123 sig=super_secret_sig_value '
          'access_token=frag_token_999',
        ),
      );
      final client = DartIoShipHttpClient(client: mockClient);
      addTearDown(client.close);

      await expectLater(
        client.send(
          ShipHttpRequest(
            method: 'GET',
            uri: Uri.parse(
              'https://user:p%40ssword123@example.com/path'
              '?sig=super_secret_sig_value#access_token=frag_token_999',
            ),
          ),
        ),
        throwsA(
          isA<ShipHttpException>()
              .having(
                (e) => e.message,
                'message',
                isNot(contains('p@ssword123')),
              )
              .having(
                (e) => e.message,
                'message',
                isNot(contains('super_secret_sig_value')),
              )
              .having(
                (e) => e.message,
                'message',
                isNot(contains('frag_token_999')),
              ),
        ),
      );
    });
  });

  group('sendWithRetry rules', () {
    final uri = Uri.parse('https://api.example.com/v1/apps?sig=SECRET_SIG');
    const target = 'https://api.example.com/v1/apps';

    ShipHttpRequest get() => ShipHttpRequest(method: 'GET', uri: uri);

    Matcher shipError(String message, {bool? isTransient}) {
      var matcher = isA<ShipHttpException>().having(
        (e) => e.message,
        'message',
        message,
      );
      if (isTransient != null) {
        matcher = matcher.having(
          (e) => e.isTransient,
          'isTransient',
          isTransient,
        );
      }
      return matcher;
    }

    /// One of each failure `sendWithRetry` treats as transient, with the
    /// message it reports once it gives up and the line it logs before the
    /// second attempt.
    final failures = <({Object error, String thrown, String logged})>[
      (
        error: const ShipHttpException('wire broke', isTransient: true),
        thrown: 'wire broke',
        logged: 'transient HTTP error on GET $target (wire broke)',
      ),
      (
        error: const SocketException('reset near sig=SECRET_SIG'),
        thrown: 'HTTP GET $target failed: reset near <redacted>',
        logged: 'transient network error on GET $target',
      ),
      (
        error: const HttpException('closed near SECRET_SIG'),
        thrown: 'HTTP GET $target failed: closed near <redacted>',
        logged: 'transient HTTP error on GET $target',
      ),
      (
        error: TimeoutException('slow'),
        thrown: 'HTTP GET $target timed out',
        logged: 'HTTP timeout on GET $target',
      ),
    ];

    Future<int> attemptsOn503(
      String method, {
      int status = 503,
      List<String>? logs,
    }) async {
      var attempts = 0;
      final response = await sendWithRetry(
        makeContext(logs: logs ?? []),
        (_) async {
          attempts++;
          return ShipHttpResponse(statusCode: status);
        },
        () => ShipHttpRequest(method: method, uri: uri),
        sleep: (_) async {},
      );
      expect(response.statusCode, status);
      return attempts;
    }

    test('repeats each idempotent method and no other', () async {
      for (final method in ['GET', 'HEAD', 'OPTIONS', 'PUT', 'DELETE', 'put']) {
        expect(await attemptsOn503(method), 4, reason: method);
      }
      for (final method in ['POST', 'PATCH', 'post', 'MERGE']) {
        expect(await attemptsOn503(method), 1, reason: method);
      }
    });

    test('repeats exactly the transient statuses', () async {
      for (final status in [429, 500, 502, 503, 504]) {
        expect(
          await attemptsOn503('GET', status: status),
          4,
          reason: '$status',
        );
      }
      for (final status in [200, 301, 307, 400, 401, 404, 408, 501, 505]) {
        expect(
          await attemptsOn503('GET', status: status),
          1,
          reason: '$status',
        );
      }
    });

    test(
      'logs each repeat of a status and returns the last response',
      () async {
        final logs = <String>[];
        expect(await attemptsOn503('GET', logs: logs), 4);
        expect(logs, [
          'HTTP 503 on GET $target; retrying (attempt 2/4) after 1s',
          'HTTP 503 on GET $target; retrying (attempt 3/4) after 2s',
          'HTTP 503 on GET $target; retrying (attempt 4/4) after 4s',
        ]);
      },
    );

    test('gives up on each transient failure after maxAttempts', () async {
      for (final (:error, :thrown, :logged) in failures) {
        final logs = <String>[];
        final sleeps = <Duration>[];
        var attempts = 0;
        await expectLater(
          sendWithRetry(
            makeContext(logs: logs),
            (_) {
              attempts++;
              return Future<ShipHttpResponse>.error(error);
            },
            get,
            maxAttempts: 3,
            sleep: (delay) async => sleeps.add(delay),
          ),
          throwsA(
            error is ShipHttpException
                ? same(error)
                : shipError(thrown, isTransient: true),
          ),
          reason: '$error',
        );
        expect(attempts, 3, reason: '$error');
        expect(sleeps, const [Duration(seconds: 1), Duration(seconds: 2)]);
        expect(logs, [
          '$logged; retrying (attempt 2/3) after 1s',
          '$logged; retrying (attempt 3/3) after 2s',
        ]);
      }
    });

    test('names the failure of a method it does not repeat', () async {
      for (final (:error, :thrown, logged: _) in failures) {
        await expectLater(
          sendWithRetry(
            makeContext(logs: []),
            (_) => Future<ShipHttpResponse>.error(error),
            () => ShipHttpRequest(method: 'POST', uri: uri),
            sleep: (_) async => fail('a POST was about to be repeated'),
          ),
          throwsA(shipError(thrown.replaceAll('GET', 'POST'))),
        );
      }
    });

    test('passes on anything that is not a transport failure', () async {
      for (final error in <Object>[
        StateError('bug'),
        const TlsException('bad certificate'),
        const ShipHttpException('refused'),
      ]) {
        var attempts = 0;
        await expectLater(
          sendWithRetry(
            makeContext(logs: []),
            (_) {
              attempts++;
              return Future<ShipHttpResponse>.error(error);
            },
            get,
            sleep: (_) async {},
          ),
          throwsA(same(error)),
        );
        expect(attempts, 1, reason: '$error');
      }
    });

    test('sends nothing once interrupted', () async {
      await expectLater(
        sendWithRetry(
          makeContext(logs: [], isInterrupted: () => true),
          (_) async => fail('sent'),
          () => fail('built'),
        ),
        throwsA(shipError('HTTP request cancelled (interrupted)')),
      );
    });

    test(
      'does not send a request interrupted while it was being built',
      () async {
        var stopped = false;
        await expectLater(
          sendWithRetry(
            makeContext(logs: [], isInterrupted: () => stopped),
            (_) async => fail('sent'),
            () {
              stopped = true;
              return get();
            },
          ),
          throwsA(shipError('HTTP request cancelled (interrupted)')),
        );
      },
    );

    test('reports an interrupt that the response arrived under', () async {
      var stopped = false;
      await expectLater(
        sendWithRetry(
          makeContext(logs: [], isInterrupted: () => stopped),
          (_) async {
            stopped = true;
            return ShipHttpResponse(statusCode: 201);
          },
          get,
        ),
        throwsA(shipError('HTTP request cancelled (interrupted)')),
      );
    });

    test('does not repeat a failure that arrived under an interrupt', () async {
      for (final (:error, :thrown, logged: _) in failures) {
        var stopped = false;
        final logs = <String>[];
        await expectLater(
          sendWithRetry(
            makeContext(logs: logs, isInterrupted: () => stopped),
            (_) {
              stopped = true;
              return Future<ShipHttpResponse>.error(error);
            },
            get,
            sleep: (_) async => fail('waited to repeat'),
          ),
          throwsA(shipError(thrown)),
        );
        expect(logs, isEmpty, reason: '$error');
      }
    });

    test('stops when interrupted while waiting to repeat', () async {
      for (final error in <Object?>[null, for (final f in failures) f.error]) {
        var stopped = false;
        var attempts = 0;
        await expectLater(
          sendWithRetry(
            makeContext(logs: [], isInterrupted: () => stopped),
            (_) async {
              attempts++;
              if (error != null) {
                // Whatever the list above holds is what a transport throws.
                // ignore: only_throw_errors
                throw error;
              }
              return ShipHttpResponse(statusCode: 503);
            },
            get,
            sleep: (_) async => stopped = true,
          ),
          throwsA(shipError('HTTP retry cancelled (interrupted)')),
          reason: '$error',
        );
        expect(attempts, 1, reason: '$error');
      }
    });

    test('doubles the backoff up to maxBackoff', () async {
      Future<List<Duration>> sleepsOf({
        required int maxAttempts,
        Duration initialBackoff = const Duration(seconds: 1),
        Duration? maxBackoff,
      }) async {
        final sleeps = <Duration>[];
        final context = makeContext(logs: []);
        Future<ShipHttpResponse> transport(ShipHttpRequest _) async =>
            ShipHttpResponse(statusCode: 503);
        Future<void> sleep(Duration delay) async => sleeps.add(delay);
        await (maxBackoff == null
            ? sendWithRetry(
                context,
                transport,
                get,
                maxAttempts: maxAttempts,
                initialBackoff: initialBackoff,
                sleep: sleep,
              )
            : sendWithRetry(
                context,
                transport,
                get,
                maxAttempts: maxAttempts,
                initialBackoff: initialBackoff,
                maxBackoff: maxBackoff,
                sleep: sleep,
              ));
        return sleeps;
      }

      expect(
        [for (final d in await sleepsOf(maxAttempts: 8)) d.inSeconds],
        [1, 2, 4, 8, 16, 30, 30],
      );
      final long = await sleepsOf(
        maxAttempts: 40,
        initialBackoff: const Duration(microseconds: 1),
        maxBackoff: const Duration(days: 100),
      );
      expect(long[29], const Duration(microseconds: 1 << 29));
      expect(long[30], const Duration(days: 1));
      expect(long.last, const Duration(days: 1));
      expect(
        await sleepsOf(maxAttempts: 3, initialBackoff: Duration.zero),
        const [Duration.zero, Duration.zero],
      );
    });

    test('waits up to five minutes of Retry-After by default', () async {
      Future<({List<Duration> sleeps, List<String> logs})> asked(
        String retryAfter, {
        DateTime? now,
      }) async {
        final sleeps = <Duration>[];
        final logs = <String>[];
        await sendWithRetry(
          makeContext(logs: logs),
          (_) async => ShipHttpResponse(
            statusCode: 429,
            headers: {'retry-after': retryAfter},
          ),
          get,
          maxAttempts: 2,
          sleep: (delay) async => sleeps.add(delay),
          now: now == null ? null : () => now,
        );
        return (sleeps: sleeps, logs: logs);
      }

      expect((await asked('300')).sleeps, const [Duration(minutes: 5)]);
      final refused = await asked('301');
      expect(refused.sleeps, isEmpty);
      const reason = 'asks to wait 301s, longer than 300s; not retrying';
      expect(refused.logs, ['HTTP 429 on GET $target $reason']);
      final now = DateTime.utc(2020, 1, 1, 10);
      final date = HttpDate.format(now.add(const Duration(seconds: 7)));
      expect((await asked(date, now: now)).sleeps, const [
        Duration(seconds: 7),
      ]);
    });

    test('refuses limits that make no sense', () async {
      const negative = Duration(seconds: -1);
      for (final call in <Future<ShipHttpResponse> Function()>[
        () => sendWithRetry(makeContext(logs: []), _never, get, maxAttempts: 0),
        () => sendWithRetry(
          makeContext(logs: []),
          _never,
          get,
          initialBackoff: negative,
        ),
        () => sendWithRetry(
          makeContext(logs: []),
          _never,
          get,
          maxBackoff: negative,
        ),
        () => sendWithRetry(
          makeContext(logs: []),
          _never,
          get,
          maxRetryAfter: negative,
        ),
      ]) {
        await expectLater(call(), throwsArgumentError);
      }
    });

    test('hands the transport the request it built, cancellable by the '
        'interrupt as well as by its own trigger', () async {
      final body = Uint8List(3);
      final interrupt = Completer<void>();
      for (final own in <Completer<void>?>[null, Completer<void>()]) {
        late ShipHttpRequest sent;
        var cancelled = false;
        await sendWithRetry(
          makeContext(logs: [], interrupted: interrupt.future),
          (request) async {
            sent = request;
            unawaited(request.cancel!.then((_) => cancelled = true));
            return ShipHttpResponse(statusCode: 200);
          },
          () => ShipHttpRequest(
            method: 'PUT',
            uri: uri,
            headers: const {'X-A': 'b'},
            bodyBytes: body,
            contentLength: 3,
            timeout: const Duration(seconds: 9),
            cancel: own?.future,
          ),
        );
        expect(sent.method, 'PUT');
        expect(sent.uri, uri);
        expect(sent.headers, {'X-A': 'b'});
        expect(sent.bodyBytes, same(body));
        expect(sent.contentLength, 3);
        expect(sent.timeout, const Duration(seconds: 9));
        // A finished attempt lets go of the caller's trigger.
        own?.complete();
        await pumpEventQueue();
        expect(cancelled, isFalse);
      }

      final stream = Stream<List<int>>.value(const [1]);
      for (final (:hasOwn, :byOwn) in [
        (hasOwn: false, byOwn: false),
        (hasOwn: true, byOwn: true),
        (hasOwn: true, byOwn: false),
      ]) {
        final own = hasOwn ? Completer<void>() : null;
        final stop = Completer<void>();
        final cancelled = Completer<void>();
        final reply = Completer<ShipHttpResponse>();
        final result = sendWithRetry(
          makeContext(logs: [], interrupted: stop.future),
          (request) {
            expect(request.bodyStream, same(stream));
            unawaited(request.cancel!.then((_) => cancelled.complete()));
            return reply.future;
          },
          () => ShipHttpRequest(
            method: 'PUT',
            uri: uri,
            bodyStream: stream,
            cancel: own?.future,
          ),
        );
        if (byOwn) {
          own!.complete();
          await cancelled.future;
          reply.complete(ShipHttpResponse(statusCode: 200));
          await result;
        } else {
          // The interrupt also ends the wait for the transport.
          final ended = expectLater(
            result,
            throwsA(shipError('HTTP request cancelled (interrupted)')),
          );
          stop.complete();
          await ended;
          await cancelled.future;
        }
      }
    });
  });

  group('send rules', () {
    final uri = Uri.parse('https://a.test/pkg?sig=SECRET_SIG');
    const target = 'https://a.test/pkg';

    DartIoShipHttpClient clientFor(
      _FakeHttpClient fake, {
      Duration defaultTimeout = const Duration(minutes: 5),
      Duration idleTimeout = const Duration(minutes: 5),
    }) => DartIoShipHttpClient(
      client: fake,
      defaultTimeout: defaultTimeout,
      idleTimeout: idleTimeout,
    );

    Matcher failsWith(String message, {required bool isTransient}) => throwsA(
      isA<ShipHttpException>()
          .having((e) => e.message, 'message', message)
          .having((e) => e.isTransient, 'isTransient', isTransient),
    );

    test('refuses limits that are not positive', () {
      expect(
        () => DartIoShipHttpClient(idleTimeout: Duration.zero),
        throwsArgumentError,
      );
      expect(
        () => DartIoShipHttpClient(maxResponseBytes: 0),
        throwsArgumentError,
      );
    });

    test('gives a request with no stream the defaultTimeout', () async {
      final fake = _FakeHttpClient()..opening = Completer();
      final client = clientFor(
        fake,
        defaultTimeout: const Duration(milliseconds: 50),
      );
      for (final body in [null, Uint8List(1)]) {
        await expectLater(
          client.send(
            ShipHttpRequest(method: 'POST', uri: uri, bodyBytes: body),
          ),
          failsWith(
            'HTTP POST $target timed out after 50ms',
            isTransient: true,
          ),
        );
      }
    });

    test('holds a stream upload to its own total timeout when it has one, '
        'and to idleTimeout when it has none, from the start', () async {
      final fake = _FakeHttpClient()..opening = Completer();
      final client = clientFor(
        fake,
        idleTimeout: const Duration(milliseconds: 50),
      );
      ShipHttpRequest upload({Duration? timeout}) => ShipHttpRequest(
        method: 'PUT',
        uri: uri,
        bodyStream: const Stream.empty(),
        timeout: timeout,
      );
      await expectLater(
        client.send(upload(timeout: const Duration(milliseconds: 60))),
        failsWith('HTTP PUT $target timed out after 60ms', isTransient: true),
      );
      await expectLater(
        client.send(upload()),
        failsWith(
          'HTTP PUT $target made no progress for 50ms',
          isTransient: true,
        ),
      );
    });

    test('counts response headers and body chunks as progress', () async {
      const gap = Duration(milliseconds: 600);
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      final fake = _FakeHttpClient();
      final request = fake.request;
      final result =
          clientFor(
            fake,
            idleTimeout: const Duration(seconds: 1),
          ).send(
            ShipHttpRequest(
              method: 'PUT',
              uri: uri,
              bodyStream: const Stream.empty(),
            ),
          );
      await Future<void>.delayed(gap);
      request.response.complete(_FakeResponse(body.stream));
      for (var i = 0; i < 3; i++) {
        await Future<void>.delayed(gap);
        body.add(const [0x61]);
      }
      await body.close();
      expect((await result).bodyText, 'aaa');
    });

    test('opens nothing further on a request cancelled or timed out while '
        'connecting', () async {
      for (final cancelled in [true, false]) {
        final opening = Completer<HttpClientRequest>();
        final cancel = Completer<void>();
        final fake = _FakeHttpClient()..opening = opening;
        final result = clientFor(fake).send(
          ShipHttpRequest(
            method: 'POST',
            uri: uri,
            bodyBytes: Uint8List(1),
            cancel: cancel.future,
            timeout: Duration(milliseconds: cancelled ? 60000 : 20),
          ),
        );
        if (cancelled) {
          cancel.complete();
        }
        await expectLater(
          result,
          failsWith(
            cancelled
                ? 'HTTP POST $target cancelled'
                : 'HTTP POST $target timed out after 20ms',
            isTransient: !cancelled,
          ),
        );
        final request = fake.request;
        opening.complete(request);
        await pumpEventQueue();
        expect(request.aborted, isTrue);
        expect(request.added, isEmpty);
        expect(request.closed, isFalse);
      }
    });

    test('discards a response that arrives after the request was abandoned, '
        'and drops one abandoned while it is read', () async {
      for (final late in [true, false]) {
        var listened = false;
        final dropped = Completer<void>();
        final body = StreamController<List<int>>(
          onListen: () => listened = true,
          onCancel: dropped.complete,
        );
        addTearDown(body.close);
        final cancel = Completer<void>();
        final fake = _FakeHttpClient();
        final request = fake.request;
        final result = clientFor(fake).send(
          ShipHttpRequest(method: 'GET', uri: uri, cancel: cancel.future),
        );
        final outcome = expectLater(
          result,
          failsWith('HTTP GET $target cancelled', isTransient: false),
        );
        await pumpEventQueue();
        if (!late) {
          request.response.complete(_FakeResponse(body.stream));
          await pumpEventQueue();
          expect(listened, isTrue);
        }
        cancel.complete();
        await outcome;
        if (late) {
          request.response.complete(_FakeResponse(body.stream));
        }
        await dropped.future;
        expect(request.aborted, isTrue);
      }
    });

    test('reads the upload no faster than the socket takes it', () async {
      final fake = _FakeHttpClient();
      final request = fake.request;
      final first = request.flushing = Completer<void>();
      var pulled = 0;
      Stream<List<int>> chunks() async* {
        for (var i = 0; i < 5; i++) {
          pulled++;
          yield [i];
        }
      }

      final result = clientFor(
        fake,
      ).send(ShipHttpRequest(method: 'PUT', uri: uri, bodyStream: chunks()));
      await pumpEventQueue();
      expect(pulled, 1);
      expect(request.added, hasLength(1));
      expect(request.closed, isFalse);

      request.flushing = null;
      first.complete();
      await pumpEventQueue();
      expect(request.added, hasLength(5));
      request.response.complete(_FakeResponse(const Stream.empty()));
      expect((await result).statusCode, 200);
    });

    test('sends the headers and Content-Length it was given, and follows no '
        'redirect of its own', () async {
      final fake = _FakeHttpClient();
      final request = fake.request
        ..response.complete(_FakeResponse(const Stream.empty()));
      final response = await clientFor(fake).send(
        ShipHttpRequest(
          method: 'PUT',
          uri: uri,
          headers: const {'X-A': 'b'},
          bodyStream: Stream.value(const [1, 2]),
          contentLength: 2,
        ),
      );
      expect(request.followRedirects, isFalse);
      expect(request.contentLength, 2);
      expect(request.sentHeaders.values, {
        'X-A': ['b'],
      });
      expect(response.statusCode, 200);
    });

    test('joins repeated response headers', () async {
      final fake = _FakeHttpClient();
      fake.request.response.complete(
        _FakeResponse(const Stream.empty())
          ..receivedHeaders.values['Vary'] = ['a', 'b'],
      );
      final response = await clientFor(
        fake,
      ).send(ShipHttpRequest(method: 'GET', uri: uri));
      expect(response.headers, {'vary': 'a, b'});
    });

    test('translates each transport failure', () async {
      final cases = <(Object, String, bool)>[
        (
          const SocketException('reset SECRET_SIG'),
          'HTTP GET $target failed: reset <redacted>',
          true,
        ),
        (
          const HttpException('closed SECRET_SIG'),
          'HTTP GET $target failed: closed <redacted>',
          true,
        ),
        (
          const TlsException('bad SECRET_SIG'),
          'TLS error for $target: bad <redacted>',
          false,
        ),
        (
          const FileSystemException('gone'),
          'HTTP GET $target local file error (gone)',
          false,
        ),
        (
          const FileSystemException('x', 'p', OSError('denied', 13)),
          'HTTP GET $target local file error (denied)',
          false,
        ),
        (
          const _OtherIOException(),
          'HTTP GET $target I/O error (_OtherIOException)',
          true,
        ),
      ];
      for (final (error, message, isTransient) in cases) {
        final fake = _FakeHttpClient()..openError = error;
        await expectLater(
          clientFor(fake).send(ShipHttpRequest(method: 'GET', uri: uri)),
          failsWith(message, isTransient: isTransient),
        );
      }
    });

    test('brackets an IPv6 host and drops userinfo, query and fragment from '
        'the target', () async {
      final fake = _FakeHttpClient()..openError = const _OtherIOException();
      await expectLater(
        clientFor(fake).send(
          ShipHttpRequest(
            method: 'GET',
            uri: Uri.parse('https://u:pw@[::1]:8443?sig=x#frag'),
          ),
        ),
        failsWith(
          'HTTP GET https://[::1]:8443/ I/O error (_OtherIOException)',
          isTransient: true,
        ),
      );
    });

    test('aborts and passes on an error it does not know', () async {
      final error = StateError('bug');
      final fake = _FakeHttpClient();
      final request = fake.request..closeError = error;
      await expectLater(
        clientFor(fake).send(ShipHttpRequest(method: 'GET', uri: uri)),
        throwsA(same(error)),
      );
      expect(request.aborted, isTrue);
    });

    test('fails an upload the socket refuses, and stops reading the '
        'body', () async {
      for (final onAdd in [true, false]) {
        final cancelled = Completer<void>();
        final body = StreamController<List<int>>(onCancel: cancelled.complete)
          ..add(const [1]);
        addTearDown(body.close);
        final fake = _FakeHttpClient();
        final request = fake.request;
        const error = SocketException('broken pipe');
        if (onAdd) {
          request.writeError = error;
        } else {
          request.flushError = error;
        }
        await expectLater(
          clientFor(fake).send(
            ShipHttpRequest(method: 'PUT', uri: uri, bodyStream: body.stream),
          ),
          failsWith(
            'HTTP PUT $target failed: broken pipe',
            isTransient: true,
          ),
        );
        await cancelled.future;
        expect(request.aborted, isTrue);
      }
    });

    test('accepts a response of exactly maxResponseBytes', () async {
      final fake = _FakeHttpClient();
      fake.request.response.complete(
        _FakeResponse(Stream.fromIterable([Uint8List(2), Uint8List(2)])),
      );
      final client = DartIoShipHttpClient(client: fake, maxResponseBytes: 4);
      final response = await client.send(
        ShipHttpRequest(method: 'GET', uri: uri),
      );
      expect(response.bodyBytes, hasLength(4));
    });

    test('leaves no timer behind once it has answered', () async {
      final timers = <Timer>[];
      final fake = _FakeHttpClient();
      fake.request.response.complete(_FakeResponse(const Stream.empty()));
      await runZoned(
        () => clientFor(fake).send(ShipHttpRequest(method: 'GET', uri: uri)),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration >= const Duration(minutes: 1)) {
              timers.add(timer);
            }
            return timer;
          },
        ),
      );
      expect(timers, isNotEmpty);
      expect(timers.where((t) => t.isActive), isEmpty);
    });

    group('leaves neither a timer nor a subscription behind when', () {
      final timers = <Timer>[];
      late _FakeHttpClient fake;
      late StreamController<List<int>> upload;
      late StreamController<List<int>> download;
      late Completer<void> cancel;

      setUp(() {
        timers.clear();
        fake = _FakeHttpClient();
        upload = StreamController<List<int>>();
        download = StreamController<List<int>>();
        cancel = Completer<void>();
      });

      /// Starts a streaming upload, which is what an idle timer watches, in a
      /// zone that keeps every timer it arms.
      Future<void> start({
        Duration idleTimeout = const Duration(minutes: 5),
        int maxResponseBytes = 1024,
      }) => runZoned(
        () {
          final client = DartIoShipHttpClient(
            client: fake,
            idleTimeout: idleTimeout,
            maxResponseBytes: maxResponseBytes,
          );
          final result = client.send(
            ShipHttpRequest(
              method: 'PUT',
              uri: uri,
              bodyStream: upload.stream,
              cancel: cancel.future,
            ),
          );
          return expectLater(result, throwsA(isA<ShipHttpException>()));
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration > Duration.zero) {
              timers.add(timer);
            }
            return timer;
          },
        ),
      );

      Future<void> expectNothingLeft() async {
        await pumpEventQueue();
        expect(timers, isNotEmpty);
        expect(timers.where((t) => t.isActive), isEmpty);
        expect(upload.hasListener, isFalse);
        expect(download.hasListener, isFalse);
      }

      test('cancelled while connecting', () async {
        final opening = fake.opening = Completer<HttpClientRequest>();
        final ended = start();
        cancel.complete();
        await ended;
        opening.complete(fake.request);
        await expectNothingLeft();
      });

      for (final flushFails in [false, true]) {
        test('cancelled during a flush that then '
            '${flushFails ? 'fails' : 'completes'}', () async {
          final flushing = fake.request.flushing = Completer<void>();
          final ended = start();
          upload.add(const [1]);
          await pumpEventQueue();
          cancel.complete();
          await ended;
          if (flushFails) {
            flushing.completeError(const SocketException('gone'));
          } else {
            flushing.complete();
          }
          await expectNothingLeft();
        });
      }

      test('timed out during a flush that then completes', () async {
        final flushing = fake.request.flushing = Completer<void>();
        final ended = start(idleTimeout: const Duration(milliseconds: 20));
        upload.add(const [1]);
        await ended;
        flushing.complete();
        await expectNothingLeft();
      });

      test('cancelled before the response that then arrives', () async {
        final ended = start();
        unawaited(upload.close());
        await pumpEventQueue();
        cancel.complete();
        await ended;
        fake.request.response.complete(_FakeResponse(download.stream));
        await expectNothingLeft();
      });

      test('cancelled while the response is read', () async {
        final ended = start();
        unawaited(upload.close());
        fake.request.response.complete(_FakeResponse(download.stream));
        await pumpEventQueue();
        cancel.complete();
        await ended;
        await expectNothingLeft();
      });

      test('the response is too large', () async {
        final ended = start(maxResponseBytes: 1);
        unawaited(upload.close());
        fake.request.response.complete(_FakeResponse(download.stream));
        download.add(const [1, 2]);
        await ended;
        await expectNothingLeft();
      });

      test('a write is refused', () async {
        fake.request.flushError = const SocketException('broken pipe');
        final ended = start();
        upload.add(const [1]);
        await ended;
        await expectNothingLeft();
      });
    });

    test('keeps a part of the URL that is no UTF-8 out of the message, and '
        'still reports the failure', () async {
      final fake = _FakeHttpClient()
        ..openError = const SocketException(
          'reset near %FF%FEpass, %FF%FEsig and %C3%28frag',
        );
      await expectLater(
        clientFor(fake).send(
          ShipHttpRequest(
            method: 'GET',
            uri: Uri.parse(
              'https://user:%FF%FEpass@a.test/pkg?sig=%FF%FEsig#%C3%28frag',
            ),
          ),
        ),
        failsWith(
          'HTTP GET $target failed: reset near <redacted>, <redacted> and '
          '<redacted>',
          isTransient: true,
        ),
      );
    });

    test('hands a redirect back unfollowed, so no credential reaches the '
        'host it names', () async {
      final elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await elsewhere.close(force: true);
        await origin.close(force: true);
      });
      var reached = 0;
      elsewhere.listen((req) async {
        reached++;
        await req.response.close();
      });
      final location = 'http://127.0.0.1:${elsewhere.port}/target';
      var status = 0;
      origin.listen((req) async {
        await req.drain<void>();
        req.response
          ..statusCode = status
          ..headers.set(HttpHeaders.locationHeader, location);
        await req.response.close();
      });
      final client = DartIoShipHttpClient();
      addTearDown(() => client.close(force: true));

      for (status in [301, 302, 303, 307, 308]) {
        for (final method in ['GET', 'POST']) {
          final response = await client.send(
            ShipHttpRequest(
              method: method,
              uri: Uri.parse('http://127.0.0.1:${origin.port}/hop'),
              headers: const {'Authorization': 'Bearer secret-token'},
            ),
          );
          expect(response.statusCode, status);
          expect(response.isSuccess, isFalse);
          expect(response.header('location'), location);
        }
      }
      expect(reached, 0);
    });
  });
}

Future<ShipHttpResponse> _never(ShipHttpRequest _) =>
    fail('nothing is sent with limits like these');

final class _OtherIOException implements IOException {
  const _OtherIOException();
}

/// An [HttpClient] whose every step the test drives: a loopback server cannot
/// hold a flush back, fail a write, or keep a connection from opening.
final class _FakeHttpClient implements HttpClient {
  final request = _FakeRequest();

  /// Set to keep the connection from opening until the test completes it.
  Completer<HttpClientRequest>? opening;
  Object? openError;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    if (openError case final error?) {
      return Future<HttpClientRequest>.error(error);
    }
    return opening?.future ?? Future<HttpClientRequest>.value(request);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FakeRequest implements HttpClientRequest {
  final added = <List<int>>[];
  final response = Completer<HttpClientResponse>();
  var aborted = false;
  var closed = false;
  Object? writeError;
  Object? flushError;
  Object? closeError;
  Completer<void>? flushing;

  @override
  var followRedirects = true;

  @override
  var contentLength = -1;

  final sentHeaders = _FakeHeaders();

  @override
  HttpHeaders get headers => sentHeaders;

  @override
  void add(List<int> data) {
    if (writeError case final error?) {
      // `add` fails by throwing whatever the socket gave it.
      // ignore: only_throw_errors
      throw error;
    }
    added.add(data);
  }

  @override
  Future<void> flush() {
    if (flushError case final error?) {
      return Future<void>.error(error);
    }
    return flushing?.future ?? Future<void>.value();
  }

  @override
  Future<HttpClientResponse> close() {
    closed = true;
    if (closeError case final error?) {
      return Future<HttpClientResponse>.error(error);
    }
    return response.future;
  }

  @override
  void abort([Object? exception, StackTrace? stackTrace]) => aborted = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FakeHeaders implements HttpHeaders {
  final values = <String, List<String>>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      values[name] = ['$value'];

  @override
  String? value(String name) => values[name]?.single;

  @override
  void forEach(void Function(String name, List<String> values) action) =>
      values.forEach(action);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FakeResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _FakeResponse(this._body);

  final Stream<List<int>> _body;

  final receivedHeaders = _FakeHeaders();

  @override
  HttpHeaders get headers => receivedHeaders;

  @override
  int get statusCode => 200;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _body.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ErrorThrowingHttpClient implements HttpClient {
  _ErrorThrowingHttpClient(this._error);

  final Object _error;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      Future<HttpClientRequest>.error(_error);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
