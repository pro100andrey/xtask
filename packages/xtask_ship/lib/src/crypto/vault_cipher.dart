import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'aes.dart';
import 'common.dart';
import 'kdf.dart';

/// Injectable symmetric encryption seam for signing/certificate vaults.
abstract interface class VaultCipher {
  /// Encrypts [plaintext] under [passphrase].
  Uint8List encrypt(Uint8List plaintext, String passphrase);

  /// Decrypts [ciphertext] under [passphrase].
  Uint8List decrypt(Uint8List ciphertext, String passphrase);
}

/// The PBKDF2 a [VaultFormat] derives its master key with.
typedef Pbkdf2 =
    Uint8List Function(
      Uint8List password,
      Uint8List salt, {
      required int iterations,
      required int keyLength,
    });

/// The encrypted format of a certificate vault, version 2.
///
/// The vault has one header, [headerPath]:
/// `'XSHH'(4) || version(1) || iterations(4 BE) || salt(32) || hmac(32)`.
/// PBKDF2-HMAC-SHA256 of the passphrase with that salt is the master key, run
/// once however many files there are. The HMAC, under a key HKDF makes from
/// the master key, covers everything before it, so only somebody who knows the
/// passphrase can write a header that is accepted.
///
/// Every other file is
/// `'XSHP'(4) || version(1) || 0x00 || salt(32) || ciphertext || tag(16)`:
/// AES-256-GCM under a key and nonce that HKDF makes from the master key and
/// the salt of this one file, with the bytes before the ciphertext and the
/// path of the file as additional data.
final class VaultFormat {
  /// Creates a [VaultFormat] that gives a new vault [iterations] of PBKDF2.
  ///
  /// An existing vault is read with the count its header names, from
  /// [minIterations] to [maxIterations]. `deriveMasterKey` replaces PBKDF2,
  /// to watch how often it runs.
  VaultFormat({
    this.iterations = defaultIterations,
    Random? random,
    this._deriveMasterKey = pbkdf2HmacSha256,
  }) : _random = random ?? Random.secure() {
    if (iterations < 1 || iterations > maxIterations) {
      throw ArgumentError.value(
        iterations,
        'iterations',
        'must be between 1 and $maxIterations',
      );
    }
  }

  /// Default PBKDF2-HMAC-SHA256 iteration count (OWASP 2023+ recommendation).
  static const defaultIterations = 210000;

  /// The most PBKDF2 iterations a header may ask for.
  static const maxIterations = 10000000;

  /// The format version of the header and of every file.
  static const version = 2;

  /// Vault-relative path of the header.
  static const headerPath = 'xtask_vault.header';

  /// The first bytes of an encrypted file (`XSHP`).
  static const fileMagic = <int>[0x58, 0x53, 0x48, 0x50];

  /// The first bytes of the header (`XSHH`).
  static const headerMagic = <int>[0x58, 0x53, 0x48, 0x48];

  static const _saltLength = 32;
  static const _macLength = 32;
  static const int _macOffset = 4 + 1 + 4 + _saltLength;
  static const int _headerLength = _macOffset + _macLength;

  /// PBKDF2-HMAC-SHA256 iterations of a vault this format creates.
  final int iterations;
  final Random _random;
  final Pbkdf2 _deriveMasterKey;

  /// The fewest PBKDF2 iterations a header may name: [defaultIterations], or
  /// [iterations] where the caller chose fewer.
  int get minIterations => min(iterations, defaultIterations);

  /// The format version an encrypted file says it has, or `null` if [data] is
  /// not such a file.
  static int? fileVersion(Uint8List data) {
    if (data.length <= fileMagic.length || !_startsWith(data, fileMagic)) {
      return null;
    }
    return data[fileMagic.length];
  }

  /// The header of a new vault under [passphrase], and the key that goes with
  /// it.
  (Uint8List, VaultKey) createKey(String passphrase) {
    final salt = internalRandomBytes(_random, _saltLength);
    final header = Uint8List(_headerLength)..setRange(0, 4, headerMagic);
    header[4] = version;
    internalWriteUint32Be(header, 5, iterations);
    header.setRange(9, _macOffset, salt);
    final master = _master(passphrase, salt, iterations);
    header.setRange(_macOffset, _headerLength, _headerMac(master, header));
    return (header, VaultKey._(master, _random));
  }

  /// The key of the vault whose header is [header].
  ///
  /// Throws [CryptoException] for a header that is damaged, of another format
  /// or outside the accepted iteration counts — all before deriving anything —
  /// and for a passphrase the header was not written with.
  VaultKey openKey(Uint8List header, String passphrase) {
    const restore = "restore `$headerPath` from the vault's git history";
    if (header.length <= 4 || !_startsWith(header, headerMagic)) {
      throw const CryptoException(
        'the certificate vault header is damaged: $restore',
      );
    }
    if (header[4] != version) {
      throw CryptoException(
        'the certificate vault header names vault format ${header[4]}, and '
        'this version of xtask_ship reads format $version: update xtask_ship, '
        'or $restore',
      );
    }
    if (header.length != _headerLength) {
      throw const CryptoException(
        'the certificate vault header is damaged: $restore',
      );
    }
    final count = internalReadUint32Be(header, 5);
    if (count < minIterations || count > maxIterations) {
      throw CryptoException(
        'the certificate vault header asks for $count PBKDF2 iterations, and '
        '$minIterations to $maxIterations are accepted: $restore',
      );
    }
    final salt = Uint8List.sublistView(header, 9, _macOffset);
    final master = _master(passphrase, salt, count);
    if (!constantTimeEquals(
      _headerMac(master, header),
      Uint8List.sublistView(header, _macOffset),
    )) {
      // A wrong passphrase and an altered salt or count cannot be told apart:
      // either one gives another key.
      throw const CryptoException(
        'wrong passphrase for the certificate vault: check the passphrase '
        'secret. If it is right, the vault header was altered: $restore',
      );
    }
    return VaultKey._(master, _random);
  }

  Uint8List _master(String passphrase, Uint8List salt, int count) =>
      _deriveMasterKey(
        Uint8List.fromList(utf8.encode(passphrase)),
        salt,
        iterations: count,
        keyLength: 32,
      );

  static Uint8List _headerMac(Uint8List master, Uint8List header) {
    final macKey = hkdfSha256(
      ikm: master,
      salt: Uint8List(0),
      info: ascii.encode('xtask-ship vault v2 header'),
      length: 32,
    );
    return internalHmacSha256(
      macKey,
      Uint8List.sublistView(header, 0, _macOffset),
    );
  }

  static bool _startsWith(Uint8List data, List<int> magic) {
    for (var i = 0; i < magic.length; i++) {
      if (data[i] != magic[i]) {
        return false;
      }
    }
    return true;
  }
}

/// The master key of one vault, made by [VaultFormat].
final class VaultKey {
  VaultKey._(this._master, this._random);

  static const _saltOffset = 6;
  static const int _headerLength = _saltOffset + VaultFormat._saltLength;
  static const _tagLength = 16;

  final Uint8List _master;
  final Random _random;

  /// Encrypts [plaintext] as the file at [path], the vault-relative path with
  /// `/` separators on every platform.
  Uint8List seal(Uint8List plaintext, String path) {
    final salt = internalRandomBytes(_random, VaultFormat._saltLength);
    // The byte after the version stays zero: it keeps git from taking a file
    // for text and rewriting its line endings.
    final header = Uint8List(_headerLength)
      ..setRange(0, 4, VaultFormat.fileMagic)
      ..setRange(_saltOffset, _headerLength, salt);
    header[4] = VaultFormat.version;
    final (key, nonce) = _fileKey(salt);
    final result = aes256GcmEncrypt(
      key: key,
      iv: nonce,
      plaintext: plaintext,
      aad: _aad(header, path),
    );
    return Uint8List.fromList([...header, ...result.ciphertext, ...result.tag]);
  }

  /// Decrypts [sealed], the file at [path].
  Uint8List open(Uint8List sealed, String path) {
    if (VaultFormat.fileVersion(sealed) != VaultFormat.version ||
        sealed.length < _headerLength + _tagLength) {
      throw const CryptoException(
        'it is not a whole file of this vault format: restore it from the '
        "vault's git history",
      );
    }
    final header = Uint8List.sublistView(sealed, 0, _headerLength);
    final (key, nonce) = _fileKey(
      Uint8List.sublistView(header, _saltOffset),
    );
    final bodyEnd = sealed.length - _tagLength;
    try {
      return aes256GcmDecrypt(
        key: key,
        iv: nonce,
        ciphertext: Uint8List.sublistView(sealed, _headerLength, bodyEnd),
        tag: Uint8List.sublistView(sealed, bodyEnd),
        aad: _aad(header, path),
      );
    } on CryptoException {
      // The header was accepted, so the passphrase is not what is wrong.
      throw const CryptoException(
        'it was altered, damaged or moved here from another path (the '
        "passphrase is right): restore it from the vault's git history",
      );
    }
  }

  /// The AES key and GCM nonce of the file sealed with [salt].
  ///
  /// The nonce cannot repeat under a key: [seal] draws 256 new random bits of
  /// salt every time, so each key and nonce encrypt one message only.
  (Uint8List, Uint8List) _fileKey(Uint8List salt) {
    final material = hkdfSha256(
      ikm: _master,
      salt: salt,
      info: ascii.encode('xtask-ship vault v2 file'),
      length: 44,
    );
    return (
      Uint8List.sublistView(material, 0, 32),
      Uint8List.sublistView(material, 32),
    );
  }

  static Uint8List _aad(Uint8List header, String path) =>
      Uint8List.fromList([...header, ...utf8.encode(path)]);

  @override
  String toString() => 'VaultKey(<redacted>)';
}
