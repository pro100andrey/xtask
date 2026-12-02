/// Windows SDK tool discovery and Authenticode code signing (`signtool.exe`,
/// ephemeral `CurrentUser\My` certificate store import/cleanup, Azure Trusted
/// Signing, store thumbprint, and custom commands).
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'platform.dart';
import 'secret.dart';
import 'windows_config.dart';

/// Default Windows Kits root directory searched when a SDK tool is not on
/// `PATH`.
const defaultWindowsKitsRoot = r'C:\Program Files (x86)\Windows Kits';

final _dottedVersionPattern = RegExp(r'^[0-9]+(?:\.[0-9]+)*$');
final _sha1ThumbprintPattern = RegExp(r'^[0-9A-Fa-f]{40}$');
final _digestAlgorithmPattern = RegExp(r'^[A-Za-z0-9-]+$');
final _storeNamePattern = RegExp(r'^[A-Za-z0-9_.-]+$');

const _psImportPfxScript =
    r"$ErrorActionPreference = 'Stop'; "
    r'$pfxPath = $env:XTASK_WIN_PFX_PATH; '
    r'$pwd = $env:XTASK_WIN_PFX_PASSWORD; '
    r"$ns = 'System.Security.Cryptography.X509Certificates'; "
    r'$flagsType = [type]"$ns.X509KeyStorageFlags"; '
    r'$flags = $flagsType::UserKeySet -bor $flagsType::PersistKeySet; '
    r'$cert = New-Object -TypeName "$ns.X509Certificate2" '
    r'-ArgumentList @($pfxPath, $pwd, $flags); '
    r'$store = New-Object -TypeName "$ns.X509Store" '
    "-ArgumentList @('My', 'CurrentUser'); "
    r'$store.Open(([type]"$ns.OpenFlags")::ReadWrite); '
    r'try { $store.Add($cert) } finally { $store.Close() }; '
    r'Write-Output $cert.Thumbprint';

const _psRemoveCertScript =
    r"$ErrorActionPreference = 'Stop'; "
    r'$thumb = $env:XTASK_WIN_CERT_THUMBPRINT; '
    r'$certPath = "Cert:\CurrentUser\My\$thumb"; '
    r'if (Test-Path -LiteralPath $certPath) { '
    r'Remove-Item -LiteralPath $certPath -DeleteKey -Force }';

/// Active Windows signing session created by [withWindowsSigning].
///
/// Holds resolved tool paths and scratch references valid for the lifetime of
/// the enclosing [withWindowsSigning] callback.
final class WindowsSigningSession {
  const WindowsSigningSession._(
    this._pfxPassword, {
    required this.signer,
    this.signtoolPath,
    this.thumbprint,
    this.metadataPath,
    this.pfxPath,
  });

  /// Signer strategy active in this session.
  final WindowsSigner signer;

  /// Resolved path to `signtool.exe`, or `null` for [CustomSignCommand].
  final String? signtoolPath;

  /// Active 40-character uppercase SHA-1 thumbprint when signing via the
  /// Windows certificate store ([PfxSigner] with `ephemeralCertStore: true` or
  /// [StoreThumbprintSigner]).
  final String? thumbprint;

  /// Path to the scratch `metadata.json` file for [AzureTrustedSigner].
  final String? metadataPath;

  /// Path to the materialized `.pfx` file for [PfxSigner].
  final String? pfxPath;

  final String? _pfxPassword;

  /// Never exposes any secret material.
  @override
  String toString() =>
      'WindowsSigningSession(signer: $signer, '
      'signtoolPath: ${signtoolPath ?? '<none>'}, '
      'thumbprint: ${thumbprint ?? '<none>'})';
}

/// Locates a Windows SDK executable such as `signtool.exe` or `MakeAppx.exe`.
///
/// Checks [VerbContext.which] first; when not found on `PATH`, scans
/// `<kitsRoot>/10/bin/<version>/<architecture>/<toolName>` (defaulting
/// [kitsRoot] to `ProgramFiles(x86)\Windows Kits` or [defaultWindowsKitsRoot])
/// and returns the match from the highest dotted numeric SDK version.
String? locateWindowsSdkTool(
  VerbContext context,
  String toolName, {
  ShipHost? host,
  Directory? kitsRoot,
  String architecture = 'x64',
}) {
  _validateFlatName(toolName, 'toolName');
  _validateFlatName(architecture, 'architecture');

  final effectiveHost = host ?? ShipHost.current();
  final onPath = context.which(toolName);
  if (onPath != null && onPath.isNotEmpty) {
    return onPath;
  }
  if (toolName.toLowerCase().endsWith('.exe')) {
    final bare = toolName.substring(0, toolName.length - 4);
    if (bare.isNotEmpty) {
      final bareOnPath = context.which(bare);
      if (bareOnPath != null && bareOnPath.isNotEmpty) {
        return bareOnPath;
      }
    }
  }

  final effectiveKitsRoot =
      kitsRoot ?? _defaultKitsDirectory(context, effectiveHost);
  final binDir = Directory(p.join(effectiveKitsRoot.path, '10', 'bin'));
  if (!binDir.existsSync()) {
    return null;
  }

  final List<FileSystemEntity> entries;
  try {
    entries = binDir.listSync(followLinks: false);
  } on FileSystemException {
    return null;
  }

  final versionDirs = <({List<int> version, Directory dir})>[];
  for (final entity in entries) {
    if (entity is! Directory) {
      continue;
    }
    final base = p.basename(entity.path);
    final parsed = _parseDottedVersion(base);
    if (parsed != null) {
      versionDirs.add((version: parsed, dir: entity));
    }
  }

  versionDirs.sort((a, b) => _compareVersionLists(b.version, a.version));
  for (final entry in versionDirs) {
    final candidate = p.join(entry.dir.path, architecture, toolName);
    if (FileSystemEntity.isFileSync(candidate)) {
      return candidate;
    }
  }
  return null;
}

/// Sets up a Windows Authenticode signing environment for [signer], runs
/// [body] with the active [WindowsSigningSession], and guarantees cleanup of
/// scratch artifacts and any ephemerally imported `CurrentUser\My` certificate.
///
/// Refuses non-Windows hosts with [ShipException] ([ExitCode.taskFailed]).
/// Missing `signtool.exe` (or PowerShell when importing an ephemeral PFX)
/// throws [ShipException] with [ExitCode.missingTool].
Future<T> withWindowsSigning<T>(
  VerbContext context,
  WindowsSigner signer,
  Future<T> Function(WindowsSigningSession session) body, {
  ShipHost? host,
  Directory? kitsRoot,
}) => Future<T>.sync(() {
  final effectiveHost = host ?? ShipHost.current();
  _requireWindowsHost(effectiveHost, operation: 'Windows code signing');

  if (context.isInterrupted) {
    throw const ShipException('Windows code signing cancelled (interrupted)');
  }

  switch (signer) {
    case CustomSignCommand():
      return body(WindowsSigningSession._(null, signer: signer));

    case StoreThumbprintSigner(
      :final thumbprint,
      :final storeName,
      :final timestampUrl,
      :final digestAlgorithm,
    ):
      final normalizedThumb = _validateThumbprint(thumbprint);
      _validateDigestAlgorithm(digestAlgorithm);
      _validateTimestampUrl(timestampUrl);
      if (storeName != null) {
        _validateStoreName(storeName);
      }
      final signtoolPath = _requireSigntool(
        context,
        host: effectiveHost,
        kitsRoot: kitsRoot,
      );
      return body(
        WindowsSigningSession._(
          null,
          signer: signer,
          signtoolPath: signtoolPath,
          thumbprint: normalizedThumb,
        ),
      );

    case AzureTrustedSigner(
      :final endpoint,
      :final codeSigningAccountName,
      :final certificateProfileName,
      :final dlibPath,
      :final timestampUrl,
      :final digestAlgorithm,
    ):
      _validateAzureTrustedSigner(
        endpoint: endpoint,
        accountName: codeSigningAccountName,
        profileName: certificateProfileName,
        dlibPath: dlibPath,
        timestampUrl: timestampUrl,
        digestAlgorithm: digestAlgorithm,
      );
      final signtoolPath = _requireSigntool(
        context,
        host: effectiveHost,
        kitsRoot: kitsRoot,
      );
      return context.withScratchDir((scratchDir) {
        final metadataFile = File(p.join(scratchDir.path, 'metadata.json'));
        final payload = const JsonEncoder.withIndent('  ').convert({
          'Endpoint': endpoint.trim(),
          'CodeSigningAccountName': codeSigningAccountName.trim(),
          'CertificateProfileName': certificateProfileName.trim(),
        });
        metadataFile.writeAsStringSync('$payload\n', flush: true);
        return body(
          WindowsSigningSession._(
            null,
            signer: signer,
            signtoolPath: signtoolPath,
            metadataPath: metadataFile.path,
          ),
        );
      }, prefix: 'xtask_win_sign_');

    case PfxSigner(
      :final pfx,
      :final password,
      :final timestampUrl,
      :final ephemeralCertStore,
      :final digestAlgorithm,
    ):
      _validateDigestAlgorithm(digestAlgorithm);
      _validateTimestampUrl(timestampUrl);
      final signtoolPath = _requireSigntool(
        context,
        host: effectiveHost,
        kitsRoot: kitsRoot,
      );

      final String? powershellPath;
      if (ephemeralCertStore) {
        powershellPath = _requirePowerShell(context);
      } else {
        powershellPath = null;
      }

      return context.withScratchDir((scratchDir) async {
        final resolvedPassword = await resolveSecretString(
          context,
          password,
          host: effectiveHost,
        );
        emitCiMask(context, resolvedPassword, host: effectiveHost);

        final pfxFile = await materializeSecretFile(
          context,
          pfx,
          scratchDir,
          'signing.pfx',
          host: effectiveHost,
        );

        if (!ephemeralCertStore) {
          return body(
            WindowsSigningSession._(
              resolvedPassword,
              signer: signer,
              signtoolPath: signtoolPath,
              pfxPath: pfxFile.path,
            ),
          );
        }

        final shellPath = powershellPath!;
        final importedThumbprint = await _importEphemeralPfx(
          context,
          powershellPath: shellPath,
          pfxPath: pfxFile.path,
          password: resolvedPassword,
        );

        try {
          return await body(
            WindowsSigningSession._(
              null,
              signer: signer,
              signtoolPath: signtoolPath,
              thumbprint: importedThumbprint,
              pfxPath: pfxFile.path,
            ),
          );
        } finally {
          await _removeEphemeralCert(
            context,
            powershellPath: shellPath,
            thumbprint: importedThumbprint,
          );
        }
      }, prefix: 'xtask_win_sign_');
  }
});

/// Signs [filePath] using an active [session] or a standalone [signer].
///
/// Exactly one of [session] or [signer] must be supplied. When [signer] is
/// provided directly, wraps the operation in [withWindowsSigning].
Future<void> signWindowsBinary(
  VerbContext context,
  String filePath, {
  WindowsSigningSession? session,
  WindowsSigner? signer,
  ShipHost? host,
  Directory? kitsRoot,
}) async {
  if ((session == null) == (signer == null)) {
    throw ArgumentError('provide exactly one of `session` or `signer`');
  }
  final effectiveHost = host ?? ShipHost.current();
  _requireWindowsHost(effectiveHost, operation: 'Windows binary signing');

  if (signer != null) {
    await withWindowsSigning(
      context,
      signer,
      (activeSession) => signWindowsBinary(
        context,
        filePath,
        session: activeSession,
        host: effectiveHost,
        kitsRoot: kitsRoot,
      ),
      host: effectiveHost,
      kitsRoot: kitsRoot,
    );
    return;
  }

  final active = session!;
  final resolvedPath = _resolvePath(context.root, filePath);
  if (!File(resolvedPath).existsSync()) {
    throw ShipException(
      'file to sign does not exist: `$filePath`',
      exitCode: ExitCode.invalidFile,
    );
  }

  if (context.isInterrupted) {
    throw const ShipException('Windows binary signing cancelled (interrupted)');
  }

  final List<String> argv;
  String? secretToSanitize;

  switch (active.signer) {
    case CustomSignCommand(:final buildArgv):
      argv = buildArgv(resolvedPath);
      if (argv.isEmpty || argv.first.trim().isEmpty) {
        throw const ShipException(
          'CustomSignCommand returned an empty command vector',
          exitCode: ExitCode.invalidFile,
        );
      }

    case StoreThumbprintSigner(
      :final storeName,
      :final timestampUrl,
      :final digestAlgorithm,
    ):
      final signtool = active.signtoolPath!;
      final thumbprint = active.thumbprint!;
      argv = <String>[
        signtool,
        'sign',
        '/sha1',
        thumbprint,
        if (storeName != null) ...['/s', storeName.trim()],
        '/fd',
        digestAlgorithm.trim(),
        '/tr',
        timestampUrl.trim(),
        '/td',
        digestAlgorithm.trim(),
        resolvedPath,
      ];

    case AzureTrustedSigner(
      :final dlibPath,
      :final timestampUrl,
      :final digestAlgorithm,
    ):
      final signtool = active.signtoolPath!;
      final metadataPath = active.metadataPath!;
      argv = <String>[
        signtool,
        'sign',
        '/v',
        '/fd',
        digestAlgorithm.trim(),
        '/tr',
        timestampUrl.trim(),
        '/td',
        digestAlgorithm.trim(),
        '/dlib',
        dlibPath.trim(),
        '/dmdf',
        metadataPath,
        resolvedPath,
      ];

    case PfxSigner(
      :final timestampUrl,
      :final ephemeralCertStore,
      :final digestAlgorithm,
    ):
      final signtool = active.signtoolPath!;
      if (ephemeralCertStore) {
        argv = <String>[
          signtool,
          'sign',
          '/sha1',
          active.thumbprint!,
          '/fd',
          digestAlgorithm.trim(),
          '/tr',
          timestampUrl.trim(),
          '/td',
          digestAlgorithm.trim(),
          resolvedPath,
        ];
      } else {
        final password = active._pfxPassword!;
        secretToSanitize = password;
        argv = <String>[
          signtool,
          'sign',
          '/f',
          active.pfxPath!,
          '/p',
          password,
          '/fd',
          digestAlgorithm.trim(),
          '/tr',
          timestampUrl.trim(),
          '/td',
          digestAlgorithm.trim(),
          resolvedPath,
        ];
      }
  }

  final result = await context.capture(argv, workingDirectory: context.root);
  if (context.isInterrupted) {
    throw const ShipException('Windows binary signing cancelled (interrupted)');
  }
  if (result.exitCode != ExitCode.success) {
    final detail = _sanitizeSecret(
      _firstNonEmpty(result.stderr, result.stdout),
      secretToSanitize,
    );
    throw ShipException(
      'failed to sign `$filePath` (exit ${result.exitCode})'
      '${detail.isEmpty ? '' : ': $detail'}',
      exitCode: result.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
    );
  }
}

/// Verifies the Authenticode signature on [filePath] using
/// `signtool verify /pa /v`.
///
/// Refuses non-Windows hosts with [ShipException] ([ExitCode.taskFailed]) and
/// missing `signtool.exe` with [ExitCode.missingTool].
Future<void> verifyWindowsSignature(
  VerbContext context,
  String filePath, {
  ShipHost? host,
  Directory? kitsRoot,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  _requireWindowsHost(
    effectiveHost,
    operation: 'Windows signature verification',
  );

  final resolvedPath = _resolvePath(context.root, filePath);
  if (!File(resolvedPath).existsSync()) {
    throw ShipException(
      'file to verify does not exist: `$filePath`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final signtoolPath = _requireSigntool(
    context,
    host: effectiveHost,
    kitsRoot: kitsRoot,
  );

  if (context.isInterrupted) {
    throw const ShipException(
      'Windows signature verification cancelled (interrupted)',
    );
  }

  final result = await context.capture([
    signtoolPath,
    'verify',
    '/pa',
    '/v',
    resolvedPath,
  ], workingDirectory: context.root);

  if (context.isInterrupted) {
    throw const ShipException(
      'Windows signature verification cancelled (interrupted)',
    );
  }
  if (result.exitCode != ExitCode.success) {
    final detail = _firstNonEmpty(result.stderr, result.stdout);
    throw ShipException(
      'Authenticode signature verification failed for `$filePath` '
      '(exit ${result.exitCode})${detail.isEmpty ? '' : ': $detail'}',
      exitCode: result.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
    );
  }
}

Future<String> _importEphemeralPfx(
  VerbContext context, {
  required String powershellPath,
  required String pfxPath,
  required String password,
}) async {
  final result = await context.capture(
    [
      powershellPath,
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      _psImportPfxScript,
    ],
    workingDirectory: context.root,
    env: {'XTASK_WIN_PFX_PATH': pfxPath, 'XTASK_WIN_PFX_PASSWORD': password},
  );
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted while importing ephemeral PFX certificate',
    );
  }
  if (result.exitCode != ExitCode.success) {
    final detail = _sanitizeSecret(
      _firstNonEmpty(result.stderr, result.stdout),
      password,
    );
    throw ShipException(
      r'failed to import ephemeral PFX certificate into CurrentUser\My '
      '(exit ${result.exitCode})${detail.isEmpty ? '' : ': $detail'}',
      exitCode: result.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
    );
  }
  final lines = const LineSplitter()
      .convert(result.stdout)
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  for (final line in lines.reversed) {
    if (_sha1ThumbprintPattern.hasMatch(line)) {
      return line.toUpperCase();
    }
  }
  throw const ShipException(
    'PowerShell PFX import succeeded but returned no valid 40-character SHA-1 '
    'thumbprint',
  );
}

Future<void> _removeEphemeralCert(
  VerbContext context, {
  required String powershellPath,
  required String thumbprint,
}) async {
  try {
    final result = await context.capture(
      [
        powershellPath,
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        _psRemoveCertScript,
      ],
      workingDirectory: context.root,
      env: {'XTASK_WIN_CERT_THUMBPRINT': thumbprint},
    );
    if (result.exitCode != ExitCode.success) {
      final detail = _firstNonEmpty(result.stderr, result.stdout);
      context.log(
        'warning: failed to remove ephemeral certificate `$thumbprint` from '
        'CurrentUser\\My (exit ${result.exitCode})'
        '${detail.isEmpty ? '' : ': $detail'}',
      );
    }
  } on Object catch (error) {
    context.log(
      'warning: failed to remove ephemeral certificate `$thumbprint` from '
      'CurrentUser\\My: $error',
    );
  }
}

void _requireWindowsHost(ShipHost host, {required String operation}) {
  if (!host.isWindows) {
    throw ShipException(
      '$operation requires a Windows host (current host: '
      '${host.operatingSystem})',
    );
  }
}

String _requireSigntool(
  VerbContext context, {
  required ShipHost host,
  required Directory? kitsRoot,
}) {
  final path = locateWindowsSdkTool(
    context,
    'signtool.exe',
    host: host,
    kitsRoot: kitsRoot,
  );
  if (path == null) {
    throw const ShipException(
      '`signtool.exe` not found on PATH or under Windows Kits SDK',
      exitCode: ExitCode.missingTool,
    );
  }
  return path;
}

String _requirePowerShell(VerbContext context) {
  final path =
      context.which('powershell') ??
      context.which('powershell.exe') ??
      context.which('pwsh');
  if (path == null || path.isEmpty) {
    throw const ShipException(
      'PowerShell (`powershell` or `pwsh`) not found on PATH; required for '
      'ephemeral PFX certificate import',
      exitCode: ExitCode.missingTool,
    );
  }
  return path;
}

Directory _defaultKitsDirectory(VerbContext context, ShipHost host) {
  final pf86 = host.envValue('ProgramFiles(x86)', env: context.env)?.trim();
  if (pf86 != null && pf86.isNotEmpty) {
    return Directory(p.join(pf86, 'Windows Kits'));
  }
  return Directory(defaultWindowsKitsRoot);
}

List<int>? _parseDottedVersion(String text) {
  if (!_dottedVersionPattern.hasMatch(text)) {
    return null;
  }
  final parts = text.split('.');
  final values = <int>[];
  for (final part in parts) {
    final parsed = int.tryParse(part, radix: 10);
    if (parsed == null) {
      return null;
    }
    values.add(parsed);
  }
  return values;
}

int _compareVersionLists(List<int> a, List<int> b) {
  final maxLen = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < maxLen; i++) {
    final av = i < a.length ? a[i] : 0;
    final bv = i < b.length ? b[i] : 0;
    if (av != bv) {
      return av.compareTo(bv);
    }
  }
  return a.length.compareTo(b.length);
}

String _validateThumbprint(String thumbprint) {
  final trimmed = thumbprint.trim();
  if (!_sha1ThumbprintPattern.hasMatch(trimmed)) {
    throw const ShipException(
      'invalid Windows certificate thumbprint: expected 40 hexadecimal '
      'characters (SHA-1)',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed.toUpperCase();
}

void _validateDigestAlgorithm(String algorithm) {
  final trimmed = algorithm.trim();
  if (trimmed.isEmpty || !_digestAlgorithmPattern.hasMatch(trimmed)) {
    throw ShipException(
      'invalid signing digest algorithm `$algorithm`',
      exitCode: ExitCode.invalidFile,
    );
  }
}

void _validateTimestampUrl(String url) {
  final trimmed = url.trim();
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null ||
      (parsed.scheme != 'http' && parsed.scheme != 'https') ||
      parsed.host.isEmpty) {
    throw ShipException(
      'invalid Authenticode timestamp URL `$url`: expected http:// or https://',
      exitCode: ExitCode.invalidFile,
    );
  }
}

void _validateStoreName(String storeName) {
  final trimmed = storeName.trim();
  if (trimmed.isEmpty || !_storeNamePattern.hasMatch(trimmed)) {
    throw ShipException(
      'invalid Windows certificate store name `$storeName`',
      exitCode: ExitCode.invalidFile,
    );
  }
}

void _validateAzureTrustedSigner({
  required String endpoint,
  required String accountName,
  required String profileName,
  required String dlibPath,
  required String timestampUrl,
  required String digestAlgorithm,
}) {
  final parsedEndpoint = Uri.tryParse(endpoint.trim());
  if (parsedEndpoint == null ||
      parsedEndpoint.scheme != 'https' ||
      parsedEndpoint.host.isEmpty) {
    throw ShipException(
      'invalid Azure Trusted Signing endpoint `$endpoint`: expected https://',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (accountName.trim().isEmpty) {
    throw const ShipException(
      'Azure Trusted Signing codeSigningAccountName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (profileName.trim().isEmpty) {
    throw const ShipException(
      'Azure Trusted Signing certificateProfileName must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (dlibPath.trim().isEmpty) {
    throw const ShipException(
      'Azure Trusted Signing dlibPath must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  _validateTimestampUrl(timestampUrl);
  _validateDigestAlgorithm(digestAlgorithm);
}

void _validateFlatName(String value, String paramName) {
  if (value.isEmpty ||
      value.trim() != value ||
      value == '.' ||
      value.contains('/') ||
      value.contains(r'\') ||
      value.contains(':') ||
      value.contains('..') ||
      value.contains('\x00')) {
    throw ArgumentError.value(
      value,
      paramName,
      'must be a flat name without path separators or `..`',
    );
  }
}

String _resolvePath(String root, String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) {
    throw const ShipException(
      'file path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  return p.isAbsolute(trimmed)
      ? p.normalize(trimmed)
      : p.normalize(p.join(root, trimmed));
}

String _firstNonEmpty(String primary, String secondary) {
  final a = primary.trim();
  if (a.isNotEmpty) {
    return a;
  }
  return secondary.trim();
}

String _sanitizeSecret(String text, String? secret) {
  if (secret == null || secret.isEmpty || text.isEmpty) {
    return text;
  }
  return text.replaceAll(secret, '<redacted>');
}
