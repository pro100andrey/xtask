/// The macOS keychain.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/platform.dart';
import '../common/process.dart';
import '../common/redaction.dart';
import '../common/secret.dart';
import '../crypto/password.dart';

const _securityImportTrustedTools = <String>[
  '-T',
  '/usr/bin/codesign',
  '-T',
  '/usr/bin/security',
  '-T',
  '/usr/bin/productsign',
  '-T',
  '/usr/bin/productbuild',
  '-T',
  '/usr/bin/pkgbuild',
];

/// A `.p12` in a file, and the password that opens it.
typedef SigningCertificate = ({File file, String password});

/// The keychain of one signing session: made for it, first in the user's
/// search list while it lasts, and deleted after.
///
/// [create] may stop at any step; [dispose] gives back what was made by then.
final class EphemeralKeychain {
  EphemeralKeychain._(
    this._context,
    this.path,
    this._password,
    this._secretsToRedact,
  );

  /// Names a keychain in [directory], with a password of its own that joins
  /// [secretsToRedact]. Nothing is made yet.
  factory EphemeralKeychain.inDirectory(
    VerbContext context,
    Directory directory, {
    required ShipHost host,
    required List<String> secretsToRedact,
  }) {
    ensureToolAvailable(
      context,
      'security',
      installHint: 'requires macOS `security` CLI',
    );
    final password = generateSecurePassword();
    emitCiMask(context, password, host: host);
    secretsToRedact.add(password);
    return EphemeralKeychain._(
      context,
      p.join(directory.path, 'xtask_signing.keychain-db'),
      password,
      secretsToRedact,
    );
  }

  /// Where the keychain file is.
  final String path;

  final VerbContext _context;
  final String _password;
  final List<String> _secretsToRedact;
  var _created = false;

  /// The search list to put back, once it is about to be changed.
  List<String>? _previousSearchList;

  /// Makes and unlocks the keychain, imports the certificates into it and puts
  /// it first in the search list.
  Future<void> create({
    required SigningCertificate certificate,
    required SigningCertificate? installerCertificate,
    required List<File> wwdrCertificates,
  }) async {
    await _security([
      'create-keychain',
      '-p',
      _password,
      path,
    ], action: 'create ephemeral keychain');
    _created = true;

    await _security([
      'set-keychain-settings',
      path,
    ], action: 'configure ephemeral keychain settings');

    await _security([
      'unlock-keychain',
      '-p',
      _password,
      path,
    ], action: 'unlock ephemeral keychain');

    await _importCertificate(certificate, 'signing');
    if (installerCertificate != null) {
      await _importCertificate(installerCertificate, 'installer');
    }
    for (final wwdrFile in wwdrCertificates) {
      await _security([
        'import',
        wwdrFile.path,
        '-k',
        path,
        ..._securityImportTrustedTools,
      ], action: 'import WWDR certificate into ephemeral keychain');
    }

    await _security([
      'set-key-partition-list',
      '-S',
      'apple-tool:,apple:,codesign:',
      '-s',
      '-k',
      _password,
      path,
    ], action: 'set ephemeral keychain partition list');

    final listResult = await _security([
      'list-keychains',
      '-d',
      'user',
    ], action: 'read user keychain search list');
    final previous = parseKeychainSearchList(
      listResult.stdout,
    ).where((kc) => kc != path).toList();

    _previousSearchList = previous;
    await _security([
      'list-keychains',
      '-d',
      'user',
      '-s',
      path,
      ...previous,
    ], action: 'prepend ephemeral keychain to user search list');
  }

  /// Restores the search list and deletes the keychain, each on its own and
  /// after Ctrl-C too. A command that does not go through is logged as a
  /// warning and does not throw.
  Future<void> dispose() async {
    if (_previousSearchList case final previous?) {
      await _teardown([
        'security',
        'list-keychains',
        '-d',
        'user',
        '-s',
        ...previous,
      ], 'the user keychain search list was not restored');
    }
    if (_created || File(path).existsSync()) {
      await _teardown([
        'security',
        'delete-keychain',
        path,
      ], 'the temporary signing keychain was not deleted');
    }
  }

  Future<void> _importCertificate(
    SigningCertificate certificate,
    String kind,
  ) => _security([
    'import',
    certificate.file.path,
    '-k',
    path,
    '-P',
    certificate.password,
    '-f',
    'pkcs12',
    ..._securityImportTrustedTools,
  ], action: 'import $kind certificate into ephemeral keychain');

  Future<Captured> _security(
    List<String> args, {
    required String action,
  }) async {
    final result = await _context.capture(['security', ...args]);
    if (_context.isInterrupted) {
      throw ShipException('interrupted while $action');
    }
    if (result.exitCode == ExitCode.missingTool) {
      throw const ShipException(
        'macOS `security` CLI not found on PATH',
        exitCode: ExitCode.missingTool,
      );
    }
    if (result.exitCode != ExitCode.success) {
      final detail = redactSecrets(result.stderr.trim(), _secretsToRedact);
      throw ShipException(
        'failed to $action (exit ${result.exitCode})'
        '${detail.isEmpty ? '' : ': $detail'}',
      );
    }
    return result;
  }

  // Through `cleanup`, which still starts a program after Ctrl-C, so the
  // keychain cannot be left behind then. One that is left behind stays first
  // in the developer's search list, so a command that did not go through is
  // named for them to run.
  Future<void> _teardown(List<String> argv, String consequence) async {
    String failure;
    try {
      final result = await _context.cleanup(argv);
      if (result.exitCode == ExitCode.success) {
        return;
      }
      final detail = result.stderr.trim();
      failure = 'exit ${result.exitCode}${detail.isEmpty ? '' : ': $detail'}';
    } on Object catch (error) {
      failure = '$error';
    }
    _context.log(
      'warning: $consequence (${redactSecrets(failure, _secretsToRedact)}); '
      'run `${argv.map(_shellQuote).join(' ')}` by hand',
    );
  }
}

/// [argument] as a POSIX shell takes it literally.
String _shellQuote(String argument) => _plainShellWord.hasMatch(argument)
    ? argument
    : "'${argument.replaceAll("'", r"'\''")}'";

final _plainShellWord = RegExp(r'^[A-Za-z0-9_@%+=:,./-]+$');

/// Parses the output of `security list-keychains -d user` into a list of
/// unquoted keychain file paths.
List<String> parseKeychainSearchList(String output) {
  final result = <String>[];
  final seen = <String>{};
  for (final rawLine in LineSplitter.split(output)) {
    var line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    if (line.length >= 2 && line.startsWith('"') && line.endsWith('"')) {
      line = line.substring(1, line.length - 1);
    }
    if (line.isNotEmpty && seen.add(line)) {
      result.add(line);
    }
  }
  return result;
}
