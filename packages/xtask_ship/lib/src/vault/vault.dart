/// The encrypted certificate vault.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../crypto.dart';
import '../secret.dart';
import 'audit.dart';
import 'backend.dart';
import 'fastlane_match.dart';
import 'metadata.dart';
import 'paths.dart';

/// High-level encrypted certificate vault supporting Apple (iOS/macOS),
/// Android, and Windows artifacts, authenticated AES-256-GCM encryption,
/// Fastlane `match` read compatibility, and expiration auditing.
final class CertVault {
  /// Creates a [CertVault] backed by [backend] and encrypted with [passphrase].
  ///
  /// [format] is how the files are encrypted. When [fastlaneCompatCipher] is
  /// omitted, [readFastlaneMatchEntry] automatically detects Fastlane `match`
  /// V2 (`match_encrypted_v2__` AES-256-GCM via [FastlaneMatchV2Cipher]) and
  /// otherwise tries Fastlane `match` V1 (`FastlaneMatchCipher.legacyV1()`
  /// `EVP_BytesToKey` MD5, then `PBKDF2-SHA256`, then `EVP_BytesToKey` SHA-256)
  /// with payload signature verification.
  ///
  /// What [readBytes] has decrypted and [writeBytes] has written stays in this
  /// object, in memory only, and later reads are answered from there. A change
  /// made to [backend] by anything else is not seen.
  CertVault({
    required this.backend,
    required String passphrase,
    VaultFormat? format,
    this.fastlaneCompatCipher,
  }) : _passphrase = passphrase,
       format = format ?? VaultFormat() {
    if (passphrase.isEmpty) {
      throw const SecretException(
        'certificate vault passphrase must not be empty',
      );
    }
  }

  /// File suffix for encrypted sidecar metadata entries.
  static const metadataSuffix = '.meta.json';

  /// Underlying encrypted storage backend.
  final VaultBackend backend;

  /// Encrypted format used by [readBytes] and [writeBytes].
  final VaultFormat format;

  /// Optional explicit cipher used by [readFastlaneMatchEntry].
  final VaultCipher? fastlaneCompatCipher;

  final String _passphrase;
  final _plaintext = <String, Uint8List>{};
  Future<VaultKey?>? _existing;
  Future<VaultKey>? _created;

  /// Deterministic vault path for an Apple X.509 certificate (`.cer`).
  static String appleCertPath(String type, String id) {
    final safeType = _validateSegment(type, 'type');
    final safeId = _validateSegment(id, 'id');
    return 'apple/certs/$safeType/$safeId.cer';
  }

  /// Deterministic vault path for an Apple signing private key (`.key`).
  static String appleKeyPath(String type, String id) {
    final safeType = _validateSegment(type, 'type');
    final safeId = _validateSegment(id, 'id');
    return 'apple/certs/$safeType/$safeId.key';
  }

  /// Deterministic vault path for an Apple PKCS#12 certificate+key bundle
  /// (`.p12`).
  static String appleP12Path(String type, String id) {
    final safeType = _validateSegment(type, 'type');
    final safeId = _validateSegment(id, 'id');
    return 'apple/certs/$safeType/$safeId.p12';
  }

  /// Deterministic vault path for an Apple provisioning profile.
  static String appleProfilePath(
    String type,
    String bundleId, {
    String extension = 'mobileprovision',
  }) {
    final safeType = _validateSegment(type, 'type');
    final safeBundleId = _validateSegment(bundleId, 'bundleId');
    final safeExt = _validateSegment(extension, 'extension');
    return 'apple/profiles/$safeType/$safeBundleId.$safeExt';
  }

  /// Deterministic vault path for an Android signing keystore.
  static String androidKeystorePath(
    String packageName, {
    String alias = 'upload',
  }) {
    final safePkg = _validateSegment(packageName, 'packageName');
    final safeAlias = _validateSegment(alias, 'alias');
    return 'android/keystores/$safePkg/$safeAlias.jks';
  }

  /// Deterministic vault path for a Windows code-signing PFX bundle.
  static String windowsPfxPath(String appId, {String name = 'signing'}) {
    final safeAppId = _validateSegment(appId, 'appId');
    final safeName = _validateSegment(name, 'name');
    return 'windows/certs/$safeAppId/$safeName.pfx';
  }

  /// Deterministic sidecar metadata path corresponding to [entryPath].
  ///
  /// Idempotent if [entryPath] already ends with [metadataSuffix].
  static String metadataPathFor(String entryPath) {
    final safe = validateVaultRelativePath(entryPath);
    if (safe.endsWith(metadataSuffix)) {
      return safe;
    }
    return '$safe$metadataSuffix';
  }

  /// Fastlane `match`-compatible certificate path (`certs/<type>/<id>.<ext>`).
  static String fastlaneMatchCertPath(
    String type,
    String id, {
    String extension = 'cer',
  }) {
    final safeType = _validateSegment(type, 'type');
    final safeId = _validateSegment(id, 'id');
    final safeExt = _validateSegment(extension, 'extension');
    return 'certs/$safeType/$safeId.$safeExt';
  }

  /// Fastlane `match`-compatible provisioning profile path
  /// (`profiles/<type>/<prefix>_<bundleId>.<ext>`).
  static String fastlaneMatchProfilePath(
    String type,
    String prefix,
    String bundleId, {
    String extension = 'mobileprovision',
  }) {
    final safeType = _validateSegment(type, 'type');
    final safePrefix = _validateSegment(prefix, 'prefix');
    final safeBundleId = _validateSegment(bundleId, 'bundleId');
    final safeExt = _validateSegment(extension, 'extension');
    return 'profiles/$safeType/${safePrefix}_$safeBundleId.$safeExt';
  }

  /// Checks the passphrase against the vault before anything depends on it.
  ///
  /// A vault that holds nothing yet accepts any.
  Future<void> verifyPassphrase() => _existingKey();

  /// Reads and decrypts the entry at [relativePath], returning `null` if
  /// absent.
  Future<Uint8List?> readBytes(String relativePath) async {
    final safe = validateVaultRelativePath(relativePath);
    if (_plaintext[safe] case final known?) {
      return Uint8List.fromList(known);
    }
    final encrypted = await backend.readEncrypted(safe);
    if (encrypted == null) {
      return null;
    }
    if (VaultFormat.fileVersion(encrypted) == 1) {
      throw _formatOne(safe);
    }
    final key = await _existingKey();
    try {
      if (key == null) {
        throw const CryptoException('it is not an encrypted vault file');
      }
      final decrypted = key.open(encrypted, safe);
      _plaintext[safe] = Uint8List.fromList(decrypted);
      return decrypted;
    } on CryptoException catch (error) {
      throw ShipException(
        'failed to decrypt vault entry `$safe`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  /// Encrypts [plaintext] and writes it to [relativePath].
  ///
  /// The first write into a vault that holds nothing yet writes its header.
  Future<void> writeBytes(String relativePath, Uint8List plaintext) async {
    final safe = _validateEntryPath(relativePath);
    final copy = Uint8List.fromList(plaintext);
    final key = await _existingKey() ?? await (_created ??= _createKey());
    // A write that fails may have stored anything, so nothing stays known.
    _plaintext.remove(safe);
    await backend.writeEncrypted(safe, key.seal(copy, safe));
    _plaintext[safe] = copy;
  }

  /// The key the vault's header gives, or `null` when the vault has neither a
  /// header nor an encrypted file.
  Future<VaultKey?> _existingKey() async {
    final pending = _existing ??= _readKey();
    final key = await pending;
    if (key == null && identical(_existing, pending)) {
      _existing = null;
    }
    return key;
  }

  Future<VaultKey?> _readKey() async {
    final header = await backend.readEncrypted(VaultFormat.headerPath);
    if (header != null) {
      try {
        return format.openKey(header, _passphrase);
      } on CryptoException catch (error) {
        throw ShipException(error.message, exitCode: ExitCode.invalidFile);
      }
    }
    // A new header beside files of another key would leave the vault half
    // readable.
    for (final path in await backend.listPaths()) {
      final data = await backend.readEncrypted(path);
      switch (data == null ? null : VaultFormat.fileVersion(data)) {
        case null:
          continue;
        case 1:
          throw _formatOne(path);
        default:
          throw ShipException(
            'certificate vault header `${VaultFormat.headerPath}` is missing '
            'although `$path` is encrypted: restore the header from the '
            "vault's git history",
            exitCode: ExitCode.invalidFile,
          );
      }
    }
    return null;
  }

  Future<VaultKey> _createKey() async {
    final (header, key) = format.createKey(_passphrase);
    await backend.writeEncrypted(VaultFormat.headerPath, header);
    _existing = Future.value(key);
    return key;
  }

  /// Reads and parses sidecar [CertMetadata] for [entryPath], or `null` if
  /// absent.
  Future<CertMetadata?> readMetadata(String entryPath) async {
    final metaPath = metadataPathFor(entryPath);
    final bytes = await readBytes(metaPath);
    if (bytes == null) {
      return null;
    }
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, Object?>) {
        throw const FormatException('expected a JSON object');
      }
      return CertMetadata.fromJson(decoded);
    } on FormatException catch (error) {
      throw ShipException(
        'invalid metadata at `$metaPath`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  /// Encrypts and writes sidecar [metadata] for [entryPath].
  Future<void> writeMetadata(String entryPath, CertMetadata metadata) async {
    final metaPath = metadataPathFor(entryPath);
    final encoded = Uint8List.fromList(
      utf8.encode(jsonEncode(metadata.toJson())),
    );
    await writeBytes(metaPath, encoded);
  }

  /// Lists all decrypted [CertMetadata] records in the vault keyed by their
  /// artifact entry path (with [metadataSuffix] stripped).
  ///
  /// Optionally restricts listing to [platform] and/or [prefix].
  Future<Map<String, CertMetadata>> listMetadata({
    VaultPlatform? platform,
    String? prefix,
  }) async {
    final paths = await backend.listPaths(prefix: prefix);
    final result = <String, CertMetadata>{};
    for (final path in paths) {
      if (!path.endsWith(metadataSuffix)) {
        continue;
      }
      final entryPath = path.substring(0, path.length - metadataSuffix.length);
      if (entryPath.isEmpty) {
        continue;
      }
      final metadata = await readMetadata(path);
      if (metadata == null) {
        continue;
      }
      if (platform != null && metadata.platform != platform) {
        continue;
      }
      result[entryPath] = metadata;
    }
    return result;
  }

  /// Deletes [relativePath] and, when [includeMetadata] is `true`, its sidecar
  /// metadata file.
  Future<void> deleteEntry(
    String relativePath, {
    bool includeMetadata = true,
  }) async {
    final safe = _validateEntryPath(relativePath);
    _plaintext.remove(safe);
    await backend.delete(safe);
    if (includeMetadata && !safe.endsWith(metadataSuffix)) {
      _plaintext.remove(metadataPathFor(safe));
      await backend.delete(metadataPathFor(safe));
    }
  }

  /// Reads and decrypts an entry from an existing Fastlane `match` git
  /// repository (for example `certs/distribution/<id>.cer`,
  /// `certs/distribution/<id>.p12`, or
  /// `profiles/appstore/AppStore_<bundleId>.mobileprovision`).
  ///
  /// Supports both Fastlane `match` Encryption V2 (`match_encrypted_v2__`
  /// authenticated AES-256-GCM via [FastlaneMatchV2Cipher]) and Encryption V1
  /// (OpenSSL `Salted__` AES-256-CBC via [FastlaneMatchCipher.legacyV1] and
  /// `PBKDF2-SHA256`, validating decrypted bytes against known certificate,
  /// key, profile, JSON, or XML signatures during multi-KDF fallback).
  ///
  /// Returns `null` if [relativePath] does not exist in [backend].
  Future<Uint8List?> readFastlaneMatchEntry(String relativePath) async {
    final safe = validateVaultRelativePath(relativePath);
    final encrypted = await backend.readEncrypted(safe);
    if (encrypted == null) {
      return null;
    }

    if (fastlaneCompatCipher case final explicitCipher?) {
      try {
        return explicitCipher.decrypt(encrypted, _passphrase);
      } on CryptoException catch (error) {
        throw ShipException(
          'failed to decrypt Fastlane match entry `$safe`: ${error.message}',
          exitCode: ExitCode.invalidFile,
        );
      }
    }

    if (FastlaneMatchV2Cipher.isV2Payload(encrypted)) {
      try {
        return FastlaneMatchV2Cipher().decrypt(encrypted, _passphrase);
      } on CryptoException catch (error) {
        throw ShipException(
          'failed to decrypt Fastlane match entry `$safe`: ${error.message}',
          exitCode: ExitCode.invalidFile,
        );
      }
    }

    final candidates = <VaultCipher>[
      const FastlaneMatchCipher.legacyV1(),
      FastlaneMatchCipher(),
      FastlaneMatchCipher(kdf: FastlaneMatchKdf.evpBytesToKeySha256),
    ];
    CryptoException? lastError;
    var sawUnrecognizedPlaintext = false;
    for (final candidate in candidates) {
      try {
        final decrypted = candidate.decrypt(encrypted, _passphrase);
        if (looksLikeValidFastlanePayload(decrypted)) {
          return decrypted;
        }
        sawUnrecognizedPlaintext = true;
      } on CryptoException catch (error) {
        lastError = error;
      }
    }
    final detail = sawUnrecognizedPlaintext
        ? 'decrypted bytes did not match any known certificate, key, or '
              'provisioning profile signature (wrong passphrase or KDF)'
        : (lastError?.message ?? 'unknown error');
    throw ShipException(
      'failed to decrypt Fastlane match entry `$safe`: $detail',
      exitCode: ExitCode.invalidFile,
    );
  }

  /// Audits expiration dates of all metadata entries in the vault relative to
  /// [now] (defaulting to [DateTime.now]), flagging entries expiring within
  /// [warnBefore] as [CertHealthStatus.expiringSoon].
  Future<CertAuditReport> auditExpirations({
    Duration warnBefore = const Duration(days: 30),
    DateTime Function()? now,
    VaultPlatform? platform,
  }) async {
    if (warnBefore < Duration.zero) {
      throw ArgumentError.value(
        warnBefore,
        'warnBefore',
        'must not be negative',
      );
    }
    final current = (now ?? DateTime.now)().toUtc();
    final entries = await listMetadata(platform: platform);
    final findings = <CertAuditFinding>[];
    for (final MapEntry(key: path, value: metadata) in entries.entries) {
      final expiresAt = metadata.expiresAt?.toUtc();
      if (expiresAt == null) {
        findings.add(
          CertAuditFinding(
            path: path,
            metadata: metadata,
            status: CertHealthStatus.valid,
            remaining: null,
          ),
        );
        continue;
      }
      final remaining = expiresAt.difference(current);
      final status = remaining <= Duration.zero
          ? CertHealthStatus.expired
          : remaining <= warnBefore
          ? CertHealthStatus.expiringSoon
          : CertHealthStatus.valid;
      findings.add(
        CertAuditFinding(
          path: path,
          metadata: metadata,
          status: status,
          remaining: remaining,
        ),
      );
    }

    findings.sort((a, b) {
      final severityCompare = severityOrder(
        a.status,
      ).compareTo(severityOrder(b.status));
      if (severityCompare != 0) {
        return severityCompare;
      }
      return a.path.compareTo(b.path);
    });
    return CertAuditReport(findings);
  }

  /// Never exposes the vault passphrase.
  @override
  String toString() =>
      'CertVault(backend: ${backend.runtimeType}, '
      'passphrase: <redacted>)';
}

String _validateEntryPath(String relativePath) {
  final safe = validateVaultRelativePath(relativePath);
  // A file system that ignores case would take the two for one file.
  if (safe.toLowerCase() == VaultFormat.headerPath) {
    throw ShipException(
      'vault path `$relativePath` is the header of the vault and cannot hold '
      'an entry',
      exitCode: ExitCode.invalidFile,
    );
  }
  return safe;
}

ShipException _formatOne(String path) => ShipException(
  'vault entry `$path` is in vault format 1 (a salt in every file), which this '
  'version of xtask_ship does not read, and nothing was converted. Decrypt the '
  'vault with the xtask_ship revision that wrote it and write the files into '
  'an empty vault branch, or point the vault at an empty branch and create new '
  'certificates and profiles with `readonly: false`',
  exitCode: ExitCode.invalidFile,
);

String _validateSegment(String value, String name) {
  final lower = value.toLowerCase();
  if (value.isEmpty ||
      value.trim() != value ||
      value == '.' ||
      value == '..' ||
      value.endsWith('.') ||
      value.endsWith(' ') ||
      lower == '.git' ||
      gitShortNameSegment.hasMatch(lower) ||
      value.contains('/') ||
      value.contains(r'\') ||
      value.contains(':') ||
      value.contains('\x00') ||
      value.contains('\r') ||
      value.contains('\n')) {
    throw ShipException(
      'invalid vault path segment for `$name`: `$value`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return value;
}
