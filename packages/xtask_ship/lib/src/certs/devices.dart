/// `appleDevicesRegister` and the devices file.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../apple_provisioning.dart';
import '../asc_auth.dart';
import '../asc_connection.dart';
import '../common/errors.dart';
import '../platform.dart';
import '../ship_verb.dart';
import 'shared.dart';

final _appleUdidPattern = RegExp(
  '^(?:[0-9A-Fa-f]{40}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|'
  r'[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12})$',
);

/// A parsed Apple test device entry from a Fastlane-compatible TSV/CSV file or
/// programmatic list.
final class AppleDeviceEntry {
  /// Creates an [AppleDeviceEntry].
  const AppleDeviceEntry({
    required this.udid,
    required this.name,
    this.platform = AppleDevicePlatform.ios,
  });

  /// Unique device identifier (UDID).
  final String udid;

  /// Human-readable device name.
  final String name;

  /// Target Apple device platform (`IOS` or `MAC_OS`).
  final AppleDevicePlatform platform;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is AppleDeviceEntry &&
          other.udid == udid &&
          other.name == name &&
          other.platform == platform);

  @override
  int get hashCode => Object.hash(udid, name, platform);

  @override
  String toString() =>
      'AppleDeviceEntry(udid: $udid, name: $name, '
      'platform: ${platform.apiValue})';
}

/// Configuration for [registerAppleDevices] and the [appleDevicesRegister]
/// verb.
final class AppleDevicesRegisterConfig {
  /// Creates an [AppleDevicesRegisterConfig].
  const AppleDevicesRegisterConfig({
    required this.ascApiKey,
    this.devicesFile,
    this.devices = const [],
    this.defaultPlatform = AppleDevicePlatform.ios,
  });

  /// App Store Connect API credentials.
  final AscApiKey ascApiKey;

  /// Optional path (relative to [VerbContext.root]) to a Fastlane-compatible
  /// TSV (`Device ID\tDevice Name`) or CSV (`udid,name`) devices file.
  final String? devicesFile;

  /// Optional programmatic list of devices to register (combined with
  /// [devicesFile] when both are supplied).
  final List<AppleDeviceEntry> devices;

  /// Default platform when a row does not specify an explicit platform column.
  final AppleDevicePlatform defaultPlatform;
}

/// `do:` verb wrapping [registerAppleDevices].
Verb appleDevicesRegister(
  AppleDevicesRegisterConfig config, {
  AscConnection connection = const AscConnection(),
  ShipHost? host,
}) => shipVerb(
  'appleDevicesRegister',
  maxArguments: 1,
  (context) => registerAppleDevices(
    context,
    config,
    connection: connection,
    host: host,
  ),
);

/// Parses a Fastlane-compatible devices file in either tab-separated
/// (`Device ID\tDevice Name[\tDevice Platform]`) or comma-separated
/// (`udid,name[,platform]`) format.
///
/// Blank lines, `#` comments, UTF-8 BOMs, and header rows (`Device ID` /
/// `udid` + `Device Name` / `name`) are skipped automatically. Throws
/// [FormatException] with the 1-based line number on malformed entries.
List<AppleDeviceEntry> parseDevicesFile(
  String content, {
  AppleDevicePlatform defaultPlatform = AppleDevicePlatform.ios,
}) {
  final stripped = content.startsWith('\uFEFF')
      ? content.substring(1)
      : content;
  final lines = stripped.split(RegExp(r'\r\n|\r|\n'));
  final entries = <AppleDeviceEntry>[];

  for (var i = 0; i < lines.length; i++) {
    final lineNumber = i + 1;
    final rawLine = lines[i];
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) {
      continue;
    }

    final columns = rawLine.contains('\t')
        ? rawLine.split('\t').map((cell) => cell.trim()).toList()
        : _parseCsvLine(rawLine, lineNumber: lineNumber);

    if (columns.length < 2) {
      throw FormatException(
        'devices file line $lineNumber must contain at least 2 columns '
        '(UDID and name)',
      );
    }

    final col0 = columns[0].trim();
    final col1 = columns[1].trim();
    if (_isDevicesHeader(col0, col1)) {
      continue;
    }

    if (col0.isEmpty) {
      throw FormatException('devices file line $lineNumber has empty UDID');
    }
    if (!_appleUdidPattern.hasMatch(col0)) {
      throw FormatException(
        'devices file line $lineNumber has invalid Apple UDID `$col0` '
        '(expected 40-char hex, 8-16 hex, or 36-char UUID)',
      );
    }
    if (col1.isEmpty) {
      throw FormatException(
        'devices file line $lineNumber has empty device name',
      );
    }

    var platform = defaultPlatform;
    if (columns.length >= 3 && columns[2].trim().isNotEmpty) {
      platform = _parseDevicePlatform(columns[2].trim(), lineNumber);
    }

    entries.add(AppleDeviceEntry(udid: col0, name: col1, platform: platform));
  }
  return entries;
}

/// Idempotently registers Apple test devices in App Store Connect, skipping
/// UDIDs that are already registered, and returns those it registered.
///
/// Throws a [ShipException] otherwise, with [ExitCode.continuationFailed] when
/// some devices were registered before the failure.
Future<List<AscDevice>> registerAppleDevices(
  VerbContext context,
  AppleDevicesRegisterConfig config, {
  AscConnection connection = const AscConnection(),
  ShipHost? host,
}) async {
  if (context.isInterrupted) {
    throw const ShipException(
      'device registration interrupted before starting',
    );
  }

  final effectiveHost = host ?? ShipHost.current();
  final registered = <AscDevice>[];
  // Said after the client is closed, and in words of its own.
  var interrupted = false;
  int failureCode(int otherwise) =>
      registered.isEmpty ? otherwise : ExitCode.continuationFailed;

  try {
    if (context.args.length > 1) {
      throw ShipException(
        'appleDevicesRegister accepts at most one devicesFile CLI argument, '
        'got ${context.args.length}',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (context.args.isNotEmpty && config.devicesFile != null) {
      throw const ShipException(
        'appleDevicesRegister received a CLI devicesFile argument alongside '
        '`config.devicesFile`; pass only one',
        exitCode: ExitCode.invalidFile,
      );
    }

    final entries = <AppleDeviceEntry>[...config.devices];
    final filePath =
        config.devicesFile ??
        (context.args.length == 1 ? context.args.first : null);

    if (filePath != null) {
      final file = _resolveSafeInputFile(context, filePath);
      if (!file.existsSync()) {
        throw ShipException(
          'devices file `$filePath` does not exist',
          exitCode: ExitCode.invalidFile,
        );
      }
      final parsed = parseDevicesFile(
        file.readAsStringSync(),
        defaultPlatform: config.defaultPlatform,
      );
      entries.addAll(parsed);
    } else if (entries.isEmpty) {
      throw const ShipException(
        'no devices or devicesFile provided to appleDevicesRegister',
        exitCode: ExitCode.invalidFile,
      );
    }

    if (entries.isEmpty) {
      context.log('devices file contains 0 devices; nothing to register');
      return registered;
    }

    // Validate all entries (both file and programmatic config.devices) upfront
    // before resolving credentials or making any HTTP call.
    for (final entry in entries) {
      final trimmedName = entry.name.trim();
      final trimmedUdid = entry.udid.trim();
      if (trimmedName.isEmpty) {
        throw ArgumentError.value(
          entry.name,
          'name',
          'device name must not be empty',
        );
      }
      if (!_appleUdidPattern.hasMatch(trimmedUdid)) {
        throw ShipException(
          'invalid Apple device UDID `${entry.udid}` for `$trimmedName` '
          '(expected 40-char hex, 8-16 hex, or 36-char UUID)',
          exitCode: ExitCode.invalidFile,
        );
      }
    }

    await withAscClient<void>(
      context,
      config.ascApiKey,
      (ascClient) async {
        final provisioning = AppleProvisioningClient(ascClient);

        final existing = await provisioning.listDevices(context);
        final existingByUdid = <String, AscDevice>{
          for (final device in existing)
            device.udid.trim().toLowerCase(): device,
        };
        final knownUdids = <String>{...existingByUdid.keys};

        var skippedCount = 0;
        for (final entry in entries) {
          if (context.isInterrupted) {
            interrupted = true;
            return;
          }
          final normalizedUdid = entry.udid.trim().toLowerCase();
          if (knownUdids.contains(normalizedUdid)) {
            skippedCount++;
            final existingDevice = existingByUdid[normalizedUdid];
            if (existingDevice != null && !existingDevice.isEnabled) {
              context.log(
                'warning: device `${entry.name}` (${entry.udid}) is already '
                'registered in App Store Connect as `${existingDevice.name}` '
                'with status `${existingDevice.status}` and will not be '
                'included in provisioning profiles until re-enabled',
              );
            } else {
              context.log(
                'skipping already-registered device `${entry.name}` '
                '(${entry.udid})',
              );
            }
            continue;
          }

          final created = await provisioning.registerDevice(
            context,
            name: entry.name,
            udid: entry.udid,
            platform: entry.platform,
          );
          knownUdids.add(normalizedUdid);
          registered.add(created);
          context.log(
            'registered device `${created.name}` (${created.udid}, '
            '${created.rawPlatform})',
          );
        }

        context.log(
          'Apple devices summary: ${registered.length} registered, '
          '$skippedCount already present (${entries.length} total)',
        );
      },
      host: effectiveHost,
      transport: connection.transport,
      signer: connection.jwtSigner,
      baseUri: connection.baseUri,
      now: connection.now,
      sleep: connection.sleep,
    );
  } on ShipException catch (error) {
    throw ShipException(
      'appleDevicesRegister error: ${error.message}',
      exitCode: error.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : failureCode(error.exitCode),
      cause: error,
    );
    // Convert programmatic invalid-argument failures (e.g. empty device name
    // or bad field values) into ExitCode.invalidFile.
    // ignore: avoid_catching_errors
  } on ArgumentError catch (error) {
    throw ShipException(
      'appleDevicesRegister invalid argument: ${error.message}',
      exitCode: failureCode(ExitCode.invalidFile),
      cause: error,
    );
  } on FormatException catch (error) {
    throw ShipException(
      'appleDevicesRegister invalid devices file: ${error.message}',
      exitCode: ExitCode.invalidFile,
      cause: error,
    );
  } on FileSystemException catch (error) {
    throw ShipException(
      'appleDevicesRegister cannot read devices file: '
      '${error.osError?.message ?? error.message}',
      exitCode: ExitCode.invalidFile,
      cause: error,
    );
  }

  if (interrupted) {
    throw ShipException(
      'device registration interrupted after registering '
      '${registered.length} device(s)',
      exitCode: failureCode(ExitCode.taskFailed),
    );
  }
  return registered;
}

File _resolveSafeInputFile(VerbContext context, String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('\x00') ||
      trimmed.contains('\r') ||
      trimmed.contains('\n')) {
    throw const ShipException(
      'devicesFile path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  final rootNorm = p.normalize(p.absolute(context.root));
  final tempNorm = p.normalize(p.absolute(Directory.systemTemp.path));
  final resolved = p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(rootNorm, trimmed));
  if (!isSameOrWithin(rootNorm, resolved) &&
      !isSameOrWithin(tempNorm, resolved)) {
    throw ShipException(
      'refusing devicesFile `$rawPath` outside repository root and temp '
      'directory',
      exitCode: ExitCode.invalidFile,
    );
  }
  return File(resolved);
}

bool _isDevicesHeader(String col0, String col1) {
  final c0 = col0.toLowerCase();
  final c1 = col1.toLowerCase();
  return (c0 == 'device id' || c0 == 'udid' || c0 == 'id') &&
      (c1 == 'device name' || c1 == 'name');
}

AppleDevicePlatform _parseDevicePlatform(String raw, int lineNumber) {
  final normalized = raw.trim().toUpperCase().replaceAll('-', '_');
  return switch (normalized) {
    'IOS' => AppleDevicePlatform.ios,
    'MACOS' || 'MAC_OS' || 'MAC' => AppleDevicePlatform.macOs,
    _ => throw FormatException(
      'devices file line $lineNumber has unknown platform `$raw` '
      '(expected `ios` or `macos`)',
    ),
  };
}

List<String> _parseCsvLine(String line, {required int lineNumber}) {
  final fields = <String>[];
  final current = StringBuffer();
  var inQuotes = false;
  var closedQuote = false;

  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (inQuotes) {
      if (ch == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          current.write('"');
          i++;
        } else {
          inQuotes = false;
          closedQuote = true;
        }
      } else {
        current.write(ch);
      }
    } else if (closedQuote) {
      if (ch == ',') {
        fields.add(current.toString().trim());
        current.clear();
        closedQuote = false;
      } else if (ch == ' ' || ch == '\t') {
        // Optional whitespace after closing quote before comma or end of line.
      } else {
        throw FormatException(
          'devices file line $lineNumber has unexpected trailing characters '
          'after closing CSV quote',
        );
      }
    } else if (ch == '"') {
      if (current.toString().trim().isNotEmpty) {
        throw FormatException(
          'devices file line $lineNumber has unexpected quote inside unquoted '
          'CSV field',
        );
      }
      current.clear();
      inQuotes = true;
    } else if (ch == ',') {
      fields.add(current.toString().trim());
      current.clear();
    } else {
      current.write(ch);
    }
  }

  if (inQuotes) {
    throw FormatException(
      'devices file line $lineNumber has unterminated quoted CSV field',
    );
  }
  fields.add(current.toString().trim());
  return fields;
}
