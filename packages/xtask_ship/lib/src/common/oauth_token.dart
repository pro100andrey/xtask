/// What the stores' OAuth 2.0 token exchanges share: the form that is posted
/// and the token that is kept while it lasts.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import 'http_transport.dart';

/// Posts [fields] to the token endpoint [uri] as a form and returns the answer,
/// whatever its status. The request is repeated as [sendWithRetry] does:
/// issuing a token again has no side effect. No message is made here, so none
/// can carry a secret of [fields].
Future<ShipHttpResponse> postOAuthForm(
  VerbContext context,
  ShipHttpTransport transport,
  Uri uri,
  Map<String, String> fields, {
  required int maxAttempts,
  required Future<void> Function(Duration delay)? sleep,
  required DateTime Function() now,
}) {
  const encode = Uri.encodeQueryComponent;
  final body = Uint8List.fromList(
    utf8.encode(
      [
        for (final MapEntry(:key, :value) in fields.entries)
          '${encode(key)}=${encode(value)}',
      ].join('&'),
    ),
  );
  return sendWithRetry(
    context,
    transport,
    () => ShipHttpRequest(
      method: 'POST',
      uri: uri,
      headers: const {
        'Content-Type': 'application/x-www-form-urlencoded',
        'Accept': 'application/json',
      },
      bodyBytes: body,
    ),
    maxAttempts: maxAttempts,
    retryNonIdempotent: true,
    sleep: sleep,
    now: now,
  );
}

/// The lifetime an `expires_in` of a token answer states, or an hour when it
/// states none. Azure AD writes the number as a string.
Duration oauthTokenLifetime(Object? expiresIn) {
  final seconds = switch (expiresIn) {
    final int value => value,
    final String text => int.tryParse(text.trim(), radix: 10),
    _ => null,
  };
  return Duration(seconds: seconds != null && seconds > 0 ? seconds : 3600);
}

/// One access token, exchanged again when it is about to run out.
final class OAuthTokenHolder {
  /// Creates an [OAuthTokenHolder] that holds nothing yet.
  OAuthTokenHolder({required this.now, required this.leeway});

  /// The clock the lifetime is measured with.
  final DateTime Function() now;

  /// A token with less than this left is not handed out again.
  final Duration leeway;

  String? _token;
  late DateTime _askedAt;
  late DateTime _expiresAt;

  /// The token exchanged last, expired or not.
  String? get last => _token;

  /// The held token, or the one [exchange] answers. [exchange] is given the
  /// time it was asked at, which the lifetime is counted from: the token was
  /// issued no earlier. A clock that went back before it drops the token, and
  /// a failed [exchange] keeps what was held.
  Future<String> get(
    Future<({String token, Duration lifetime})> Function(DateTime askedAt)
    exchange,
  ) async {
    final askedAt = now().toUtc();
    final held = _token;
    if (held != null &&
        !askedAt.isBefore(_askedAt) &&
        _expiresAt.difference(askedAt) >= leeway) {
      return held;
    }
    final (:token, :lifetime) = await exchange(askedAt);
    _token = token;
    _askedAt = askedAt;
    _expiresAt = askedAt.add(lifetime);
    return token;
  }
}
