/// `ExportOptions.plist` generation.
library;

import 'package:xtask/xtask.dart';

import '../apple_config.dart';
import '../common/errors.dart';
import '../common/xml.dart';

/// Generates an Xcode 15.4+ `ExportOptions.plist` XML document with strict XML
/// entity escaping.
///
/// Emits `<key>destination</key><string>export</string>`, omits manual-only
/// keys (`provisioningProfiles`, `signingCertificate`) when [signingStyle] is
/// `'automatic'`, and fails pre-flight with [ExitCode.invalidFile] when
/// [signingStyle] is `'manual'` and [provisioningProfiles] is empty.
String buildExportOptionsPlist({
  required AppleExportMethod method,
  required String teamId,
  Map<String, String> provisioningProfiles = const {},
  String signingStyle = 'manual',
  String? signingCertificate,
  bool stripSwiftSymbols = true,
  bool uploadSymbols = true,
  bool manageAppVersionAndBuildNumber = false,
}) {
  final trimmedTeamId = teamId.trim();
  if (trimmedTeamId.isEmpty) {
    throw ArgumentError.value(teamId, 'teamId', 'must not be empty');
  }
  final trimmedStyle = signingStyle.trim();
  if (trimmedStyle.isEmpty) {
    throw ArgumentError.value(
      signingStyle,
      'signingStyle',
      'must not be empty',
    );
  }
  final lowerStyle = trimmedStyle.toLowerCase();
  final isAutomatic = lowerStyle == 'automatic';
  if (lowerStyle == 'manual' && provisioningProfiles.isEmpty) {
    throw const ShipException(
      'ExportOptions.plist with manual signingStyle requires at least one '
      'provisioningProfiles entry',
      exitCode: ExitCode.invalidFile,
    );
  }

  final escapedMethod = escapeXmlStrict(method.plistValue, fieldName: 'method');
  final escapedStyle = escapeXmlStrict(trimmedStyle, fieldName: 'signingStyle');
  final escapedTeamId = escapeXmlStrict(trimmedTeamId, fieldName: 'teamId');

  final buf = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln(
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
      '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    )
    ..writeln('<plist version="1.0">')
    ..writeln('<dict>')
    ..writeln('  <key>destination</key>')
    ..writeln('  <string>export</string>')
    ..writeln('  <key>manageAppVersionAndBuildNumber</key>')
    ..writeln('  ${manageAppVersionAndBuildNumber ? '<true/>' : '<false/>'}')
    ..writeln('  <key>method</key>')
    ..writeln('  <string>$escapedMethod</string>');

  if (!isAutomatic) {
    if (provisioningProfiles.isNotEmpty) {
      final sortedKeys = provisioningProfiles.keys.toList()..sort();
      buf
        ..writeln('  <key>provisioningProfiles</key>')
        ..writeln('  <dict>');
      for (final bundleId in sortedKeys) {
        final profileValue = provisioningProfiles[bundleId]!;
        final escapedBundle = escapeXmlStrict(
          bundleId,
          fieldName: 'provisioningProfiles key',
        );
        final escapedProfile = escapeXmlStrict(
          profileValue,
          fieldName: 'provisioningProfiles[$bundleId]',
        );
        buf
          ..writeln('    <key>$escapedBundle</key>')
          ..writeln('    <string>$escapedProfile</string>');
      }
      buf.writeln('  </dict>');
    }

    if (signingCertificate != null && signingCertificate.trim().isNotEmpty) {
      final escapedCert = escapeXmlStrict(
        signingCertificate.trim(),
        fieldName: 'signingCertificate',
      );
      buf
        ..writeln('  <key>signingCertificate</key>')
        ..writeln('  <string>$escapedCert</string>');
    }
  }

  buf
    ..writeln('  <key>signingStyle</key>')
    ..writeln('  <string>$escapedStyle</string>')
    ..writeln('  <key>stripSwiftSymbols</key>')
    ..writeln('  ${stripSwiftSymbols ? '<true/>' : '<false/>'}')
    ..writeln('  <key>teamID</key>')
    ..writeln('  <string>$escapedTeamId</string>')
    ..writeln('  <key>uploadSymbols</key>')
    ..writeln('  ${uploadSymbols ? '<true/>' : '<false/>'}')
    ..writeln('</dict>')
    ..writeln('</plist>');

  return buf.toString();
}
