import 'dart:math';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';

/// Exception thrown when cryptographic parsing, signing, or decryption fails.
///
/// Error messages never contain secret keys, passphrases, or plaintext data.
final class CryptoException extends ShipException {
  /// Creates a [CryptoException] with a diagnostic [message] that holds no
  /// secret.
  ///
  /// Its exit code is [ExitCode.invalidFile]: what cannot be parsed or
  /// decrypted is a key or a file the configuration gave.
  const CryptoException(super.message) : super(exitCode: ExitCode.invalidFile);
}

/// Compares two byte sequences in constant time for equal-length inputs.
bool constantTimeEquals(Uint8List a, Uint8List b) {
  if (a.length != b.length) {
    return false;
  }
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

BigInt internalBytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final byte in bytes) {
    result = (result << 8) | BigInt.from(byte & 0xff);
  }
  return result;
}

Uint8List internalBigIntToBytes(BigInt value, int length) {
  if (value.isNegative) {
    throw const CryptoException('Negative integer cannot be unsigned-encoded');
  }
  if (value.bitLength > length * 8) {
    throw const CryptoException('Integer overflows target fixed byte length');
  }
  final out = Uint8List(length);
  var current = value;
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (current & _bigInt0xff).toInt();
    current = current >> 8;
  }
  return out;
}

final _bigInt0xff = BigInt.from(0xff);

final internalBigIntThree = BigInt.from(3);

int internalReadUint32Be(Uint8List bytes, int offset) =>
    ((bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3]) &
    0xffffffff;

void internalWriteUint32Be(Uint8List bytes, int offset, int value) {
  bytes[offset] = (value >>> 24) & 0xff;
  bytes[offset + 1] = (value >>> 16) & 0xff;
  bytes[offset + 2] = (value >>> 8) & 0xff;
  bytes[offset + 3] = value & 0xff;
}

Uint8List internalRandomBytes(Random random, int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = random.nextInt(256);
  }
  return out;
}
