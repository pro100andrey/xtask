/// The certificate request and the PKCS#12 bundle that only `openssl` makes,
/// run through [VerbContext].
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/platform.dart';
import '../common/private_file.dart';
import '../common/redaction.dart';
import '../common/secret.dart';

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
    await createPrivateFile(context, keyFile, const [], host: effectiveHost);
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
    deleteBestEffort(keyFile);
    deleteBestEffort(csrFile);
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
    await createPrivateFile(context, p12File, const [], host: effectiveHost);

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
      deleteBestEffort(keyFile);
    }
    deleteBestEffort(certPemFile);
    deleteBestEffort(p12File);
  }
}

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
