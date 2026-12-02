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

    test('retries transient transport exceptions and clamps Retry-After to '
        'maxBackoff', () async {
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
          if (attempts == 2) {
            return ShipHttpResponse(
              statusCode: 429,
              headers: const {'retry-after': '9999'},
            );
          }
          return ShipHttpResponse(statusCode: 200);
        },
        () => ShipHttpRequest(
          method: 'POST',
          uri: Uri.parse('https://api.example.com/upload'),
        ),
        maxAttempts: 3,
        maxBackoff: const Duration(seconds: 15),
        sleep: (delay) async => sleeps.add(delay),
      );

      expect(res.statusCode, 200);
      expect(attempts, 3);
      expect(sleeps, const [
        Duration(seconds: 1),
        Duration(seconds: 15),
      ]);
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
            maxBackoff: const Duration(minutes: 10),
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
}
