import 'dart:typed_data';

import 'package:xtask_ship/xtask_ship.dart';

/// Signs without a key: each signature is 64 bytes of the number of signatures
/// made so far, so a test tells a token signed again from one kept.
final class FakeJwtSigner implements JwtSigner {
  FakeJwtSigner({this.algorithm = 'ES256'});

  @override
  final String algorithm;

  var signCount = 0;

  @override
  Uint8List sign(Uint8List data) {
    signCount++;
    return Uint8List.fromList(List<int>.filled(64, signCount));
  }
}
