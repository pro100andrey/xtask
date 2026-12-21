/// App Store Connect Provisioning API v1 client (certificates, bundle IDs,
/// devices, provisioning profiles) and OpenSSL CSR / PKCS#12 helpers routed
/// exclusively through [VerbContext].
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'asc_auth.dart';
import 'http_transport.dart';
import 'platform.dart';
import 'secret.dart';

/// App Store Connect signing certificate types.
enum AppleCertificateType {
  /// Legacy iOS App Store & Ad Hoc distribution certificate.
  iosDistribution('IOS_DISTRIBUTION'),

  /// Legacy iOS development certificate.
  iosDevelopment('IOS_DEVELOPMENT'),

  /// Unified Apple Distribution certificate (iOS, macOS, tvOS, visionOS).
  distribution('DISTRIBUTION'),

  /// Unified Apple Development certificate.
  development('DEVELOPMENT'),

  /// macOS Developer ID Application certificate (direct distribution /
  /// notarization outside the Mac App Store).
  developerIdApplication('DEVELOPER_ID_APPLICATION'),

  /// macOS Developer ID Application certificate of the G2 sub-CA.
  developerIdApplicationG2('DEVELOPER_ID_APPLICATION_G2'),

  /// macOS Developer ID Kernel Extension certificate.
  developerIdKext('DEVELOPER_ID_KEXT'),

  /// macOS Developer ID Kernel Extension certificate of the G2 sub-CA.
  developerIdKextG2('DEVELOPER_ID_KEXT_G2'),

  /// Mac App Store distribution certificate.
  macAppDistribution('MAC_APP_DISTRIBUTION'),

  /// Mac App Store `.pkg` installer distribution certificate.
  macInstallerDistribution('MAC_INSTALLER_DISTRIBUTION'),

  /// Legacy Mac App Development certificate.
  macAppDevelopment('MAC_APP_DEVELOPMENT'),

  /// Apple Wallet Pass Type ID certificate.
  passTypeId('PASS_TYPE_ID'),

  /// Apple Wallet Pass Type ID with NFC certificate.
  passTypeIdWithNfc('PASS_TYPE_ID_WITH_NFC'),

  /// Apple Pay Payment Processing certificate.
  applePay('APPLE_PAY'),

  /// Apple Pay Merchant Identity certificate.
  applePayMerchantIdentity('APPLE_PAY_MERCHANT_IDENTITY'),

  /// Apple Pay Payment Service Provider (PSP) Identity certificate.
  applePayPspIdentity('APPLE_PAY_PSP_IDENTITY'),

  /// Apple Pay RSA Payment Processing certificate.
  applePayRsa('APPLE_PAY_RSA'),

  /// Apple Identity Access certificate.
  identityAccess('IDENTITY_ACCESS');

  const AppleCertificateType(this.apiValue);

  /// Exact App Store Connect REST API enum value.
  final String apiValue;

  /// Parses [value] into an [AppleCertificateType], or returns `null` if
  /// unrecognized.
  static AppleCertificateType? tryFromApiValue(String value) {
    for (final candidate in values) {
      if (candidate.apiValue == value) {
        return candidate;
      }
    }
    return null;
  }

  /// Parses [value] into an [AppleCertificateType], throwing
  /// [FormatException] when unrecognized.
  static AppleCertificateType fromApiValue(String value) =>
      tryFromApiValue(value) ??
      (throw FormatException('unknown Apple certificate type `$value`'));
}

/// App Store Connect provisioning profile types.
enum AppleProfileType {
  /// iOS App Store / TestFlight distribution profile.
  iosAppStore('IOS_APP_STORE'),

  /// iOS Ad Hoc distribution profile (requires registered devices).
  iosAppAdhoc('IOS_APP_ADHOC'),

  /// iOS Development profile (requires registered devices).
  iosAppDevelopment('IOS_APP_DEVELOPMENT'),

  /// iOS Enterprise In-House distribution profile.
  iosAppInhouse('IOS_APP_INHOUSE'),

  /// tvOS Development profile (requires registered devices).
  tvosAppDevelopment('TVOS_APP_DEVELOPMENT'),

  /// tvOS App Store distribution profile.
  tvosAppStore('TVOS_APP_STORE'),

  /// tvOS Ad Hoc distribution profile (requires registered devices).
  tvosAppAdhoc('TVOS_APP_ADHOC'),

  /// tvOS Enterprise In-House distribution profile.
  tvosAppInhouse('TVOS_APP_INHOUSE'),

  /// Mac App Store distribution profile.
  macAppStore('MAC_APP_STORE'),

  /// macOS Developer ID direct-distribution profile.
  macAppDirect('MAC_APP_DIRECT'),

  /// macOS Development profile (requires registered devices).
  macAppDevelopment('MAC_APP_DEVELOPMENT'),

  /// Mac Catalyst Development profile (requires registered devices).
  macCatalystAppDevelopment('MAC_CATALYST_APP_DEVELOPMENT'),

  /// Mac Catalyst App Store distribution profile.
  macCatalystAppStore('MAC_CATALYST_APP_STORE'),

  /// Mac Catalyst Developer ID direct-distribution profile.
  macCatalystAppDirect('MAC_CATALYST_APP_DIRECT');

  const AppleProfileType(this.apiValue);

  /// Exact App Store Connect REST API enum value.
  final String apiValue;

  /// Whether profiles of this type belong to macOS (`.provisionprofile`) rather
  /// than iOS/tvOS (`.mobileprovision`).
  bool get isMacOs =>
      this == macAppStore ||
      this == macAppDirect ||
      this == macAppDevelopment ||
      this == macCatalystAppDevelopment ||
      this == macCatalystAppStore ||
      this == macCatalystAppDirect;

  /// Whether profiles of this type include registered device IDs.
  bool get requiresDevices =>
      this == iosAppAdhoc ||
      this == iosAppDevelopment ||
      this == tvosAppDevelopment ||
      this == tvosAppAdhoc ||
      this == macAppDevelopment ||
      this == macCatalystAppDevelopment;

  /// Platform of devices associated with this profile type.
  AppleDevicePlatform get devicePlatform =>
      isMacOs ? AppleDevicePlatform.macOs : AppleDevicePlatform.ios;

  /// File extension used on disk (`provisionprofile` on macOS,
  /// `mobileprovision` on iOS).
  String get fileExtension => isMacOs ? 'provisionprofile' : 'mobileprovision';

  /// Parses [value] into an [AppleProfileType], or returns `null` if
  /// unrecognized.
  static AppleProfileType? tryFromApiValue(String value) {
    for (final candidate in values) {
      if (candidate.apiValue == value) {
        return candidate;
      }
    }
    return null;
  }

  /// Parses [value] into an [AppleProfileType], throwing
  /// [FormatException] when unrecognized.
  static AppleProfileType fromApiValue(String value) =>
      tryFromApiValue(value) ??
      (throw FormatException('unknown Apple profile type `$value`'));
}

/// Target device platform for App Store Connect device registration.
enum AppleDevicePlatform {
  /// iOS / iPadOS / tvOS / watchOS devices.
  ios('IOS'),

  /// macOS devices.
  macOs('MAC_OS');

  const AppleDevicePlatform(this.apiValue);

  /// Exact App Store Connect REST API enum value.
  final String apiValue;

  /// Parses [value] into an [AppleDevicePlatform], or returns `null` if
  /// unrecognized.
  static AppleDevicePlatform? tryFromApiValue(String value) {
    for (final candidate in values) {
      if (candidate.apiValue == value) {
        return candidate;
      }
    }
    return null;
  }

  /// Parses [value] into an [AppleDevicePlatform], throwing
  /// [FormatException] when unrecognized.
  static AppleDevicePlatform fromApiValue(String value) =>
      tryFromApiValue(value) ??
      (throw FormatException('unknown Apple device platform `$value`'));
}

/// An App Store Connect signing certificate resource.
final class AscCertificate {
  /// Creates an [AscCertificate].
  ///
  /// When [certificateType] is `null` (for an unrecognized future App Store
  /// Connect certificate type), [rawCertificateType] must be non-empty.
  AscCertificate({
    required this.id,
    required this.name,
    required this.certificateType,
    required this.serialNumber,
    String? rawCertificateType,
    DateTime? expirationDate,
    this.certificateContentBase64,
  }) : rawCertificateType =
           rawCertificateType ?? certificateType?.apiValue ?? '',
       expirationDate = expirationDate?.toUtc() {
    if (this.rawCertificateType.trim().isEmpty) {
      throw ArgumentError.value(
        rawCertificateType,
        'rawCertificateType',
        'must be non-empty when certificateType is null',
      );
    }
  }

  /// Parses an [AscCertificate] from an App Store Connect JSON:API resource
  /// object.
  factory AscCertificate.fromApiJson(Map<String, Object?> resource) {
    final id = _requireString(resource, 'id', context: 'certificate');
    final attrs = _requireAttributes(resource, context: 'certificate `$id`');
    final rawType = _requireString(
      attrs,
      'certificateType',
      context: 'certificate `$id`',
    );
    final name =
        _optionalString(attrs, 'name') ??
        _optionalString(attrs, 'displayName') ??
        id;
    final serialNumber = _optionalString(attrs, 'serialNumber') ?? '';
    final expirationDate = _optionalUtcDate(
      attrs,
      'expirationDate',
      context: 'certificate `$id`',
    );
    final content = _optionalString(attrs, 'certificateContent');
    return AscCertificate(
      id: id,
      name: name,
      certificateType: AppleCertificateType.tryFromApiValue(rawType),
      rawCertificateType: rawType,
      serialNumber: serialNumber,
      expirationDate: expirationDate,
      certificateContentBase64: content,
    );
  }

  /// App Store Connect resource ID.
  final String id;

  /// Certificate display name.
  final String name;

  /// Known signing certificate type, or `null` if App Store Connect returned an
  /// unrecognized future value (preserved verbatim in [rawCertificateType]).
  final AppleCertificateType? certificateType;

  /// Raw App Store Connect `certificateType` API string.
  final String rawCertificateType;

  /// Hex certificate serial number.
  final String serialNumber;

  /// UTC expiration date, if present.
  final DateTime? expirationDate;

  /// Base64-encoded DER certificate payload, if present.
  final String? certificateContentBase64;

  /// Decodes [certificateContentBase64] into raw DER certificate bytes, or
  /// returns `null` when absent.
  Uint8List? get certificateBytes {
    final raw = certificateContentBase64;
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }
    final cleaned = raw.replaceAll(RegExp(r'\s+'), '');
    try {
      return Uint8List.fromList(base64.decode(base64.normalize(cleaned)));
    } on FormatException {
      throw ShipException(
        'certificate `$id` contains invalid base64 certificateContent',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  @override
  String toString() =>
      'AscCertificate(id: $id, type: $rawCertificateType, '
      'serialNumber: $serialNumber)';
}

/// An App Store Connect registered Bundle ID resource.
final class AscBundleId {
  /// Creates an [AscBundleId].
  const AscBundleId({
    required this.id,
    required this.identifier,
    required this.name,
    required this.platform,
  });

  /// Parses an [AscBundleId] from an App Store Connect JSON:API resource
  /// object.
  factory AscBundleId.fromApiJson(Map<String, Object?> resource) {
    final id = _requireString(resource, 'id', context: 'bundleId');
    final attrs = _requireAttributes(resource, context: 'bundleId `$id`');
    return AscBundleId(
      id: id,
      identifier: _requireString(
        attrs,
        'identifier',
        context: 'bundleId `$id`',
      ),
      name: _optionalString(attrs, 'name') ?? id,
      platform: _optionalString(attrs, 'platform') ?? 'UNIVERSAL',
    );
  }

  /// App Store Connect resource ID.
  final String id;

  /// Reverse-DNS bundle identifier (for example `com.example.app`).
  final String identifier;

  /// Human-readable bundle ID name.
  final String name;

  /// Bundle ID platform (`IOS`, `MAC_OS`, or `UNIVERSAL`).
  final String platform;

  @override
  String toString() =>
      'AscBundleId(id: $id, identifier: $identifier, platform: $platform)';
}

/// An App Store Connect registered test device resource.
final class AscDevice {
  /// Creates an [AscDevice].
  ///
  /// When [platform] is `null` (for an unrecognized future App Store Connect
  /// device platform), [rawPlatform] must be non-empty.
  const AscDevice({
    required this.id,
    required this.name,
    required this.udid,
    required this.platform,
    required this.status,
    String? rawPlatform,
  }) : assert(
         platform != null || (rawPlatform != null && rawPlatform != ''),
         'rawPlatform must be non-empty when platform is null',
       ),
       _rawPlatform = rawPlatform;

  /// Parses an [AscDevice] from an App Store Connect JSON:API resource object.
  factory AscDevice.fromApiJson(Map<String, Object?> resource) {
    final id = _requireString(resource, 'id', context: 'device');
    final attrs = _requireAttributes(resource, context: 'device `$id`');
    final rawPlatform = _requireString(
      attrs,
      'platform',
      context: 'device `$id`',
    );
    return AscDevice(
      id: id,
      name: _optionalString(attrs, 'name') ?? id,
      udid: _requireString(attrs, 'udid', context: 'device `$id`'),
      platform: AppleDevicePlatform.tryFromApiValue(rawPlatform),
      rawPlatform: rawPlatform,
      status: _optionalString(attrs, 'status') ?? 'ENABLED',
    );
  }

  /// App Store Connect resource ID.
  final String id;

  /// Device display name.
  final String name;

  /// Unique device identifier (UDID).
  final String udid;

  /// Known device platform (`IOS` or `MAC_OS`), or `null` if App Store Connect
  /// returned an unrecognized future value (preserved in [rawPlatform]).
  final AppleDevicePlatform? platform;

  final String? _rawPlatform;

  /// Raw App Store Connect `platform` API string.
  String get rawPlatform => _rawPlatform ?? platform?.apiValue ?? '';

  /// Registration status (`ENABLED` or `DISABLED`).
  final String status;

  /// Whether this device is currently enabled for provisioning profiles.
  bool get isEnabled => status.toUpperCase() == 'ENABLED';

  @override
  String toString() =>
      'AscDevice(id: $id, udid: $udid, platform: $rawPlatform, '
      'status: $status)';
}

/// An App Store Connect provisioning profile resource.
final class AscProfile {
  /// Creates an [AscProfile].
  ///
  /// When [profileType] is `null` (for an unrecognized future App Store Connect
  /// profile type), [rawProfileType] must be non-empty.
  AscProfile({
    required this.id,
    required this.name,
    required this.profileType,
    required this.profileState,
    required this.uuid,
    String? rawProfileType,
    DateTime? expirationDate,
    this.profileContentBase64,
  }) : rawProfileType = rawProfileType ?? profileType?.apiValue ?? '',
       expirationDate = expirationDate?.toUtc() {
    if (this.rawProfileType.trim().isEmpty) {
      throw ArgumentError.value(
        rawProfileType,
        'rawProfileType',
        'must be non-empty when profileType is null',
      );
    }
  }

  /// Parses an [AscProfile] from an App Store Connect JSON:API resource object.
  factory AscProfile.fromApiJson(Map<String, Object?> resource) {
    final id = _requireString(resource, 'id', context: 'profile');
    final attrs = _requireAttributes(resource, context: 'profile `$id`');
    final rawType = _requireString(
      attrs,
      'profileType',
      context: 'profile `$id`',
    );
    return AscProfile(
      id: id,
      name: _optionalString(attrs, 'name') ?? id,
      profileType: AppleProfileType.tryFromApiValue(rawType),
      rawProfileType: rawType,
      profileState: _optionalString(attrs, 'profileState') ?? 'UNKNOWN',
      uuid: _optionalString(attrs, 'uuid') ?? '',
      expirationDate: _optionalUtcDate(
        attrs,
        'expirationDate',
        context: 'profile `$id`',
      ),
      profileContentBase64: _optionalString(attrs, 'profileContent'),
    );
  }

  /// App Store Connect resource ID.
  final String id;

  /// Provisioning profile display name.
  final String name;

  /// Known provisioning profile type, or `null` if App Store Connect returned
  /// an unrecognized future value (preserved verbatim in [rawProfileType]).
  final AppleProfileType? profileType;

  /// Raw App Store Connect `profileType` API string.
  final String rawProfileType;

  /// Provisioning profile state (`ACTIVE`, `INVALID`, etc.).
  final String profileState;

  /// Profile UUID embedded inside the mobileprovision payload.
  final String uuid;

  /// UTC expiration date, if present.
  final DateTime? expirationDate;

  /// Base64-encoded provisioning profile binary content, if present.
  final String? profileContentBase64;

  /// Whether [profileState] is `ACTIVE`.
  bool get isActive => profileState.toUpperCase() == 'ACTIVE';

  /// Decodes [profileContentBase64] into raw profile bytes, or returns `null`
  /// when absent.
  Uint8List? get profileBytes {
    final raw = profileContentBase64;
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }
    final cleaned = raw.replaceAll(RegExp(r'\s+'), '');
    try {
      return Uint8List.fromList(base64.decode(base64.normalize(cleaned)));
    } on FormatException {
      throw ShipException(
        'profile `$id` contains invalid base64 profileContent',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  @override
  String toString() =>
      'AscProfile(id: $id, name: $name, type: $rawProfileType, '
      'state: $profileState)';
}

/// High-level client for the App Store Connect Provisioning REST API v1.
final class AppleProvisioningClient {
  /// Creates an [AppleProvisioningClient] over [client].
  const AppleProvisioningClient(this.client, {this.maxPages = 50});

  /// Underlying authenticated App Store Connect REST client.
  final AscApiClient client;

  /// Safety cap on paginated `links.next` hops per list query.
  final int maxPages;

  /// Lists signing certificates, optionally filtered by [type].
  Future<List<AscCertificate>> listCertificates(
    VerbContext context, {
    AppleCertificateType? type,
  }) => _listResources(
    context,
    path: 'certificates',
    query: {
      'limit': '200',
      if (type != null) 'filter[certificateType]': type.apiValue,
    },
    parse: AscCertificate.fromApiJson,
    label: 'certificates',
  );

  /// Creates a new signing certificate of [type] from a PEM-encoded [csrPem].
  Future<AscCertificate> createCertificate(
    VerbContext context, {
    required AppleCertificateType type,
    required String csrPem,
  }) async {
    final trimmedCsr = csrPem.trim();
    if (trimmedCsr.isEmpty) {
      throw ArgumentError.value(csrPem, 'csrPem', 'must not be empty');
    }
    final response = await client.postJson(context, 'certificates', {
      'data': {
        'type': 'certificates',
        'attributes': {
          'certificateType': type.apiValue,
          'csrContent': trimmedCsr,
        },
      },
    });
    return _parseSingleResource(
      response,
      parse: AscCertificate.fromApiJson,
      label: 'createCertificate',
    );
  }

  /// Revokes and deletes the signing certificate identified by [id].
  Future<void> revokeCertificate(VerbContext context, String id) async {
    final safeId = validateResourceId(id, 'certificate id');
    try {
      await client.delete(context, 'certificates/$safeId');
    } on ShipHttpException catch (error) {
      if (error.statusCode == 404) {
        return;
      }
      rethrow;
    }
  }

  /// Lists registered Bundle IDs, optionally filtered by [identifier].
  Future<List<AscBundleId>> listBundleIds(
    VerbContext context, {
    String? identifier,
  }) => _listResources(
    context,
    path: 'bundleIds',
    query: {
      'limit': '200',
      if (identifier != null && identifier.trim().isNotEmpty)
        'filter[identifier]': identifier.trim(),
    },
    parse: AscBundleId.fromApiJson,
    label: 'bundleIds',
  );

  /// Resolves the exact Bundle ID matching [identifier], throwing
  /// [ShipException] if no exact match exists in App Store Connect.
  Future<AscBundleId> requireBundleId(
    VerbContext context,
    String identifier,
  ) async {
    final target = identifier.trim();
    if (target.isEmpty) {
      throw ArgumentError.value(identifier, 'identifier', 'must not be empty');
    }
    final candidates = await listBundleIds(context, identifier: target);
    for (final bundle in candidates) {
      if (bundle.identifier == target) {
        return bundle;
      }
    }
    throw ShipException(
      'App Store Connect bundle ID `$target` was not found — register it in '
      'Apple Developer Portal before syncing profiles',
    );
  }

  /// Lists registered test devices, optionally filtered by [platform].
  Future<List<AscDevice>> listDevices(
    VerbContext context, {
    AppleDevicePlatform? platform,
  }) => _listResources(
    context,
    path: 'devices',
    query: {
      'limit': '200',
      if (platform != null) 'filter[platform]': platform.apiValue,
    },
    parse: AscDevice.fromApiJson,
    label: 'devices',
  );

  /// Registers a new test device with [name], [udid], and [platform].
  Future<AscDevice> registerDevice(
    VerbContext context, {
    required String name,
    required String udid,
    required AppleDevicePlatform platform,
  }) async {
    final cleanName = name.trim();
    final cleanUdid = udid.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'must not be empty');
    }
    if (cleanUdid.isEmpty) {
      throw ArgumentError.value(udid, 'udid', 'must not be empty');
    }
    final response = await client.postJson(context, 'devices', {
      'data': {
        'type': 'devices',
        'attributes': {
          'name': cleanName,
          'udid': cleanUdid,
          'platform': platform.apiValue,
        },
      },
    });
    return _parseSingleResource(
      response,
      parse: AscDevice.fromApiJson,
      label: 'registerDevice',
    );
  }

  /// Lists provisioning profiles, optionally filtered by [name] and/or
  /// [profileType].
  Future<List<AscProfile>> listProfiles(
    VerbContext context, {
    String? name,
    AppleProfileType? profileType,
  }) => _listResources(
    context,
    path: 'profiles',
    query: {
      'limit': '200',
      if (name != null && name.trim().isNotEmpty) 'filter[name]': name.trim(),
      if (profileType != null) 'filter[profileType]': profileType.apiValue,
    },
    parse: AscProfile.fromApiJson,
    label: 'profiles',
  );

  /// Creates a provisioning profile for [bundleIdId] signed with
  /// [certificateIds] and optionally scoped to [deviceIds].
  Future<AscProfile> createProfile(
    VerbContext context, {
    required String name,
    required AppleProfileType profileType,
    required String bundleIdId,
    required List<String> certificateIds,
    List<String> deviceIds = const [],
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'must not be empty');
    }
    final safeBundleId = validateResourceId(bundleIdId, 'bundleIdId');
    if (certificateIds.isEmpty) {
      throw ArgumentError.value(
        certificateIds,
        'certificateIds',
        'must contain at least one certificate ID',
      );
    }
    if (profileType.requiresDevices && deviceIds.isEmpty) {
      throw ShipException(
        'profile type `${profileType.apiValue}` requires at least one '
        'registered device ID',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (!profileType.requiresDevices && deviceIds.isNotEmpty) {
      throw ShipException(
        'profile type `${profileType.apiValue}` must not include device IDs',
        exitCode: ExitCode.invalidFile,
      );
    }
    final safeCertIds = [
      for (final certId in certificateIds)
        validateResourceId(certId, 'certificateId'),
    ];
    final safeDeviceIds = [
      for (final deviceId in deviceIds)
        validateResourceId(deviceId, 'deviceId'),
    ];

    final relationships = <String, Object?>{
      'bundleId': {
        'data': {'type': 'bundleIds', 'id': safeBundleId},
      },
      'certificates': {
        'data': [
          for (final certId in safeCertIds)
            {'type': 'certificates', 'id': certId},
        ],
      },
      if (safeDeviceIds.isNotEmpty)
        'devices': {
          'data': [
            for (final deviceId in safeDeviceIds)
              {'type': 'devices', 'id': deviceId},
          ],
        },
    };

    final response = await client.postJson(context, 'profiles', {
      'data': {
        'type': 'profiles',
        'attributes': {
          'name': cleanName,
          'profileType': profileType.apiValue,
        },
        'relationships': relationships,
      },
    });
    return _parseSingleResource(
      response,
      parse: AscProfile.fromApiJson,
      label: 'createProfile',
    );
  }

  /// Deletes the provisioning profile identified by [id].
  Future<void> deleteProfile(VerbContext context, String id) async {
    final safeId = validateResourceId(id, 'profile id');
    try {
      await client.delete(context, 'profiles/$safeId');
    } on ShipHttpException catch (error) {
      if (error.statusCode == 404) {
        return;
      }
      rethrow;
    }
  }

  Future<List<T>> _listResources<T>(
    VerbContext context, {
    required String path,
    required Map<String, String> query,
    required T Function(Map<String, Object?> resource) parse,
    required String label,
  }) async {
    final rawItems = await client.getPaginated(
      context,
      path,
      query: query,
      maxPages: maxPages,
    );
    final items = <T>[];
    for (final raw in rawItems) {
      try {
        items.add(parse(raw));
      } on FormatException catch (error) {
        throw ShipHttpException(
          'App Store Connect API returned malformed `$label` entry: '
          '${error.message}',
        );
      }
    }
    return items;
  }

  T _parseSingleResource<T>(
    Map<String, Object?> response, {
    required T Function(Map<String, Object?> resource) parse,
    required String label,
  }) {
    final data = response['data'];
    if (data is! Map<String, Object?>) {
      throw ShipHttpException(
        'App Store Connect API `$label` response missing `data` object',
      );
    }
    try {
      return parse(data);
    } on FormatException catch (error) {
      throw ShipHttpException(
        'App Store Connect API `$label` returned malformed resource: '
        '${error.message}',
      );
    }
  }
}

// ---------------------------------------------------------------------------
// OpenSSL Helpers (routed exclusively through VerbContext)
// ---------------------------------------------------------------------------

/// Generates a 2048-bit RSA private key and PKCS#10 Certificate Signing Request
/// (CSR) inside [scratchDir] using `openssl req -new -newkey rsa:2048 -nodes`.
///
/// Locks the temporary private key file to mode `0600` on POSIX hosts before
/// running `openssl`, emits CI log masks for the generated private key, deletes
/// the temporary files on completion, and preserves [ExitCode.missingTool]
/// (`3`) if `openssl` is unavailable.
Future<({String privateKeyPem, String csrPem})> generateRsaCsr(
  VerbContext context,
  Directory scratchDir, {
  required String commonName,
  String? email,
  ShipHost? host,
}) async {
  if (!scratchDir.existsSync()) {
    throw const ShipException(
      'cannot generate RSA CSR: scratch directory does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  final safeCn = _validateOpenSslSubjectField(commonName, 'commonName');
  final safeEmail = email == null || email.trim().isEmpty
      ? null
      : _validateOpenSslSubjectField(email, 'email');
  final subject = safeEmail == null
      ? '/CN=$safeCn'
      : '/CN=$safeCn/emailAddress=$safeEmail';

  final effectiveHost = host ?? ShipHost.current();
  final keyFile = File(p.join(scratchDir.path, 'csr_private.key'));
  final csrFile = File(p.join(scratchDir.path, 'request.csr'));

  try {
    await _prepareSecretOutputFile(context, keyFile, host: effectiveHost);
    if (csrFile.existsSync()) {
      csrFile.deleteSync();
    }
    if (context.isInterrupted) {
      throw const ShipException('interrupted before generating RSA CSR');
    }

    final result = await context.capture(
      [
        'openssl',
        'req',
        '-new',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-keyout',
        keyFile.path,
        '-out',
        csrFile.path,
        '-subj',
        subject,
      ],
      workingDirectory: scratchDir.path,
      env: const {'MSYS_NO_PATHCONV': '1', 'MSYS2_ARG_CONV_EXCL': '*'},
    );
    if (context.isInterrupted) {
      throw const ShipException('interrupted while generating RSA CSR');
    }
    if (result.exitCode != ExitCode.success) {
      final stderr = result.stderr.trim();
      final detail = stderr.isEmpty ? '' : ': $stderr';
      throw ShipException(
        'openssl CSR generation failed (exit ${result.exitCode})$detail',
        exitCode: result.exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }

    if (!keyFile.existsSync() || !csrFile.existsSync()) {
      throw const ShipException(
        'openssl did not produce expected private key and CSR files',
      );
    }
    final privateKeyPem = keyFile.readAsStringSync();
    final csrPem = csrFile.readAsStringSync();
    if (privateKeyPem.trim().isEmpty || csrPem.trim().isEmpty) {
      throw const ShipException(
        'openssl produced an empty private key or CSR',
      );
    }
    emitCiMask(context, privateKeyPem, host: effectiveHost);
    return (privateKeyPem: privateKeyPem, csrPem: csrPem);
  } finally {
    _deleteBestEffort(keyFile);
    _deleteBestEffort(csrFile);
  }
}

/// Bundles a DER-encoded X.509 [certificateDer] and matching [privateKeyPem]
/// into an encrypted PKCS#12 (`.p12`) archive via `openssl pkcs12 -export`.
///
/// Explicitly selects `-certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg
/// sha1` so `.p12` archives generated with OpenSSL 3.x/4.x import cleanly into
/// macOS `security import` while remaining compatible with macOS LibreSSL
/// without requiring `-legacy`.
///
/// Passes [exportPassword] only through the environment variable
/// `XTASK_P12_EXPORT_PASS` (`-passout env:XTASK_P12_EXPORT_PASS`) — never in
/// `argv` — emits [emitCiMask] for both [exportPassword] and [privateKeyPem],
/// secures temporary files with `chmod 0600` on POSIX hosts, deletes temporary
/// files in `finally`, and preserves [ExitCode.missingTool] (`3`) if `openssl`
/// is unavailable.
Future<Uint8List> buildPkcs12(
  VerbContext context,
  Directory scratchDir, {
  required Uint8List certificateDer,
  required String privateKeyPem,
  required String exportPassword,
  String? friendlyName,
  ShipHost? host,
}) async {
  if (!scratchDir.existsSync()) {
    throw const ShipException(
      'cannot build PKCS#12 bundle: scratch directory does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (certificateDer.isEmpty) {
    throw const ShipException(
      'cannot build PKCS#12 bundle: certificate bytes are empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (privateKeyPem.trim().isEmpty) {
    throw const SecretException(
      'cannot build PKCS#12 bundle: private key PEM is empty',
    );
  }
  if (exportPassword.isEmpty) {
    throw const SecretException(
      'cannot build PKCS#12 bundle: export password must not be empty',
    );
  }
  if (friendlyName != null &&
      (friendlyName.contains('\x00') ||
          friendlyName.contains('\r') ||
          friendlyName.contains('\n'))) {
    throw const ShipException(
      'PKCS#12 friendlyName contains control characters',
      exitCode: ExitCode.invalidFile,
    );
  }

  final effectiveHost = host ?? ShipHost.current();
  emitCiMask(context, exportPassword, host: effectiveHost);
  emitCiMask(context, privateKeyPem, host: effectiveHost);

  final certPemFile = File(p.join(scratchDir.path, 'p12_cert.pem'));
  final p12File = File(p.join(scratchDir.path, 'bundle.p12'));
  File? keyFile;

  try {
    keyFile = await materializeSecretFile(
      context,
      InlineSecret(privateKeyPem),
      scratchDir,
      'p12_private.key',
      host: effectiveHost,
    );
    if (FileSystemEntity.isLinkSync(certPemFile.path)) {
      throw const ShipException(
        'refusing to write certificate PEM over symbolic link',
        exitCode: ExitCode.invalidFile,
      );
    }
    certPemFile.writeAsStringSync(
      _certificateToPem(certificateDer),
      flush: true,
    );
    await _prepareSecretOutputFile(context, p12File, host: effectiveHost);

    if (context.isInterrupted) {
      throw const ShipException('interrupted before building PKCS#12 bundle');
    }

    final argv = <String>[
      'openssl',
      'pkcs12',
      '-export',
      '-certpbe',
      'PBE-SHA1-3DES',
      '-keypbe',
      'PBE-SHA1-3DES',
      '-macalg',
      'sha1',
      '-inkey',
      keyFile.path,
      '-in',
      certPemFile.path,
      '-out',
      p12File.path,
      if (friendlyName != null && friendlyName.trim().isNotEmpty) ...[
        '-name',
        friendlyName.trim(),
      ],
      '-passout',
      'env:XTASK_P12_EXPORT_PASS',
    ];
    final result = await context.capture(
      argv,
      workingDirectory: scratchDir.path,
      env: {'XTASK_P12_EXPORT_PASS': exportPassword},
    );
    if (context.isInterrupted) {
      throw const ShipException('interrupted while building PKCS#12 bundle');
    }
    if (result.exitCode != ExitCode.success) {
      final sanitized = redactSecrets(result.stderr.trim(), [
        exportPassword,
        privateKeyPem,
      ]);
      final detail = sanitized.isEmpty ? '' : ': $sanitized';
      throw ShipException(
        'openssl pkcs12 export failed (exit ${result.exitCode})$detail',
        exitCode: result.exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }
    if (!p12File.existsSync()) {
      throw const ShipException(
        'openssl did not produce expected PKCS#12 output file',
      );
    }
    final bytes = p12File.readAsBytesSync();
    if (bytes.isEmpty) {
      throw const ShipException('openssl produced an empty PKCS#12 bundle');
    }
    return bytes;
  } finally {
    if (keyFile != null) {
      _deleteBestEffort(keyFile);
    }
    _deleteBestEffort(certPemFile);
    _deleteBestEffort(p12File);
  }
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

String _validateOpenSslSubjectField(String raw, String name) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('/') ||
      trimmed.contains(r'\') ||
      trimmed.contains('+') ||
      trimmed.contains('=') ||
      trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw ShipException(
      'invalid OpenSSL CSR subject `$name`: must be non-empty and must not '
      r'contain `/`, `\`, `+`, `=`, or control characters',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed;
}

Future<void> _prepareSecretOutputFile(
  VerbContext context,
  File file, {
  required ShipHost host,
}) async {
  if (FileSystemEntity.isLinkSync(file.path)) {
    final baseName = p.basename(file.path);
    throw ShipException(
      'refusing to write secret output over symbolic link `$baseName`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (file.existsSync()) {
    file.deleteSync();
  }
  file.createSync(exclusive: true);
  if (host.isPosix) {
    final code = await context.run(['chmod', '0600', '--', file.path]);
    if (context.isInterrupted) {
      _deleteBestEffort(file);
      throw const ShipException('interrupted while securing temporary file');
    }
    if (code != ExitCode.success) {
      _deleteBestEffort(file);
      throw ShipException(
        '`chmod 0600` failed for temporary secret file (exit $code)',
        exitCode: code == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }
  }
}

String _certificateToPem(Uint8List bytes) {
  // Accept already-PEM-armored certificates without double-wrapping, while
  // standard DER bytes are base64-encoded into RFC 7468 PEM format.
  if (bytes.length >= 27) {
    final prefix = ascii.decode(
      bytes.sublist(0, 27),
      allowInvalid: true,
    );
    if (prefix.startsWith('-----BEGIN CERTIFICATE-----')) {
      return utf8.decode(bytes);
    }
  }
  final b64 = base64.encode(bytes);
  final buf = StringBuffer('-----BEGIN CERTIFICATE-----\n');
  for (var i = 0; i < b64.length; i += 64) {
    final end = i + 64 < b64.length ? i + 64 : b64.length;
    buf.writeln(b64.substring(i, end));
  }
  buf.write('-----END CERTIFICATE-----\n');
  return buf.toString();
}

void _deleteBestEffort(File file) {
  try {
    if (file.existsSync()) {
      file.deleteSync();
    }
  } on FileSystemException {
    // Best-effort cleanup of temporary scratch files.
  }
}

Map<String, Object?> _requireAttributes(
  Map<String, Object?> resource, {
  required String context,
}) {
  final attrs = resource['attributes'];
  if (attrs is! Map<String, Object?>) {
    throw FormatException('$context missing `attributes` object');
  }
  return attrs;
}

String _requireString(
  Map<String, Object?> map,
  String key, {
  required String context,
}) {
  final value = map[key];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('$context missing non-empty `$key` string');
  }
  return value;
}

String? _optionalString(Map<String, Object?> map, String key) {
  final value = map[key];
  return value is String ? value : null;
}

DateTime? _optionalUtcDate(
  Map<String, Object?> map,
  String key, {
  required String context,
}) {
  final value = map[key];
  if (value == null) {
    return null;
  }
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('$context field `$key` must be an ISO-8601 string');
  }
  try {
    return DateTime.parse(value).toUtc();
  } on FormatException {
    throw FormatException('$context field `$key` has invalid date `$value`');
  }
}
