/// Streaming HTTP transport seam, `dart:io` implementation, and transient
/// retry logic honoring `Retry-After` and [VerbContext.isInterrupted].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'polling.dart';
import 'secret.dart';

/// Default HTTP status codes considered transient by [sendWithRetry].
const defaultRetryStatusCodes = <int>{429, 500, 502, 503, 504};

/// Methods [sendWithRetry] repeats after an ambiguous failure.
///
/// RFC 9110 calls these idempotent: sending one twice leaves the server as
/// sending it once would. A `POST` or `PATCH` that timed out, or answered
/// `5xx`, may still have been carried out, and repeating it is how a second
/// certificate or a second review submission gets created. A retried `DELETE`
/// may answer `404` for what its first attempt removed; the caller reads that.
const idempotentHttpMethods = <String>{
  'GET',
  'HEAD',
  'OPTIONS',
  'PUT',
  'DELETE',
};

/// The longest `Retry-After` [sendWithRetry] waits for by default.
///
/// Longer than any backoff of its own, because the server's number is the one
/// that works: retrying before it only spends an attempt on another `429`.
const defaultMaxRetryAfter = Duration(minutes: 5);

/// Upper bound (one year in seconds) applied by [parseRetryAfter] so huge
/// integer headers cannot overflow 64-bit [Duration] microseconds.
const int maxRetryAfterSeconds = 365 * 86400;

/// Exception thrown on transport-level HTTP errors, timeouts, or cancellation.
final class ShipHttpException extends ShipException {
  /// Creates a [ShipHttpException].
  const ShipHttpException(
    super.message, {
    this.statusCode,
    this.isTransient = false,
    super.exitCode = ExitCode.taskFailed,
    super.cause,
  });

  /// Optional HTTP status code associated with the failure.
  final int? statusCode;

  /// Whether retrying the request may succeed.
  final bool isTransient;
}

/// An outgoing HTTP request supporting either an in-memory [bodyBytes] payload
/// or a streaming [bodyStream] for large binary uploads (`.aab`, `.ipa`,
/// `.msixupload`).
final class ShipHttpRequest {
  /// Creates a [ShipHttpRequest].
  ///
  /// At most one of [bodyBytes] and [bodyStream] may be supplied.
  ShipHttpRequest({
    required this.method,
    required this.uri,
    Map<String, String> headers = const {},
    this.bodyBytes,
    this.bodyStream,
    this.contentLength,
    this.timeout,
    this.cancel,
  }) : headers = Map.unmodifiable(headers) {
    if (method.trim().isEmpty) {
      throw ArgumentError.value(method, 'method', 'must not be empty');
    }
    if (bodyBytes != null && bodyStream != null) {
      throw ArgumentError('cannot specify both bodyBytes and bodyStream');
    }
    if (contentLength != null && contentLength! < 0) {
      throw ArgumentError.value(
        contentLength,
        'contentLength',
        'must be non-negative',
      );
    }
    if (bodyBytes != null &&
        contentLength != null &&
        bodyBytes!.length != contentLength) {
      throw ArgumentError.value(
        contentLength,
        'contentLength',
        'must match bodyBytes.length (${bodyBytes!.length})',
      );
    }
    if (timeout != null && timeout! <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
  }

  /// HTTP method (`GET`, `POST`, `PUT`, `PATCH`, `DELETE`, ...).
  final String method;

  /// Request target URI.
  final Uri uri;

  /// Request headers.
  final Map<String, String> headers;

  /// In-memory request body bytes, mutually exclusive with [bodyStream].
  final Uint8List? bodyBytes;

  /// Streaming request body, mutually exclusive with [bodyBytes].
  final Stream<List<int>>? bodyStream;

  /// Explicit `Content-Length` header value, required for streaming uploads to
  /// endpoints that disallow chunked transfer encoding.
  final int? contentLength;

  /// Optional per-request total deadline.
  ///
  /// When omitted, [DartIoShipHttpClient] gives a request with an in-memory
  /// body its `defaultTimeout`, and a [bodyStream] upload its `idleTimeout`
  /// instead: how long a multi-hundred-megabyte upload takes depends on the
  /// uplink, so the only deadline that does not cut off a healthy one is
  /// "nothing moved for this long".
  final Duration? timeout;

  /// Optional cancellation trigger (for example [VerbContext.interrupted])
  /// that aborts an in-flight request immediately when it completes.
  final Future<void>? cancel;

  /// Effective content length from [contentLength] or [bodyBytes].
  int? get resolvedContentLength => contentLength ?? bodyBytes?.length;
}

/// An HTTP response with normalized header access and JSON/text helpers.
final class ShipHttpResponse {
  /// Creates a [ShipHttpResponse].
  ShipHttpResponse({
    required this.statusCode,
    Map<String, String> headers = const {},
    Uint8List? bodyBytes,
  }) : headers = Map.unmodifiable({
         for (final MapEntry(:key, :value) in headers.entries)
           key.toLowerCase(): value,
       }),
       bodyBytes = bodyBytes ?? Uint8List(0);

  /// HTTP status code (for example `200`, `201`, `429`).
  final int statusCode;

  /// Response headers with lowercase keys.
  final Map<String, String> headers;

  /// Raw response body bytes.
  final Uint8List bodyBytes;

  /// Whether [statusCode] is in the `2xx` range.
  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  /// Decodes [bodyBytes] as UTF-8 text (replacing malformed sequences).
  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);

  /// Looks up [name] case-insensitively in [headers].
  String? header(String name) => headers[name.toLowerCase()];

  /// Decodes [bodyBytes] as UTF-8 JSON and requires a top-level JSON
  /// object.
  ///
  /// Throws a [FormatException] if the body is not valid UTF-8, not valid JSON,
  /// or not a JSON object.
  Map<String, Object?> jsonMap() {
    final text = utf8.decode(bodyBytes);
    final decoded = jsonDecode(text);
    if (decoded is Map<String, Object?>) {
      return decoded;
    }
    throw FormatException(
      'expected JSON object in HTTP $statusCode response, got '
      '${decoded.runtimeType}',
    );
  }
}

/// Injectable HTTP transport seam so store API clients can be tested without
/// hitting the network.
typedef ShipHttpTransport =
    Future<ShipHttpResponse> Function(ShipHttpRequest request);

/// Streaming [ShipHttpTransport] backed by `dart:io`'s [HttpClient].
final class DartIoShipHttpClient {
  /// Creates a client wrapping [client] (or a fresh [HttpClient] owned by this
  /// instance).
  ///
  /// Defaults [followRedirects] to `false` so authenticated requests never
  /// silently follow cross-host or scheme-downgrading redirects unless opted
  /// in explicitly.
  DartIoShipHttpClient({
    HttpClient? client,
    this.connectionTimeout = const Duration(seconds: 30),
    this.defaultTimeout = const Duration(minutes: 5),
    this.idleTimeout = const Duration(minutes: 5),
    this.followRedirects = false,
    this.maxRedirects = 5,
    this.maxResponseBytes = 64 * 1024 * 1024,
  }) : _ownsClient = client == null,
       _client = _initHttpClient(
         client: client,
         connectionTimeout: connectionTimeout,
         defaultTimeout: defaultTimeout,
         idleTimeout: idleTimeout,
         maxRedirects: maxRedirects,
         maxResponseBytes: maxResponseBytes,
       );

  static HttpClient _initHttpClient({
    required HttpClient? client,
    required Duration connectionTimeout,
    required Duration defaultTimeout,
    required Duration idleTimeout,
    required int maxRedirects,
    required int maxResponseBytes,
  }) {
    if (connectionTimeout <= Duration.zero) {
      throw ArgumentError.value(
        connectionTimeout,
        'connectionTimeout',
        'must be positive',
      );
    }
    if (defaultTimeout <= Duration.zero) {
      throw ArgumentError.value(
        defaultTimeout,
        'defaultTimeout',
        'must be positive',
      );
    }
    if (idleTimeout <= Duration.zero) {
      throw ArgumentError.value(idleTimeout, 'idleTimeout', 'must be positive');
    }
    if (maxRedirects < 0) {
      throw ArgumentError.value(
        maxRedirects,
        'maxRedirects',
        'must be non-negative',
      );
    }
    if (maxResponseBytes <= 0) {
      throw ArgumentError.value(
        maxResponseBytes,
        'maxResponseBytes',
        'must be positive',
      );
    }
    return client ?? (HttpClient()..connectionTimeout = connectionTimeout);
  }

  final HttpClient _client;
  final bool _ownsClient;

  /// TCP/TLS connection timeout used when creating the default [HttpClient].
  final Duration connectionTimeout;

  /// Total deadline for a request with an in-memory body whose
  /// [ShipHttpRequest.timeout] is omitted.
  final Duration defaultTimeout;

  /// How long a [ShipHttpRequest.bodyStream] upload without its own
  /// [ShipHttpRequest.timeout] may go without a byte sent or received before
  /// it is abandoned.
  final Duration idleTimeout;

  /// Whether redirects are followed automatically.
  final bool followRedirects;

  /// Maximum number of redirects to follow when [followRedirects] is `true`.
  final int maxRedirects;

  /// Maximum number of response body bytes buffered in memory per request.
  final int maxResponseBytes;

  /// Sends [request] and returns its [ShipHttpResponse].
  ///
  /// A request with [ShipHttpRequest.timeout], or with an in-memory body, gets
  /// one total deadline (that timeout, else [defaultTimeout]) across
  /// connecting, sending, and reading the response. A streaming upload without
  /// its own timeout is abandoned only after [idleTimeout] without progress.
  /// Either way the socket is aborted immediately if [ShipHttpRequest.cancel]
  /// completes.
  Future<ShipHttpResponse> send(ShipHttpRequest request) async {
    final totalTimeout =
        request.timeout ?? (request.bodyStream == null ? defaultTimeout : null);
    final target = _redactedTarget(request.uri);
    final outcome = Completer<ShipHttpResponse>();

    HttpClientRequest? ioRequest;
    StreamSubscription<List<int>>? uploadSub;
    Completer<void>? uploadDone;
    StreamSubscription<List<int>>? responseSub;
    Completer<void>? bodyDone;
    var aborted = false;

    void cancelSubscriptions() {
      if (uploadSub case final sub?) {
        uploadSub = null;
        unawaited(sub.cancel().catchError((Object _) {}));
      }
      if (responseSub case final sub?) {
        responseSub = null;
        unawaited(sub.cancel().catchError((Object _) {}));
      }
    }

    void failOnce(ShipHttpException error) {
      if (!aborted) {
        aborted = true;
        cancelSubscriptions();
        if (uploadDone case final pending? when !pending.isCompleted) {
          pending.complete();
        }
        if (bodyDone case final pending? when !pending.isCompleted) {
          pending.complete();
        }
        _abortBestEffort(ioRequest);
      }
      if (!outcome.isCompleted) {
        outcome.completeError(error);
      }
    }

    Timer? timer;
    var progress = _noop;
    if (totalTimeout != null) {
      timer = Timer(totalTimeout, () {
        failOnce(
          ShipHttpException(
            'HTTP ${request.method} $target timed out after '
            '${_formatDelay(totalTimeout)}',
            isTransient: true,
          ),
        );
      });
    } else {
      void armIdleTimer() {
        timer?.cancel();
        timer = Timer(idleTimeout, () {
          failOnce(
            ShipHttpException(
              'HTTP ${request.method} $target made no progress for '
              '${_formatDelay(idleTimeout)}',
              isTransient: true,
            ),
          );
        });
      }

      progress = armIdleTimer;
      armIdleTimer();
    }

    CancelSlot? cancelSlot;
    if (request.cancel case final cancelFuture?) {
      cancelSlot = CancelSlot(() {
        failOnce(ShipHttpException('HTTP ${request.method} $target cancelled'));
      });
      attachCancelListener(cancelFuture, cancelSlot);
    }

    Future<void> run() async {
      var currentMethod = request.method;
      var currentUri = request.uri;
      var currentTarget = target;
      final currentHeaders = Map<String, String>.of(request.headers);
      var currentBodyBytes = request.bodyBytes;
      var currentBodyStream = request.bodyStream;
      var currentContentLength = request.resolvedContentLength;

      try {
        for (var redirectCount = 0; ; redirectCount++) {
          final opened = await _client.openUrl(currentMethod, currentUri);
          ioRequest = opened;
          if (aborted) {
            _abortBestEffort(opened);
            return;
          }
          opened.followRedirects = false;
          for (final MapEntry(:key, :value) in currentHeaders.entries) {
            opened.headers.set(key, value);
          }
          if (currentContentLength case final length?) {
            opened.contentLength = length;
          }
          if (currentBodyBytes case final bytes?) {
            opened.add(bytes);
          } else if (currentBodyStream case final stream?) {
            final done = Completer<void>();
            uploadDone = done;
            final pendingChunks = <List<int>>[];
            var flushing = false;
            var streamEnded = false;
            var needsPause = false;
            var needsCancel = false;

            void finishIfReady() {
              if (streamEnded &&
                  !flushing &&
                  pendingChunks.isEmpty &&
                  !done.isCompleted) {
                done.complete();
              }
            }

            void cancelUploadSubBestEffort() {
              final current = uploadSub;
              uploadSub = null;
              if (current != null) {
                unawaited(current.cancel().catchError((Object _) {}));
              } else {
                needsCancel = true;
              }
            }

            void pump() {
              if (flushing || aborted || needsCancel || done.isCompleted) {
                return;
              }
              if (pendingChunks.isEmpty) {
                finishIfReady();
                return;
              }
              flushing = true;
              final batch = List<List<int>>.of(pendingChunks);
              pendingChunks.clear();
              try {
                for (final chunk in batch) {
                  opened.add(chunk);
                }
              } on Object catch (error, stackTrace) {
                flushing = false;
                cancelUploadSubBestEffort();
                if (!done.isCompleted) {
                  done.completeError(error, stackTrace);
                }
                return;
              }
              unawaited(
                opened.flush().then<void>(
                  (_) {
                    progress();
                    flushing = false;
                    needsPause = false;
                    if (aborted || needsCancel || done.isCompleted) {
                      return;
                    }
                    if (pendingChunks.isNotEmpty) {
                      pump();
                    } else {
                      if (uploadSub case final current? when current.isPaused) {
                        current.resume();
                      }
                      finishIfReady();
                    }
                  },
                  onError: (Object error, StackTrace stackTrace) {
                    flushing = false;
                    needsPause = false;
                    cancelUploadSubBestEffort();
                    if (!done.isCompleted) {
                      done.completeError(error, stackTrace);
                    }
                  },
                ),
              );
            }

            uploadSub = stream.listen(
              (chunk) {
                if (aborted || needsCancel) {
                  return;
                }
                pendingChunks.add(chunk);
                if (uploadSub case final current?) {
                  if (!current.isPaused) {
                    current.pause();
                  }
                } else {
                  needsPause = true;
                }
                pump();
              },
              onDone: () {
                streamEnded = true;
                finishIfReady();
              },
              onError: (Object error, StackTrace stackTrace) {
                if (!done.isCompleted) {
                  done.completeError(error, stackTrace);
                }
              },
              cancelOnError: true,
            );
            if (aborted) {
              cancelSubscriptions();
              _abortBestEffort(opened);
              return;
            }
            if (needsCancel) {
              cancelSubscriptions();
            } else if (needsPause && !done.isCompleted) {
              if (uploadSub case final current? when !current.isPaused) {
                current.pause();
              }
            }
            await done.future;
            uploadSub = null;
            uploadDone = null;
            if (aborted) {
              _abortBestEffort(opened);
              return;
            }
          }

          final ioResponse = await opened.close();
          progress();
          if (aborted) {
            unawaited(
              ioResponse.listen((_) {}).cancel().catchError((Object _) {}),
            );
            _abortBestEffort(opened);
            return;
          }

          final location = ioResponse.headers.value(HttpHeaders.locationHeader);
          if (followRedirects &&
              _isRedirectStatus(ioResponse.statusCode) &&
              location != null) {
            unawaited(
              ioResponse.listen((_) {}).cancel().catchError((Object _) {}),
            );
            if (redirectCount >= maxRedirects) {
              failOnce(
                ShipHttpException(
                  'HTTP $currentMethod $currentTarget exceeded maxRedirects '
                  '($maxRedirects)',
                ),
              );
              return;
            }
            final Uri nextUri;
            try {
              nextUri = currentUri.resolve(location);
            } on FormatException catch (error) {
              failOnce(
                ShipHttpException(
                  'HTTP $currentMethod $currentTarget returned invalid '
                  'redirect Location: ${error.message}',
                ),
              );
              return;
            }
            final nextScheme = nextUri.scheme.toLowerCase();
            final prevScheme = currentUri.scheme.toLowerCase();
            if (nextScheme != 'http' && nextScheme != 'https') {
              failOnce(
                ShipHttpException(
                  'HTTP $currentMethod $currentTarget refused redirect to '
                  'unsupported scheme `$nextScheme`',
                ),
              );
              return;
            }
            if (prevScheme == 'https' && nextScheme == 'http') {
              failOnce(
                ShipHttpException(
                  'HTTP $currentMethod $currentTarget refused insecure '
                  'redirect from https to http',
                ),
              );
              return;
            }
            final crossOrigin =
                prevScheme != nextScheme ||
                currentUri.host.toLowerCase() != nextUri.host.toLowerCase() ||
                currentUri.port != nextUri.port;
            if (crossOrigin) {
              currentHeaders.removeWhere((key, _) {
                final lower = key.toLowerCase();
                return lower == 'authorization' ||
                    lower == 'proxy-authorization' ||
                    lower == 'cookie';
              });
            }
            final status = ioResponse.statusCode;
            final switchToGet =
                status == 303 ||
                ((status == 301 || status == 302) &&
                    currentMethod.toUpperCase() == 'POST');
            if (switchToGet) {
              currentMethod = 'GET';
              currentBodyBytes = null;
              currentBodyStream = null;
              currentContentLength = null;
              currentHeaders.removeWhere((key, _) {
                final lower = key.toLowerCase();
                return lower == 'content-type' ||
                    lower == 'content-length' ||
                    lower == 'transfer-encoding' ||
                    lower == 'content-encoding';
              });
            } else if (currentBodyStream != null) {
              failOnce(
                ShipHttpException(
                  'HTTP $currentMethod $currentTarget cannot follow $status '
                  'redirect with a non-replayable bodyStream',
                ),
              );
              return;
            }
            currentUri = nextUri;
            currentTarget = _redactedTarget(nextUri);
            continue;
          }

          final builder = BytesBuilder(copy: false);
          var receivedBytes = 0;
          final done = Completer<void>();
          bodyDone = done;
          responseSub = ioResponse.listen(
            (chunk) {
              if (aborted) {
                return;
              }
              if (chunk.length > maxResponseBytes - receivedBytes) {
                failOnce(
                  ShipHttpException(
                    'HTTP $currentMethod $currentTarget response exceeded '
                    'maxResponseBytes ($maxResponseBytes)',
                  ),
                );
                return;
              }
              receivedBytes += chunk.length;
              progress();
              builder.add(chunk);
            },
            onDone: () {
              if (!done.isCompleted) {
                done.complete();
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!done.isCompleted) {
                done.completeError(error, stackTrace);
              }
            },
            cancelOnError: true,
          );
          if (aborted) {
            cancelSubscriptions();
            return;
          }
          await done.future;
          responseSub = null;
          bodyDone = null;
          if (aborted) {
            return;
          }

          final responseHeaders = <String, String>{};
          ioResponse.headers.forEach((name, values) {
            responseHeaders[name.toLowerCase()] = values.join(', ');
          });
          if (!outcome.isCompleted) {
            outcome.complete(
              ShipHttpResponse(
                statusCode: ioResponse.statusCode,
                headers: responseHeaders,
                bodyBytes: builder.takeBytes(),
              ),
            );
          }
          return;
        }
      } on SocketException catch (error) {
        failOnce(
          ShipHttpException(
            'HTTP $currentMethod $currentTarget failed: '
            '${_sanitizeErrorMessage(error.message, currentUri)}',
            isTransient: true,
          ),
        );
      } on HttpException catch (error) {
        failOnce(
          ShipHttpException(
            'HTTP $currentMethod $currentTarget failed: '
            '${_sanitizeErrorMessage(error.message, currentUri)}',
            isTransient: true,
          ),
        );
      } on TlsException catch (error) {
        failOnce(
          ShipHttpException(
            'TLS error for $currentTarget: '
            '${_sanitizeErrorMessage(error.message, currentUri)}',
          ),
        );
      } on FileSystemException catch (error) {
        failOnce(
          ShipHttpException(
            'HTTP $currentMethod $currentTarget local file error '
            '(${error.osError?.message ?? error.message})',
          ),
        );
      } on IOException catch (error) {
        failOnce(
          ShipHttpException(
            'HTTP $currentMethod $currentTarget I/O error '
            '(${error.runtimeType})',
            isTransient: true,
          ),
        );
      } on Object catch (error, stackTrace) {
        if (!aborted && !outcome.isCompleted) {
          aborted = true;
          cancelSubscriptions();
          _abortBestEffort(ioRequest);
          outcome.completeError(error, stackTrace);
        }
      }
    }

    unawaited(run());
    try {
      return await outcome.future;
    } finally {
      aborted = true;
      timer?.cancel();
      cancelSlot?.clear();
      unawaited(uploadSub?.cancel().catchError((Object _) {}));
      uploadSub = null;
      unawaited(responseSub?.cancel().catchError((Object _) {}));
      responseSub = null;
    }
  }

  /// Callable alias for [send], matching [ShipHttpTransport].
  Future<ShipHttpResponse> call(ShipHttpRequest request) => send(request);

  /// Closes the underlying [HttpClient] if owned by this instance.
  void close({bool force = false}) {
    if (_ownsClient) {
      _client.close(force: force);
    }
  }

  void _abortBestEffort(HttpClientRequest? request) {
    if (request == null) {
      return;
    }
    try {
      request.abort();
    } on Object {
      // Best-effort abort of an in-flight socket request.
    }
  }
}

/// Parses an HTTP `Retry-After` header (either integer delta-seconds or an
/// RFC 9110 HTTP-date) relative to [now].
///
/// Returns `null` when [headerValue] is missing or unparseable. Past HTTP-dates
/// clamp to [Duration.zero].
Duration? parseRetryAfter(String? headerValue, {DateTime? now}) {
  final trimmed = headerValue?.trim();
  if (trimmed == null || trimmed.isEmpty) {
    return null;
  }
  final seconds = int.tryParse(trimmed, radix: 10);
  if (seconds != null) {
    if (seconds <= 0) {
      return Duration.zero;
    }
    final clamped = seconds > maxRetryAfterSeconds
        ? maxRetryAfterSeconds
        : seconds;
    return Duration(seconds: clamped);
  }
  try {
    final target = HttpDate.parse(trimmed);
    final diff = target.difference((now ?? DateTime.now()).toUtc());
    if (diff.isNegative) {
      return Duration.zero;
    }
    const maxDuration = Duration(seconds: maxRetryAfterSeconds);
    return diff > maxDuration ? maxDuration : diff;
  } on HttpException {
    return null;
  } on FormatException {
    return null;
  }
}

/// Executes [buildRequest] through [transport] with bounded retries on
/// transient HTTP statuses (`429`, `500`, `502`, `503`, `504`) and transient
/// transport failures.
///
/// Only [idempotentHttpMethods] are repeated after a `5xx` or a transport
/// failure, because for any other method the first attempt may have been
/// carried out. A `429` is repeated for every method: the server refused the
/// request without acting on it. [retryNonIdempotent] lifts the restriction
/// for a caller that knows its request is safe to send twice, such as an
/// OAuth token exchange.
///
/// Rebuilds the request via [buildRequest] before each attempt so single-use
/// [ShipHttpRequest.bodyStream] uploads can be retried cleanly. Waits the
/// `Retry-After` a response names, up to [maxRetryAfter]; a response that asks
/// for longer is returned as it is rather than retried early. Cancels
/// immediately on [VerbContext.isInterrupted] / [VerbContext.interrupted].
Future<ShipHttpResponse> sendWithRetry(
  VerbContext context,
  ShipHttpTransport transport,
  ShipHttpRequest Function() buildRequest, {
  int maxAttempts = 4,
  Duration initialBackoff = const Duration(seconds: 1),
  Duration maxBackoff = const Duration(seconds: 30),
  Duration maxRetryAfter = defaultMaxRetryAfter,
  Set<int> retryStatusCodes = defaultRetryStatusCodes,
  bool retryNonIdempotent = false,
  Future<void> Function(Duration delay)? sleep,
  DateTime Function()? now,
}) async {
  if (maxAttempts < 1) {
    throw ArgumentError.value(maxAttempts, 'maxAttempts', 'must be >= 1');
  }
  if (initialBackoff < Duration.zero) {
    throw ArgumentError.value(
      initialBackoff,
      'initialBackoff',
      'must not be negative',
    );
  }
  if (maxBackoff < Duration.zero) {
    throw ArgumentError.value(maxBackoff, 'maxBackoff', 'must not be negative');
  }
  if (maxRetryAfter < Duration.zero) {
    throw ArgumentError.value(
      maxRetryAfter,
      'maxRetryAfter',
      'must not be negative',
    );
  }

  for (var attempt = 1; attempt <= maxAttempts; attempt++) {
    if (context.isInterrupted) {
      throw const ShipHttpException('HTTP request cancelled (interrupted)');
    }
    final bound = _withInterruptionCancel(buildRequest(), context.interrupted);
    final request = bound.request;
    final target = _redactedTarget(request.uri);
    final repeatable =
        retryNonIdempotent ||
        idempotentHttpMethods.contains(request.method.toUpperCase());
    final lastAttempt = attempt == maxAttempts;

    try {
      final response = await _raceTransportWithInterrupt(
        context,
        () => transport(request),
      );
      bound.dispose();
      if (context.isInterrupted) {
        throw const ShipHttpException('HTTP request cancelled (interrupted)');
      }
      final status = response.statusCode;
      if (!retryStatusCodes.contains(status) ||
          lastAttempt ||
          (status != 429 && !repeatable)) {
        return response;
      }

      final retryAfter = parseRetryAfter(
        response.header('retry-after'),
        now: now?.call(),
      );
      if (retryAfter != null && retryAfter > maxRetryAfter) {
        context.log(
          'HTTP $status on ${request.method} $target asks to wait '
          '${_formatDelay(retryAfter)}, longer than '
          '${_formatDelay(maxRetryAfter)}; not retrying',
        );
        return response;
      }
      final delay =
          retryAfter ??
          _clampDelay(_exponentialBackoff(initialBackoff, attempt), maxBackoff);
      context.log(
        'HTTP ${response.statusCode} on ${request.method} $target; '
        'retrying (attempt ${attempt + 1}/$maxAttempts) after '
        '${_formatDelay(delay)}',
      );
      await cancellableDelay(context, delay, sleep: sleep);
      if (context.isInterrupted) {
        throw const ShipHttpException('HTTP retry cancelled (interrupted)');
      }
    } on ShipHttpException catch (error) {
      bound.dispose();
      if (context.isInterrupted ||
          !error.isTransient ||
          lastAttempt ||
          !repeatable) {
        rethrow;
      }
      final delay = _clampDelay(
        _exponentialBackoff(initialBackoff, attempt),
        maxBackoff,
      );
      context.log(
        'transient HTTP error on ${request.method} $target (${error.message}); '
        'retrying (attempt ${attempt + 1}/$maxAttempts) after '
        '${_formatDelay(delay)}',
      );
      await cancellableDelay(context, delay, sleep: sleep);
      if (context.isInterrupted) {
        throw const ShipHttpException('HTTP retry cancelled (interrupted)');
      }
    } on SocketException catch (error) {
      bound.dispose();
      if (context.isInterrupted || lastAttempt || !repeatable) {
        throw ShipHttpException(
          'HTTP ${request.method} $target failed: '
          '${_sanitizeErrorMessage(error.message, request.uri)}',
          isTransient: true,
        );
      }
      final delay = _clampDelay(
        _exponentialBackoff(initialBackoff, attempt),
        maxBackoff,
      );
      context.log(
        'transient network error on ${request.method} $target; '
        'retrying (attempt ${attempt + 1}/$maxAttempts) after '
        '${_formatDelay(delay)}',
      );
      await cancellableDelay(context, delay, sleep: sleep);
      if (context.isInterrupted) {
        throw const ShipHttpException('HTTP retry cancelled (interrupted)');
      }
    } on HttpException catch (error) {
      bound.dispose();
      if (context.isInterrupted || lastAttempt || !repeatable) {
        throw ShipHttpException(
          'HTTP ${request.method} $target failed: '
          '${_sanitizeErrorMessage(error.message, request.uri)}',
          isTransient: true,
        );
      }
      final delay = _clampDelay(
        _exponentialBackoff(initialBackoff, attempt),
        maxBackoff,
      );
      context.log(
        'transient HTTP error on ${request.method} $target; '
        'retrying (attempt ${attempt + 1}/$maxAttempts) after '
        '${_formatDelay(delay)}',
      );
      await cancellableDelay(context, delay, sleep: sleep);
      if (context.isInterrupted) {
        throw const ShipHttpException('HTTP retry cancelled (interrupted)');
      }
    } on TimeoutException {
      bound.dispose();
      if (context.isInterrupted || lastAttempt || !repeatable) {
        throw ShipHttpException(
          'HTTP ${request.method} $target timed out',
          isTransient: true,
        );
      }
      final delay = _clampDelay(
        _exponentialBackoff(initialBackoff, attempt),
        maxBackoff,
      );
      context.log(
        'HTTP timeout on ${request.method} $target; '
        'retrying (attempt ${attempt + 1}/$maxAttempts) after '
        '${_formatDelay(delay)}',
      );
      await cancellableDelay(context, delay, sleep: sleep);
      if (context.isInterrupted) {
        throw const ShipHttpException('HTTP retry cancelled (interrupted)');
      }
    } finally {
      bound.dispose();
    }
  }

  throw StateError('unreachable');
}

Duration _exponentialBackoff(Duration initial, int attempt) {
  if (initial == Duration.zero) {
    return Duration.zero;
  }
  final shift = attempt - 1;
  if (shift >= 30) {
    return const Duration(days: 1);
  }
  return initial * (1 << shift);
}

Duration _clampDelay(Duration value, Duration max) {
  if (value <= Duration.zero) {
    return Duration.zero;
  }
  return value > max ? max : value;
}

/// Strips query parameters and userinfo so SAS tokens and presigned upload
/// credentials never appear in logs or exceptions.
String _redactedTarget(Uri uri) {
  final host = uri.host.contains(':') && !uri.host.startsWith('[')
      ? '[${uri.host}]'
      : uri.host;
  final authority = uri.hasPort ? '$host:${uri.port}' : host;
  final path = uri.path.isEmpty ? '/' : uri.path;
  return '${uri.scheme}://$authority$path';
}

bool _isRedirectStatus(int statusCode) =>
    statusCode == 301 ||
    statusCode == 302 ||
    statusCode == 303 ||
    statusCode == 307 ||
    statusCode == 308;

String _sanitizeErrorMessage(String message, Uri uri) {
  var sanitized = message;
  void redactToken(String token) {
    if (token.isNotEmpty && sanitized.contains(token)) {
      sanitized = sanitized.replaceAll(token, '<redacted>');
    }
    if (token.isNotEmpty && _hasValidPercentEscapes(token)) {
      final decoded = Uri.decodeComponent(token);
      if (decoded.length >= ciMaskMinimumLength &&
          sanitized.contains(decoded)) {
        sanitized = sanitized.replaceAll(decoded, '<redacted>');
      }
    }
  }

  final full = uri.toString();
  if (full.isNotEmpty && sanitized.contains(full)) {
    sanitized = sanitized.replaceAll(full, _redactedTarget(uri));
  }
  if (uri.userInfo.isNotEmpty) {
    redactToken(uri.userInfo);
    final colon = uri.userInfo.indexOf(':');
    final secretPart = colon >= 0
        ? uri.userInfo.substring(colon + 1)
        : uri.userInfo;
    if (secretPart.length >= ciMaskMinimumLength) {
      redactToken(secretPart);
    } else if (_hasValidPercentEscapes(secretPart)) {
      final decodedSecret = Uri.decodeComponent(secretPart);
      if (decodedSecret.length >= ciMaskMinimumLength) {
        redactToken(decodedSecret);
      }
    }
  }
  if (uri.hasQuery && uri.query.isNotEmpty) {
    if (sanitized.contains(uri.query)) {
      sanitized = sanitized.replaceAll(uri.query, '<redacted>');
    }
    for (final part in uri.query.split('&')) {
      final eq = part.indexOf('=');
      final value = eq >= 0 ? part.substring(eq + 1) : part;
      if (value.length >= ciMaskMinimumLength) {
        redactToken(value);
      } else if (_hasValidPercentEscapes(value)) {
        final decodedVal = Uri.decodeComponent(value);
        if (decodedVal.length >= ciMaskMinimumLength) {
          redactToken(decodedVal);
        }
      }
    }
  }
  if (uri.hasFragment && uri.fragment.isNotEmpty) {
    redactToken(uri.fragment);
  }
  return sanitized;
}

void _noop() {}

bool _hasValidPercentEscapes(String value) {
  for (var i = 0; i < value.length; i++) {
    if (value.codeUnitAt(i) != 0x25) {
      continue;
    }
    if (i + 2 >= value.length ||
        !_isHexDigit(value.codeUnitAt(i + 1)) ||
        !_isHexDigit(value.codeUnitAt(i + 2))) {
      return false;
    }
    i += 2;
  }
  return true;
}

bool _isHexDigit(int c) =>
    (c >= 0x30 && c <= 0x39) ||
    (c >= 0x41 && c <= 0x46) ||
    (c >= 0x61 && c <= 0x66);

({ShipHttpRequest request, void Function() dispose}) _withInterruptionCancel(
  ShipHttpRequest request,
  Future<void> interrupted,
) {
  final existing = request.cancel;
  if (existing == null) {
    return (
      request: ShipHttpRequest(
        method: request.method,
        uri: request.uri,
        headers: request.headers,
        bodyBytes: request.bodyBytes,
        bodyStream: request.bodyStream,
        contentLength: request.contentLength,
        timeout: request.timeout,
        cancel: interrupted,
      ),
      dispose: _noop,
    );
  }
  final combined = Completer<void>();
  void completeOnce() {
    if (!combined.isCompleted) {
      combined.complete();
    }
  }

  final slotA = CancelSlot(completeOnce);
  final slotB = CancelSlot(completeOnce);
  attachCancelListener(existing, slotA);
  attachCancelListener(interrupted, slotB);
  return (
    request: ShipHttpRequest(
      method: request.method,
      uri: request.uri,
      headers: request.headers,
      bodyBytes: request.bodyBytes,
      bodyStream: request.bodyStream,
      contentLength: request.contentLength,
      timeout: request.timeout,
      cancel: combined.future,
    ),
    dispose: () {
      slotA.clear();
      slotB.clear();
    },
  );
}

Future<ShipHttpResponse> _raceTransportWithInterrupt(
  VerbContext context,
  Future<ShipHttpResponse> Function() invoke,
) async {
  if (context.isInterrupted) {
    throw const ShipHttpException('HTTP request cancelled (interrupted)');
  }
  final completer = Completer<ShipHttpResponse>();
  final transportFuture = Future<ShipHttpResponse>.sync(invoke);
  unawaited(
    transportFuture.then(
      (response) {
        if (!completer.isCompleted) {
          completer.complete(response);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    ),
  );
  final slot = CancelSlot(() {
    if (!completer.isCompleted) {
      completer.completeError(
        const ShipHttpException('HTTP request cancelled (interrupted)'),
      );
    }
  });
  attachCancelListener(context.interrupted, slot);
  try {
    return await completer.future;
  } finally {
    slot.clear();
  }
}

String _formatDelay(Duration delay) {
  if (delay.inMilliseconds < 1000) {
    return '${delay.inMilliseconds}ms';
  }
  final seconds = delay.inMilliseconds / 1000;
  return seconds == seconds.truncateToDouble()
      ? '${delay.inSeconds}s'
      : '${seconds.toStringAsFixed(1)}s';
}
