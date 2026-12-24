/// Streaming HTTP transport seam, `dart:io` implementation, and transient
/// retry logic honoring `Retry-After` and [VerbContext.isInterrupted].
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import 'common/cancel.dart';
import 'common/errors.dart';
import 'common/redaction.dart';
import 'polling.dart';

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
  /// When omitted, the package's own client gives a request with an in-memory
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
  DartIoShipHttpClient({
    HttpClient? client,
    this.connectionTimeout = const Duration(seconds: 30),
    this.defaultTimeout = const Duration(minutes: 5),
    this.idleTimeout = const Duration(minutes: 5),
    this.maxResponseBytes = 64 * 1024 * 1024,
  }) : _ownsClient = client == null,
       _client = _initHttpClient(
         client: client,
         connectionTimeout: connectionTimeout,
         defaultTimeout: defaultTimeout,
         idleTimeout: idleTimeout,
         maxResponseBytes: maxResponseBytes,
       );

  static HttpClient _initHttpClient({
    required HttpClient? client,
    required Duration connectionTimeout,
    required Duration defaultTimeout,
    required Duration idleTimeout,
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
  ///
  /// A redirect is returned like any other response and never followed: the
  /// request carries credentials meant for the host it names.
  Future<ShipHttpResponse> send(ShipHttpRequest request) => _Exchange(
    _client,
    request,
    totalTimeout:
        request.timeout ?? (request.bodyStream == null ? defaultTimeout : null),
    idleTimeout: idleTimeout,
    maxResponseBytes: maxResponseBytes,
  ).run();

  /// Callable alias for [send], matching [ShipHttpTransport].
  Future<ShipHttpResponse> call(ShipHttpRequest request) => send(request);

  /// Closes the underlying [HttpClient] if owned by this instance.
  void close({bool force = false}) {
    if (_ownsClient) {
      _client.close(force: force);
    }
  }
}

/// One request on its way: the deadline, the subscriptions and the socket that
/// have to be let go however it ends.
final class _Exchange {
  _Exchange(
    this._client,
    this._request, {
    required this.totalTimeout,
    required this.idleTimeout,
    required this.maxResponseBytes,
  }) : _target = _redactedTarget(_request.uri);

  final HttpClient _client;
  final ShipHttpRequest _request;
  final String _target;

  /// The deadline for the whole exchange, or `null` to give up only after
  /// [idleTimeout] without progress.
  final Duration? totalTimeout;
  final Duration idleTimeout;
  final int maxResponseBytes;

  final _outcome = Completer<ShipHttpResponse>();

  /// Set once nothing more is wanted from the socket.
  var _abandoned = false;

  Timer? _timer;
  HttpClientRequest? _ioRequest;
  _UploadPump? _upload;
  StreamSubscription<List<int>>? _responseSubscription;
  Completer<void>? _responseDone;

  Future<ShipHttpResponse> run() async {
    if (totalTimeout case final total?) {
      _timer = Timer(total, () => _timeOut('timed out after', total));
    } else {
      _armIdleTimer();
    }

    CancelSlot? cancelSlot;
    if (_request.cancel case final cancel?) {
      cancelSlot = CancelSlot(
        () => _fail(
          ShipHttpException('HTTP ${_request.method} $_target cancelled'),
        ),
      );
      attachCancelListener(cancel, cancelSlot);
    }

    unawaited(_converse());
    try {
      return await _outcome.future;
    } finally {
      _abandoned = true;
      _timer?.cancel();
      cancelSlot?.clear();
      _release();
    }
  }

  /// The only place that arms a timer after the start, so that none outlives
  /// the exchange: a flush or a response still pending when a request is
  /// cancelled reports progress afterwards, and a timer armed then would keep
  /// the process running for [idleTimeout].
  void _armIdleTimer() {
    if (_abandoned) {
      return;
    }
    _timer?.cancel();
    _timer = Timer(
      idleTimeout,
      () => _timeOut('made no progress for', idleTimeout),
    );
  }

  void _progress() {
    if (totalTimeout == null) {
      _armIdleTimer();
    }
  }

  void _timeOut(String what, Duration limit) {
    _fail(
      ShipHttpException(
        'HTTP ${_request.method} $_target $what ${_formatDelay(limit)}',
        isTransient: true,
      ),
    );
  }

  /// Completes with [error] and drops whatever is still in flight.
  void _fail(Object error, [StackTrace? stackTrace]) {
    if (!_abandoned) {
      _abandoned = true;
      _release();
      if (_responseDone case final pending? when !pending.isCompleted) {
        pending.complete();
      }
      _abort();
    }
    if (!_outcome.isCompleted) {
      _outcome.completeError(error, stackTrace);
    }
  }

  void _release() {
    _upload?.stop();
    _upload = null;
    unawaited(_responseSubscription?.cancel().catchError((Object _) {}));
    _responseSubscription = null;
  }

  void _abort() {
    try {
      _ioRequest?.abort();
    } on Object {
      // Best-effort abort of an in-flight socket request.
    }
  }

  Future<void> _converse() async {
    try {
      final opened = await _open();
      if (opened == null) {
        return;
      }
      final response = await opened.close();
      _progress();
      if (_abandoned) {
        unawaited(
          response.listen((_) {}).cancel().catchError((Object _) {}),
        );
        _abort();
        return;
      }
      final body = await _readBody(response);
      if (body == null || _outcome.isCompleted) {
        return;
      }
      final headers = <String, String>{};
      response.headers.forEach((name, values) {
        headers[name.toLowerCase()] = values.join(', ');
      });
      _outcome.complete(
        ShipHttpResponse(
          statusCode: response.statusCode,
          headers: headers,
          bodyBytes: body,
        ),
      );
    } on Object catch (error, stackTrace) {
      final translated = _describeFailure(error, _request, _target);
      if (translated == null) {
        _fail(error, stackTrace);
      } else {
        _fail(translated);
      }
    }
  }

  /// Opens the connection and sends everything, or returns `null` if the
  /// exchange was abandoned meanwhile.
  Future<HttpClientRequest?> _open() async {
    final opened = await _client.openUrl(_request.method, _request.uri);
    _ioRequest = opened;
    if (_abandoned) {
      _abort();
      return null;
    }
    opened.followRedirects = false;
    for (final MapEntry(:key, :value) in _request.headers.entries) {
      opened.headers.set(key, value);
    }
    if (_request.resolvedContentLength case final length?) {
      opened.contentLength = length;
    }
    if (_request.bodyBytes case final bytes?) {
      opened.add(bytes);
    } else if (_request.bodyStream case final body?) {
      final upload = _upload = _UploadPump(opened, onProgress: _progress);
      await upload.send(body);
      _upload = null;
      if (_abandoned) {
        _abort();
        return null;
      }
    }
    return opened;
  }

  /// The whole response body, or `null` if the exchange was abandoned while it
  /// was read.
  Future<Uint8List?> _readBody(HttpClientResponse response) async {
    final builder = BytesBuilder(copy: false);
    var received = 0;
    final done = _responseDone = Completer<void>();
    _responseSubscription = response.listen(
      (chunk) {
        if (_abandoned) {
          return;
        }
        if (chunk.length > maxResponseBytes - received) {
          _fail(
            ShipHttpException(
              'HTTP ${_request.method} $_target response exceeded '
              'maxResponseBytes ($maxResponseBytes)',
            ),
          );
          return;
        }
        received += chunk.length;
        _progress();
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
    if (_abandoned) {
      _release();
      return null;
    }
    await done.future;
    _responseSubscription = null;
    _responseDone = null;
    return _abandoned ? null : builder.takeBytes();
  }
}

/// Writes a body stream into a request no faster than the socket takes it: the
/// stream is paused until what it already gave has been flushed.
final class _UploadPump {
  _UploadPump(this._request, {required this.onProgress});

  final HttpClientRequest _request;

  /// Called after every flush.
  final void Function() onProgress;

  final _done = Completer<void>();
  final _pending = <List<int>>[];
  StreamSubscription<List<int>>? _subscription;
  var _flushing = false;
  var _ended = false;

  /// Set by [stop]: nothing more is read or written.
  var _stopped = false;

  /// Set when the request refused a write.
  var _broken = false;

  /// Completes once [body] is written and flushed, or [stop] is called.
  Future<void> send(Stream<List<int>> body) async {
    _subscription = body.listen(
      _take,
      onDone: () {
        _ended = true;
        _finishIfDrained();
      },
      onError: _completeError,
      cancelOnError: true,
    );
    // A synchronous stream may have delivered, or had its chunk refused,
    // before `listen` returned the subscription to act on.
    if (_broken) {
      _cancel();
    } else if (_flushing && !_done.isCompleted) {
      _pause();
    }
    await _done.future;
    _subscription = null;
  }

  void stop() {
    _stopped = true;
    _cancel();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  bool get _halted => _stopped || _broken;

  void _take(List<int> chunk) {
    if (_halted) {
      return;
    }
    _pending.add(chunk);
    _pause();
    _write();
  }

  void _write() {
    if (_flushing || _halted || _done.isCompleted) {
      return;
    }
    if (_pending.isEmpty) {
      _finishIfDrained();
      return;
    }
    _flushing = true;
    final batch = List<List<int>>.of(_pending);
    _pending.clear();
    try {
      batch.forEach(_request.add);
    } on Object catch (error, stackTrace) {
      _refused(error, stackTrace);
      return;
    }
    unawaited(_request.flush().then<void>(_flushed, onError: _refused));
  }

  void _flushed(void _) {
    onProgress();
    _flushing = false;
    if (_halted || _done.isCompleted) {
      return;
    }
    if (_pending.isNotEmpty) {
      _write();
      return;
    }
    if (_subscription case final subscription? when subscription.isPaused) {
      subscription.resume();
    }
    _finishIfDrained();
  }

  void _refused(Object error, StackTrace stackTrace) {
    _flushing = false;
    _broken = true;
    _cancel();
    _completeError(error, stackTrace);
  }

  void _finishIfDrained() {
    if (_ended && !_flushing && _pending.isEmpty && !_done.isCompleted) {
      _done.complete();
    }
  }

  void _completeError(Object error, StackTrace stackTrace) {
    if (!_done.isCompleted) {
      _done.completeError(error, stackTrace);
    }
  }

  void _pause() {
    if (_subscription case final subscription? when !subscription.isPaused) {
      subscription.pause();
    }
  }

  void _cancel() {
    unawaited(_subscription?.cancel().catchError((Object _) {}));
    _subscription = null;
  }
}

/// What [error] from `dart:io` means for [request], or `null` for an error
/// that is not a transport failure.
ShipHttpException? _describeFailure(
  Object error,
  ShipHttpRequest request,
  String target,
) {
  final what = 'HTTP ${request.method} $target';
  String clean(String message) => _sanitizeErrorMessage(message, request.uri);
  return switch (error) {
    SocketException(:final message) ||
    HttpException(:final message) => ShipHttpException(
      '$what failed: ${clean(message)}',
      isTransient: true,
    ),
    TlsException(:final message) => ShipHttpException(
      'TLS error for $target: ${clean(message)}',
    ),
    FileSystemException(:final message, :final osError) => ShipHttpException(
      '$what local file error (${osError?.message ?? message})',
    ),
    IOException() => ShipHttpException(
      '$what I/O error (${error.runtimeType})',
      isTransient: true,
    ),
    _ => null,
  };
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

  for (var attempt = 1; ; attempt++) {
    if (context.isInterrupted) {
      throw const ShipHttpException('HTTP request cancelled (interrupted)');
    }
    final bound = _withInterruptionCancel(buildRequest(), context.interrupted);
    final request = bound.request;
    final what = '${request.method} ${_redactedTarget(request.uri)}';
    final repeatable =
        retryNonIdempotent ||
        idempotentHttpMethods.contains(request.method.toUpperCase());
    final lastAttempt = attempt == maxAttempts;
    final backoff = _clampDelay(
      _exponentialBackoff(initialBackoff, attempt),
      maxBackoff,
    );
    Future<void> retryAfterFailure(String failure, Duration delay) =>
        _retryAfterFailure(
          context,
          '$failure; retrying (attempt ${attempt + 1}/$maxAttempts)',
          delay,
          sleep: sleep,
        );

    final ShipHttpResponse response;
    try {
      response = await _raceTransportWithInterrupt(
        context,
        () => transport(request),
      );
    } on Exception catch (error) {
      final failure = _transientFailure(error, request);
      if (failure == null) {
        rethrow;
      }
      if (context.isInterrupted || lastAttempt || !repeatable) {
        if (identical(failure.gaveUp, error)) {
          rethrow;
        }
        throw failure.gaveUp;
      }
      await retryAfterFailure(failure.logged, backoff);
      continue;
    } finally {
      bound.dispose();
    }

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
        'HTTP $status on $what asks to wait ${_formatDelay(retryAfter)}, '
        'longer than ${_formatDelay(maxRetryAfter)}; not retrying',
      );
      return response;
    }
    await retryAfterFailure('HTTP $status on $what', retryAfter ?? backoff);
  }
}

/// What a transport [error] is reported as once [sendWithRetry] stops trying,
/// and how the retry log names it; `null` for one that is never repeated.
({ShipHttpException gaveUp, String logged})? _transientFailure(
  Exception error,
  ShipHttpRequest request,
) {
  final what = '${request.method} ${_redactedTarget(request.uri)}';
  ShipHttpException failed(String message) => ShipHttpException(
    'HTTP $what failed: ${_sanitizeErrorMessage(message, request.uri)}',
    isTransient: true,
  );
  return switch (error) {
    ShipHttpException(isTransient: true, :final message) => (
      gaveUp: error,
      logged: 'transient HTTP error on $what ($message)',
    ),
    SocketException(:final message) => (
      gaveUp: failed(message),
      logged: 'transient network error on $what',
    ),
    HttpException(:final message) => (
      gaveUp: failed(message),
      logged: 'transient HTTP error on $what',
    ),
    TimeoutException() => (
      gaveUp: ShipHttpException('HTTP $what timed out', isTransient: true),
      logged: 'HTTP timeout on $what',
    ),
    _ => null,
  };
}

/// Logs [failure], waits [delay], and gives up if interrupted meanwhile.
Future<void> _retryAfterFailure(
  VerbContext context,
  String failure,
  Duration delay, {
  Future<void> Function(Duration delay)? sleep,
}) async {
  context.log('$failure after ${_formatDelay(delay)}');
  await cancellableDelay(context, delay, sleep: sleep);
  if (context.isInterrupted) {
    throw const ShipHttpException('HTTP retry cancelled (interrupted)');
  }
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

String _sanitizeErrorMessage(String message, Uri uri) {
  var sanitized = message;
  void redactToken(String token) {
    if (token.isNotEmpty && sanitized.contains(token)) {
      sanitized = sanitized.replaceAll(token, '<redacted>');
    }
    if (token.isNotEmpty) {
      final decoded = _percentDecoded(token);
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
    } else {
      final decodedSecret = _percentDecoded(secretPart);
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
      } else {
        final decodedVal = _percentDecoded(value);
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

/// [value] with its `%XX` escapes decoded, or as it is written when they do not
/// decode: an escape that is cut short, or bytes that are no UTF-8.
String _percentDecoded(String value) {
  if (!_hasValidPercentEscapes(value)) {
    return value;
  }
  try {
    return Uri.decodeComponent(value);
  } on FormatException {
    return value;
  }
}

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
