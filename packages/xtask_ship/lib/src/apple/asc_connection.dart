/// How a verb reaches App Store Connect.
library;

import '../common/http_transport.dart';
import '../crypto/jwt.dart';

/// How requests to the App Store Connect API are sent, signed and timed.
///
/// Nothing in it is needed against Apple's service: each value replaces one
/// part, for a proxy, a key held elsewhere or a test.
final class AscConnection {
  /// Creates an [AscConnection].
  const AscConnection({
    this.transport,
    this.jwtSigner,
    this.baseUri,
    this.sleep,
    this.now,
  });

  /// Sends the requests; a `dart:io` HTTP client of the run's own when null.
  final ShipHttpTransport? transport;

  /// Signs the API tokens; the API key's private key when null.
  final JwtSigner? jwtSigner;

  /// The API's base address, `https://api.appstoreconnect.apple.com/v1` when
  /// null.
  final Uri? baseUri;

  /// Waits between attempts and between polls; a real delay when null.
  final Future<void> Function(Duration delay)? sleep;

  /// The clock the API tokens are dated by; [DateTime.now] when null.
  final DateTime Function()? now;
}
