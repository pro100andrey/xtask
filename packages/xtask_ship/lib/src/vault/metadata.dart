/// What a vault entry is, and the metadata kept beside it.
library;

import 'vault.dart';

/// Target signing platform stored in a [CertVault].
enum VaultPlatform {
  /// Apple platforms (iOS and macOS certificates, private keys, and profiles).
  apple,

  /// Android upload and release keystores.
  android,

  /// Windows code-signing PFX certificates.
  windows,
}

/// Kind of artifact stored inside a [CertVault].
enum VaultEntryKind {
  /// DER-encoded Apple X.509 signing certificate (`.cer`).
  appleCertificate,

  /// Apple signing private key (`.key`) or PKCS#12 bundle (`.p12`).
  applePrivateKey,

  /// Apple provisioning profile (`.mobileprovision` or `.provisionprofile`).
  appleProfile,

  /// Android signing keystore (`.jks` or `.keystore`).
  androidKeystore,

  /// Windows code-signing certificate bundle (`.pfx`).
  windowsPfx,

  /// Sidecar JSON metadata entry (`.meta.json`).
  metadata,
}

/// Strict, JSON-serializable sidecar metadata describing a certificate,
/// keystore, or provisioning profile stored in a [CertVault].
///
/// Never store passphrases, private keys, or API tokens in [extra].
final class CertMetadata {
  /// Creates a [CertMetadata] record.
  CertMetadata({
    required this.id,
    required this.platform,
    required this.kind,
    required this.identifier,
    required this.displayName,
    this.serialNumber,
    this.sha256Fingerprint,
    DateTime? expiresAt,
    this.teamId,
    Map<String, String> extra = const {},
  }) : expiresAt = expiresAt?.toUtc(),
       extra = Map.unmodifiable(extra) {
    if (id.trim().isEmpty) {
      throw ArgumentError.value(id, 'id', 'must not be empty');
    }
    if (identifier.trim().isEmpty) {
      throw ArgumentError.value(identifier, 'identifier', 'must not be empty');
    }
  }

  /// Parses [CertMetadata] from a decoded JSON object.
  ///
  /// Throws [FormatException] when any required field is missing or has an
  /// invalid type or enum value.
  factory CertMetadata.fromJson(Map<String, Object?> json) {
    final id = _requireNonEmptyString(json, 'id');
    final platformName = _requireNonEmptyString(json, 'platform');
    final platform = VaultPlatform.values.cast<VaultPlatform?>().firstWhere(
      (value) => value?.name == platformName,
      orElse: () => null,
    );
    if (platform == null) {
      throw FormatException('unknown vault platform `$platformName`');
    }

    final kindName = _requireNonEmptyString(json, 'kind');
    final kind = VaultEntryKind.values.cast<VaultEntryKind?>().firstWhere(
      (value) => value?.name == kindName,
      orElse: () => null,
    );
    if (kind == null) {
      throw FormatException('unknown vault entry kind `$kindName`');
    }

    final identifier = _requireNonEmptyString(json, 'identifier');
    final rawDisplayName = json['displayName'];
    if (rawDisplayName is! String) {
      throw const FormatException(
        'metadata field `displayName` must be a String',
      );
    }

    final serialNumber = _optionalString(json, 'serialNumber');
    final sha256Fingerprint = _optionalString(json, 'sha256Fingerprint');
    final teamId = _optionalString(json, 'teamId');

    DateTime? expiresAt;
    final rawExpiresAt = json['expiresAt'];
    if (rawExpiresAt != null) {
      if (rawExpiresAt is! String || rawExpiresAt.trim().isEmpty) {
        throw const FormatException(
          'metadata field `expiresAt` must be an ISO-8601 String or null',
        );
      }
      try {
        expiresAt = DateTime.parse(rawExpiresAt).toUtc();
      } on FormatException {
        throw FormatException(
          'metadata field `expiresAt` is not valid ISO-8601: `$rawExpiresAt`',
        );
      }
    }

    final extra = <String, String>{};
    final rawExtra = json['extra'];
    if (rawExtra != null) {
      if (rawExtra is! Map<Object?, Object?>) {
        throw const FormatException(
          'metadata field `extra` must be a JSON object of string values',
        );
      }
      for (final MapEntry(:key, :value) in rawExtra.entries) {
        if (key is! String || value is! String) {
          throw const FormatException(
            'metadata field `extra` entries must have String keys and values',
          );
        }
        extra[key] = value;
      }
    }

    return CertMetadata(
      id: id,
      platform: platform,
      kind: kind,
      identifier: identifier,
      displayName: rawDisplayName,
      serialNumber: serialNumber,
      sha256Fingerprint: sha256Fingerprint,
      expiresAt: expiresAt,
      teamId: teamId,
      extra: extra,
    );
  }

  /// Unique identifier (for example ASC certificate/profile ID or alias).
  final String id;

  /// Target platform (`apple`, `android`, or `windows`).
  final VaultPlatform platform;

  /// Entry artifact kind.
  final VaultEntryKind kind;

  /// Application or package identifier (bundle ID, Android package name, or
  /// Windows app ID).
  final String identifier;

  /// Human-readable name displayed in audit reports.
  final String displayName;

  /// Optional certificate serial number.
  final String? serialNumber;

  /// Optional SHA-256 hex digest of the raw artifact bytes.
  final String? sha256Fingerprint;

  /// Optional UTC expiration timestamp.
  final DateTime? expiresAt;

  /// Optional Apple Team ID or publisher organization ID.
  final String? teamId;

  /// Additional non-sensitive key/value attributes.
  final Map<String, String> extra;

  /// Serializes this metadata into a JSON-compatible map.
  Map<String, Object?> toJson() => {
    'id': id,
    'platform': platform.name,
    'kind': kind.name,
    'identifier': identifier,
    'displayName': displayName,
    if (serialNumber != null) 'serialNumber': serialNumber,
    if (sha256Fingerprint != null) 'sha256Fingerprint': sha256Fingerprint,
    if (expiresAt != null) 'expiresAt': expiresAt!.toUtc().toIso8601String(),
    if (teamId != null) 'teamId': teamId,
    if (extra.isNotEmpty) 'extra': Map<String, String>.of(extra),
  };

  /// Returns a copy of this metadata with selected fields updated.
  CertMetadata copyWith({
    String? id,
    VaultPlatform? platform,
    VaultEntryKind? kind,
    String? identifier,
    String? displayName,
    String? serialNumber,
    String? sha256Fingerprint,
    DateTime? expiresAt,
    String? teamId,
    Map<String, String>? extra,
  }) => CertMetadata(
    id: id ?? this.id,
    platform: platform ?? this.platform,
    kind: kind ?? this.kind,
    identifier: identifier ?? this.identifier,
    displayName: displayName ?? this.displayName,
    serialNumber: serialNumber ?? this.serialNumber,
    sha256Fingerprint: sha256Fingerprint ?? this.sha256Fingerprint,
    expiresAt: expiresAt ?? this.expiresAt,
    teamId: teamId ?? this.teamId,
    extra: extra ?? this.extra,
  );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! CertMetadata ||
        other.id != id ||
        other.platform != platform ||
        other.kind != kind ||
        other.identifier != identifier ||
        other.displayName != displayName ||
        other.serialNumber != serialNumber ||
        other.sha256Fingerprint != sha256Fingerprint ||
        other.expiresAt != expiresAt ||
        other.teamId != teamId ||
        other.extra.length != extra.length) {
      return false;
    }
    for (final MapEntry(:key, :value) in extra.entries) {
      if (other.extra[key] != value) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    id,
    platform,
    kind,
    identifier,
    displayName,
    serialNumber,
    sha256Fingerprint,
    expiresAt,
    teamId,
    Object.hashAllUnordered([
      for (final MapEntry(:key, :value) in extra.entries)
        Object.hash(key, value),
    ]),
  );

  @override
  String toString() =>
      'CertMetadata(id: $id, platform: ${platform.name}, kind: ${kind.name}, '
      'identifier: $identifier)';
}

String _requireNonEmptyString(Map<String, Object?> json, String field) {
  final value = json[field];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('metadata field `$field` must be a non-empty String');
  }
  return value;
}

String? _optionalString(Map<String, Object?> json, String field) {
  final value = json[field];
  if (value == null) {
    return null;
  }
  if (value is! String) {
    throw FormatException('metadata field `$field` must be a String or null');
  }
  return value;
}
