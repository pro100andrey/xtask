/// The `AppxManifest.xml` of an MSIX package: generation from [MsixConfig],
/// the capability tables behind it, and reading its `Identity` back.
library;

import 'dart:collection';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/xml.dart';
import '../version.dart';
import '../windows_config.dart';

final _fourPartVersionPattern = RegExp(
  r'^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$',
);

final _architecturePattern = RegExp(
  r'^(x64|x86|arm|arm64|neutral)$',
  caseSensitive: false,
);

final _windowsDrivePrefix = RegExp('^[A-Za-z]:');

final _xmlCommentPattern = RegExp('<!--.*?-->', dotAll: true);

final _xmlAttributePattern = RegExp(
  r'''([A-Za-z_][A-Za-z0-9_.:-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
);

final _xmlEntityPattern = RegExp(
  '&(?:#x([0-9A-Fa-f]+)|#([0-9]+)|([A-Za-z]+));',
);

const _restrictedCapabilities = <String>{
  'allowElevation',
  'appCaptureServices',
  'appDiagnostics',
  'broadFileSystemAccess',
  'confirmAppClose',
  'customInstallActions',
  'expandedResources',
  'extendedBackgroundTaskTime',
  'extendedExecutionUnconstrained',
  'inputForegroundObservation',
  'inputInjectionBrokered',
  'localSystemServices',
  'modifiableApp',
  'packageManagement',
  'packageQuery',
  'packagedServices',
  'runFullTrust',
  'unvirtualizedResources',
};

const _uapCapabilities = <String>{
  'appointments',
  'blockedChatMessages',
  'chat',
  'contacts',
  'documentsLibrary',
  'enterpriseAuthentication',
  'musicLibrary',
  'objects3D',
  'phoneCall',
  'picturesLibrary',
  'removableStorage',
  'sharedUserCertificates',
  'userAccountInformation',
  'videosLibrary',
  'voipCall',
};

// Capabilities whose element lives in a versioned uap namespace instead of
// `uap:` or `DeviceCapability`. Source: learn.microsoft.com "App capability
// declarations": graphicsCapture is defined in `uap6:Capability`;
// graphicsCaptureWithoutBorder and graphicsCaptureProgrammatic in
// `uap11:Capability`.
const _versionedUapCapabilities = <String, String>{
  'graphicsCapture': 'uap6',
  'graphicsCaptureProgrammatic': 'uap11',
  'graphicsCaptureWithoutBorder': 'uap11',
};

const _versionedUapNamespaces = <String, String>{
  'uap6': 'http://schemas.microsoft.com/appx/manifest/uap/windows10/6',
  'uap11': 'http://schemas.microsoft.com/appx/manifest/uap/windows10/11',
};

const _deviceCapabilities = <String>{
  'activity',
  'bluetooth',
  'gazeInput',
  'humanPresence',
  'humaninterfacedevice',
  'location',
  'lowLevel',
  'microphone',
  'optical',
  'pointOfService',
  'proximity',
  'radios',
  'serialcommunication',
  'usb',
  'webcam',
  'wiFiControl',
};

/// Generates a Windows 10/11 `AppxManifest.xml` document from [config] and
/// [version] with strict XML escaping.
///
/// Uses [AppVersion.msixStoreVersion] (`Major.Minor.Patch.0`) when
/// [MsixConfig.forMicrosoftStore] is `true`, and
/// [AppVersion.msixSideloadVersion] (`Major.Minor.Patch.Build`) when `false`.
String generateAppxManifestXml(MsixConfig config, AppVersion version) {
  _validateMsixConfig(config);

  final String msixVersion;
  try {
    msixVersion = config.forMicrosoftStore
        ? version.msixStoreVersion
        : version.msixSideloadVersion;
  } on FormatException catch (error) {
    throw ShipException(
      'cannot format MSIX version from `$version`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }

  final normalizedArch = config.architecture.trim().toLowerCase();
  final executable = validateAndNormalizeMsixRelativePath(
    config.executable,
    fieldName: 'MsixConfig.executable',
  );
  final logo = (config.logoPath?.trim().isNotEmpty ?? false)
      ? validateAndNormalizeMsixRelativePath(
          config.logoPath!,
          fieldName: 'MsixConfig.logoPath',
        )
      : r'Assets\StoreLogo.png';
  final description = (config.description?.trim().isNotEmpty ?? false)
      ? config.description!.trim()
      : config.displayName.trim();

  final escapedIdentityName = escapeXmlStrict(
    config.identityName.trim(),
    fieldName: 'MsixConfig.identityName',
  );
  final escapedPublisher = escapeXmlStrict(
    config.publisher.trim(),
    fieldName: 'MsixConfig.publisher',
  );
  final escapedVersion = escapeXmlStrict(msixVersion, fieldName: 'version');
  final escapedArch = escapeXmlStrict(
    normalizedArch,
    fieldName: 'MsixConfig.architecture',
  );
  final escapedDisplayName = escapeXmlStrict(
    config.displayName.trim(),
    fieldName: 'MsixConfig.displayName',
  );
  final escapedPublisherDisplayName = escapeXmlStrict(
    config.publisherDisplayName.trim(),
    fieldName: 'MsixConfig.publisherDisplayName',
  );
  final escapedLogo = escapeXmlStrict(logo, fieldName: 'MsixConfig.logoPath');
  final escapedMinOs = escapeXmlStrict(
    config.minOsVersion.trim(),
    fieldName: 'MsixConfig.minOsVersion',
  );
  final escapedMaxOs = escapeXmlStrict(
    config.maxOsVersionTested.trim(),
    fieldName: 'MsixConfig.maxOsVersionTested',
  );
  final escapedExecutable = escapeXmlStrict(
    executable,
    fieldName: 'MsixConfig.executable',
  );
  final escapedDescription = escapeXmlStrict(
    description,
    fieldName: 'MsixConfig.description',
  );

  // Resolve, deduplicate, and sort capabilities in
  // AppxManifestSchema.xsd CT_Capabilities sequence order:
  // tier 0: <Capability>
  // tier 1: <uap:Capability>
  // tier 2: <rescap:Capability>
  // tier 3: <DeviceCapability>
  final resolvedCapabilities =
      <({int tier, int index, String element, String? namespace})>[];
  final seenCapabilities = <String>{};
  for (var i = 0; i < config.capabilities.length; i++) {
    final cap = config.capabilities[i].trim();
    if (cap.isEmpty) {
      continue;
    }
    final resolved = _resolveCapabilityXml(cap);
    if (seenCapabilities.add(resolved.element)) {
      resolvedCapabilities.add((
        tier: resolved.tier,
        index: i,
        element: resolved.element,
        namespace: resolved.namespace,
      ));
    }
  }
  resolvedCapabilities.sort((a, b) {
    final tierCmp = a.tier.compareTo(b.tier);
    return tierCmp != 0 ? tierCmp : a.index.compareTo(b.index);
  });

  final extraNamespaces =
      <String>{
        for (final cap in resolvedCapabilities) ?cap.namespace,
      }.toList()..sort(
        (a, b) => int.parse(a.substring(3)).compareTo(
          int.parse(b.substring(3)),
        ),
      );
  final extraXmlns = [
    for (final prefix in extraNamespaces)
      ' xmlns:$prefix="${_versionedUapNamespaces[prefix]}"',
  ].join();
  final ignorable = ['uap', 'rescap', ...extraNamespaces].join(' ');

  final buf = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="utf-8"?>')
    ..writeln(
      '<Package'
      ' xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"'
      ' xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"'
      ' xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"'
      '$extraXmlns'
      ' IgnorableNamespaces="$ignorable">',
    )
    ..writeln(
      '  <Identity'
      ' Name="$escapedIdentityName"'
      ' Publisher="$escapedPublisher"'
      ' Version="$escapedVersion"'
      ' ProcessorArchitecture="$escapedArch" />',
    )
    ..writeln('  <Properties>')
    ..writeln('    <DisplayName>$escapedDisplayName</DisplayName>')
    ..writeln(
      '    <PublisherDisplayName>'
      '$escapedPublisherDisplayName'
      '</PublisherDisplayName>',
    )
    ..writeln('    <Logo>$escapedLogo</Logo>')
    ..writeln('  </Properties>')
    ..writeln('  <Dependencies>')
    ..writeln(
      '    <TargetDeviceFamily'
      ' Name="Windows.Desktop"'
      ' MinVersion="$escapedMinOs"'
      ' MaxVersionTested="$escapedMaxOs" />',
    )
    ..writeln('  </Dependencies>')
    ..writeln('  <Resources>')
    ..writeln('    <Resource Language="en-us" />')
    ..writeln('  </Resources>')
    ..writeln('  <Applications>')
    ..writeln(
      '    <Application'
      ' Id="App"'
      ' Executable="$escapedExecutable"'
      ' EntryPoint="Windows.FullTrustApplication">',
    )
    ..writeln(
      '      <uap:VisualElements'
      ' DisplayName="$escapedDisplayName"'
      ' Description="$escapedDescription"'
      ' BackgroundColor="transparent"'
      ' Square150x150Logo="$escapedLogo"'
      ' Square44x44Logo="$escapedLogo" />',
    )
    ..writeln('    </Application>')
    ..writeln('  </Applications>');

  if (resolvedCapabilities.isNotEmpty) {
    buf.writeln('  <Capabilities>');
    for (final cap in resolvedCapabilities) {
      buf.writeln('    ${cap.element}');
    }
    buf.writeln('  </Capabilities>');
  }

  buf.writeln('</Package>');
  return buf.toString();
}

void _validateMsixConfig(MsixConfig config) {
  if (config.identityName.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.identityName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (config.publisher.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.publisher must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (config.displayName.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.displayName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (config.publisherDisplayName.trim().isEmpty) {
    throw const ShipException(
      'MsixConfig.publisherDisplayName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  validateAndNormalizeMsixRelativePath(
    config.executable,
    fieldName: 'MsixConfig.executable',
  );
  if (config.logoPath case final rawLogo? when rawLogo.trim().isNotEmpty) {
    validateAndNormalizeMsixRelativePath(
      rawLogo,
      fieldName: 'MsixConfig.logoPath',
    );
  }
  if (!_architecturePattern.hasMatch(config.architecture.trim())) {
    throw ShipException(
      'invalid MsixConfig.architecture `${config.architecture}` '
      '(expected x64, x86, arm, arm64, or neutral)',
      exitCode: ExitCode.invalidFile,
    );
  }
  parseFourPartMsixVersion(
    config.minOsVersion.trim(),
    'MsixConfig.minOsVersion',
  );
  parseFourPartMsixVersion(
    config.maxOsVersionTested.trim(),
    'MsixConfig.maxOsVersionTested',
  );
}

String validateAndNormalizeMsixRelativePath(
  String rawPath, {
  required String fieldName,
}) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) {
    throw ShipException(
      '$fieldName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw ShipException(
      '$fieldName must not contain control characters',
      exitCode: ExitCode.invalidFile,
    );
  }
  final posix = trimmed.replaceAll(r'\', '/');
  if (posix.startsWith('/') ||
      _windowsDrivePrefix.hasMatch(posix) ||
      posix.endsWith('/')) {
    throw ShipException(
      '$fieldName must be a safe relative file path, got `$rawPath`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final segments = posix.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ShipException(
        '$fieldName must not contain empty, `.`, or `..` segments: `$rawPath`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  return segments.join(r'\');
}

({int tier, String element, String? namespace}) _resolveCapabilityXml(
  String raw,
) {
  if (raw.startsWith('rescap:')) {
    final name = raw.substring('rescap:'.length).trim();
    if (name.isEmpty) {
      throw ShipException(
        'invalid MSIX capability `$raw`: name after `rescap:` must not be '
        'empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final escaped = escapeXmlStrict(name, fieldName: 'MsixConfig.capabilities');
    return (
      tier: 2,
      element: '<rescap:Capability Name="$escaped" />',
      namespace: null,
    );
  }
  if (raw.startsWith('uap:')) {
    final name = raw.substring('uap:'.length).trim();
    if (name.isEmpty) {
      throw ShipException(
        'invalid MSIX capability `$raw`: name after `uap:` must not be empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final escaped = escapeXmlStrict(name, fieldName: 'MsixConfig.capabilities');
    return (
      tier: 1,
      element: '<uap:Capability Name="$escaped" />',
      namespace: null,
    );
  }
  if (raw.startsWith('device:')) {
    final name = raw.substring('device:'.length).trim();
    if (name.isEmpty) {
      throw ShipException(
        'invalid MSIX capability `$raw`: name after `device:` must not be '
        'empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    final escaped = escapeXmlStrict(name, fieldName: 'MsixConfig.capabilities');
    return (
      tier: 3,
      element: '<DeviceCapability Name="$escaped" />',
      namespace: null,
    );
  }
  final escaped = escapeXmlStrict(raw, fieldName: 'MsixConfig.capabilities');
  if (_restrictedCapabilities.contains(raw)) {
    return (
      tier: 2,
      element: '<rescap:Capability Name="$escaped" />',
      namespace: null,
    );
  }
  if (_versionedUapCapabilities[raw] case final prefix?) {
    return (
      tier: 1,
      element: '<$prefix:Capability Name="$escaped" />',
      namespace: prefix,
    );
  }
  if (_uapCapabilities.contains(raw)) {
    return (
      tier: 1,
      element: '<uap:Capability Name="$escaped" />',
      namespace: null,
    );
  }
  if (_deviceCapabilities.contains(raw)) {
    return (
      tier: 3,
      element: '<DeviceCapability Name="$escaped" />',
      namespace: null,
    );
  }
  return (tier: 0, element: '<Capability Name="$escaped" />', namespace: null);
}

/// The attributes, unescaped, of the `Identity` element of an
/// `AppxManifest.xml` or `AppxBundleManifest.xml`, or `null` when [xml] has
/// none outside its comments.
///
/// The element may carry a namespace prefix. With [ignoreCase] it and its
/// attributes are found in any letter case.
Map<String, String>? readMsixIdentity(String xml, {bool ignoreCase = false}) {
  // Quoted values are consumed whole: a `>` inside one does not end the tag.
  final match = RegExp(
    r'''<(?:[A-Za-z_][A-Za-z0-9_.-]*:)?Identity(?=\s|/?>)((?:"[^"]*"|'[^']*'|[^>"'])*)/?>''',
    caseSensitive: !ignoreCase,
  ).firstMatch(xml.replaceAll(_xmlCommentPattern, ''));
  if (match == null) {
    return null;
  }
  final attrs = ignoreCase
      ? LinkedHashMap<String, String>(
          equals: (a, b) => a.toLowerCase() == b.toLowerCase(),
          hashCode: (key) => key.toLowerCase().hashCode,
        )
      : <String, String>{};
  for (final m in _xmlAttributePattern.allMatches(match.group(1)!)) {
    attrs[m.group(1)!] = _unescapeXml(m.group(2) ?? m.group(3) ?? '');
  }
  return attrs;
}

(int, int, int, int) parseFourPartMsixVersion(String version, String source) {
  final match = _fourPartVersionPattern.firstMatch(version);
  if (match == null) {
    throw ShipException(
      'invalid 4-part MSIX version `$version` in `$source` '
      '(expected Major.Minor.Patch.Revision)',
      exitCode: ExitCode.invalidFile,
    );
  }
  final parts = <int>[];
  for (var i = 1; i <= 4; i++) {
    final value = int.tryParse(match.group(i)!, radix: 10);
    if (value == null || value < 0 || value > msixMaxComponent) {
      throw ShipException(
        'MSIX version component out of 0..$msixMaxComponent range in '
        '`$version` ($source)',
        exitCode: ExitCode.invalidFile,
      );
    }
    parts.add(value);
  }
  return (parts[0], parts[1], parts[2], parts[3]);
}

String _unescapeXml(String input) => input.replaceAllMapped(_xmlEntityPattern, (
  match,
) {
  if (match.group(1) case final hex?) {
    final code = int.tryParse(hex, radix: 16);
    if (code != null && code >= 0 && code <= 0x10FFFF) {
      return String.fromCharCode(code);
    }
  } else if (match.group(2) case final dec?) {
    final code = int.tryParse(dec, radix: 10);
    if (code != null && code >= 0 && code <= 0x10FFFF) {
      return String.fromCharCode(code);
    }
  } else if (match.group(3) case final name?) {
    return switch (name) {
      'amp' => '&',
      'lt' => '<',
      'gt' => '>',
      'quot' => '"',
      'apos' => "'",
      _ => match.group(0)!,
    };
  }
  return match.group(0)!;
});
