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
      expect(() => DartIoShipHttpClient(maxRedirects: -1), throwsArgumentError);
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

    test('does not follow redirects by default and honors opt-in '
        'followRedirects: true', () async {
      server.listen((req) async {
        if (req.uri.path == '/start') {
          req.response
            ..statusCode = HttpStatus.found
            ..headers.set('Location', '/final');
          await req.response.close();
        } else {
          req.response
            ..statusCode = HttpStatus.ok
            ..write('reached-final');
          await req.response.close();
        }
      });

      final base = Uri.parse('http://127.0.0.1:${server.port}');
      expect(client.followRedirects, isFalse);
      final noFollow = await client.send(
        ShipHttpRequest(method: 'GET', uri: base.resolve('/start')),
      );
      expect(noFollow.statusCode, HttpStatus.found);
      expect(noFollow.header('location'), '/final');

      final followingClient = DartIoShipHttpClient(
        defaultTimeout: const Duration(seconds: 5),
        followRedirects: true,
      );
      addTearDown(() => followingClient.close(force: true));
      final followed = await followingClient.send(
        ShipHttpRequest(method: 'GET', uri: base.resolve('/start')),
      );
      expect(followed.statusCode, HttpStatus.ok);
      expect(followed.bodyText, 'reached-final');
    });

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
      final controller = StreamController<List<int>>(
        onCancel: () {
          if (!cancelled.isCompleted) {
            cancelled.complete();
          }
        },
      );
      addTearDown(controller.close);
      // Emit an initial chunk, then stall waiting for cancel.
      controller.add(List<int>.filled(1024, 0x41));

      final cancelTrigger = Completer<void>();
      Timer(const Duration(milliseconds: 30), () {
        cancelTrigger.completeError(StateError('cancel signal error'));
      });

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

    test('strips Authorization and Cookie on cross-origin redirect and '
        'refuses 307 with non-replayable bodyStream', () async {
      final dest = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final src = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await dest.close();
        await src.close();
      });
      final destHeaders = <String, String>{};
      dest.listen((req) async {
        req.headers.forEach(
          (k, v) => destHeaders[k.toLowerCase()] = v.join(','),
        );
        req.response.write('landed');
        await req.response.close();
      });
      src.listen((req) async {
        final code = req.uri.path == '/stream' ? 307 : 302;
        req.response
          ..statusCode = code
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${dest.port}/target',
          );
        await req.response.close();
      });
      final client = DartIoShipHttpClient(followRedirects: true);
      addTearDown(client.close);

      final res = await client.send(
        ShipHttpRequest(
          method: 'GET',
          uri: Uri.parse('http://127.0.0.1:${src.port}/hop'),
          headers: const {
            'Authorization': 'Bearer secret-token',
            'Cookie': 'sid=abc',
            'X-Custom': 'keep',
          },
        ),
      );
      expect(res.bodyText, 'landed');
      expect(destHeaders.containsKey('authorization'), isFalse);
      expect(destHeaders.containsKey('cookie'), isFalse);
      expect(destHeaders['x-custom'], 'keep');

      await expectLater(
        client.send(
          ShipHttpRequest(
            method: 'POST',
            uri: Uri.parse('http://127.0.0.1:${src.port}/stream'),
            bodyStream: Stream<List<int>>.value(const [1, 2, 3]),
            contentLength: 3,
          ),
        ),
        throwsA(
          isA<ShipHttpException>().having(
            (e) => e.message,
            'message',
            contains('bodyStream'),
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
