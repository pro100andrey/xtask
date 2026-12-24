/// The vault backend that is a git repository.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/paths.dart';
import '../common/platform.dart';
import '../common/process.dart';
import '../common/redaction.dart';
import '../common/secret.dart';
import 'backend.dart';
import 'paths.dart';

final _safeBranchChars = RegExp(r'^[A-Za-z0-9._/@+-]+$');
final _httpsAuthority = RegExp('^https://([^/?#]*)');
final _windowsDrive = RegExp('^[A-Za-z]:');

/// Configuration for opening a git-backed encrypted certificate vault via
/// [withGitVault].
final class GitVaultConfig {
  /// Creates a [GitVaultConfig].
  ///
  /// Defaults [branch] to `'main'`, [readonly] to `true` (safe CI default), and
  /// [shallowClone] to `true`.
  const GitVaultConfig({
    required this.repositoryUrl,
    this.branch = 'main',
    this.readonly = true,
    this.gitToken,
    this.gitUsername = 'x-access-token',
    this.sshPrivateKey,
    this.sshKnownHostsPath,
    this.authorName = 'xtask-ship',
    this.authorEmail = 'xtask-ship@users.noreply.github.com',
    this.shallowClone = true,
  });

  /// Remote git repository URL (HTTPS without embedded credentials, SSH, or a
  /// local bare repository path, a relative one read from the repository root).
  final String repositoryUrl;

  /// Branch name to clone and push to.
  final String branch;

  /// Whether writes and pushes are refused (`true` by default for CI safety).
  final bool readonly;

  /// Optional HTTPS access token supplied via `GIT_ASKPASS` and environment
  /// variables (never embedded in the repository URL or argv). It is given only
  /// to the `https://` server [repositoryUrl] names; with it, an `http://`
  /// address is refused and `git` may not use `http` at all.
  final SecretSource? gitToken;

  /// Username returned by `GIT_ASKPASS` when [gitToken] is set.
  final String gitUsername;

  /// Optional SSH private key materialized into scratch storage with mode
  /// `0600` and wired via `GIT_SSH_COMMAND`.
  final SecretSource? sshPrivateKey;

  /// Optional SSH `known_hosts` file passed to `GIT_SSH_COMMAND`. A relative
  /// path is read from the repository root and `~/` from the home directory of
  /// the task; the file must exist. `null` leaves the choice to the machine's
  /// `ssh`; an empty value is refused.
  final String? sshKnownHostsPath;

  /// Git `user.name` used when committing vault updates.
  final String authorName;

  /// Git `user.email` used when committing vault updates.
  final String authorEmail;

  /// Whether to pass `--depth=1` when cloning.
  final bool shallowClone;

  /// Returns a copy of this configuration with selected fields overridden.
  GitVaultConfig copyWith({
    String? repositoryUrl,
    String? branch,
    bool? readonly,
    SecretSource? gitToken,
    String? gitUsername,
    SecretSource? sshPrivateKey,
    String? sshKnownHostsPath,
    String? authorName,
    String? authorEmail,
    bool? shallowClone,
  }) => GitVaultConfig(
    repositoryUrl: repositoryUrl ?? this.repositoryUrl,
    branch: branch ?? this.branch,
    readonly: readonly ?? this.readonly,
    gitToken: gitToken ?? this.gitToken,
    gitUsername: gitUsername ?? this.gitUsername,
    sshPrivateKey: sshPrivateKey ?? this.sshPrivateKey,
    sshKnownHostsPath: sshKnownHostsPath ?? this.sshKnownHostsPath,
    authorName: authorName ?? this.authorName,
    authorEmail: authorEmail ?? this.authorEmail,
    shallowClone: shallowClone ?? this.shallowClone,
  );

  @override
  String toString() =>
      'GitVaultConfig(repositoryUrl: ${_redactRepoUrl(repositoryUrl)}, '
      'branch: $branch, readonly: $readonly)';
}

/// A vault push whose result is not known: the changes may be in the remote.
final class VaultPushOutcomeUnknownException extends ShipException {
  /// Creates a [VaultPushOutcomeUnknownException].
  const VaultPushOutcomeUnknownException(super.message);
}

/// Git-backed [VaultBackend] operating inside a temporary scratch clone managed
/// by [withGitVault].
///
/// Enforces strict relative path boundaries (no `..`, no leading `/`, no `.git`
/// access, no symlink escapes), passes credentials exclusively via clean
/// environment variables (`GIT_ASKPASS` / `GIT_SSH_COMMAND`), and refuses all
/// writes, deletes, and pushes when [readonly] is `true`.
final class GitVaultBackend implements VaultBackend {
  GitVaultBackend._({
    required this._context,
    required this._config,
    required this._repoDir,
    required this._git,
  });

  final VerbContext _context;
  final GitVaultConfig _config;
  final Directory _repoDir;
  final _Git _git;

  /// Whether this vault was opened read-only.
  bool get readonly => _config.readonly;

  /// Target branch name for this vault clone.
  String get branch => _config.branch;

  /// Local scratch checkout path.
  String get workingTreePath => _repoDir.path;

  @override
  Future<Uint8List?> readEncrypted(String relativePath) async {
    final file = _resolveSafeFile(relativePath);
    if (!file.existsSync()) {
      return null;
    }
    return file.readAsBytesSync();
  }

  @override
  Future<void> writeEncrypted(String relativePath, Uint8List bytes) async {
    if (readonly) {
      throw const ShipException(
        'refusing to write to readonly certificate vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    final file = _resolveSafeFile(relativePath);
    file.parent.createSync(recursive: true);
    if (FileSystemEntity.isLinkSync(file.path)) {
      throw ShipException(
        'refusing to write over symbolic link `$relativePath` in certificate '
        'vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    file.writeAsBytesSync(bytes, flush: true);
  }

  @override
  Future<void> delete(String relativePath) async {
    if (readonly) {
      throw const ShipException(
        'refusing to delete from readonly certificate vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    final file = _resolveSafeFile(relativePath);
    if (file.existsSync()) {
      file.deleteSync();
    }
  }

  @override
  Future<List<String>> listPaths({String? prefix}) async {
    final safePrefix = validateVaultPrefix(prefix);
    if (!_repoDir.existsSync()) {
      return const [];
    }
    final results = <String>[];
    _collectFiles(_repoDir, '', results, safePrefix);
    results.sort();
    return results;
  }

  @override
  Future<void> commitAndPush(String message) async {
    if (readonly) {
      throw const ShipException(
        'refusing to commit and push to readonly certificate vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (message.trim().isEmpty) {
      throw ArgumentError.value(message, 'message', 'must not be empty');
    }

    await _runGit(['add', '-A'], action: 'stage vault changes');

    final status = await _runGit([
      'status',
      '--porcelain',
    ], action: 'inspect vault status');
    if (status.stdout.trim().isEmpty) {
      _context.log('certificate vault has no changes to commit');
      return;
    }

    await _runGit([
      '-c',
      'user.name=${_config.authorName}',
      '-c',
      'user.email=${_config.authorEmail}',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '--no-verify',
      '-m',
      message,
    ], action: 'commit vault changes');

    // The exit code is read before the interruption flag: a push that returned
    // success reached the remote, whenever Ctrl-C arrived.
    final pushResult = await _captureGit(
      [
        'push',
        '-u',
        'origin',
        'HEAD:refs/heads/${_config.branch}',
      ],
      action: 'push vault changes to `${_config.branch}`',
      checkAfter: false,
    );
    if (pushResult.exitCode == ExitCode.success) {
      return;
    }

    // A push that was cut off may have been accepted before it could say so.
    // When git did not start, nothing was sent.
    final arrived = pushResult.exitCode == ExitCode.missingTool
        ? false
        : await _remoteHasHead();
    if (arrived ?? false) {
      _context.log(
        'warning: `git push` exited ${pushResult.exitCode}, but '
        '`${_config.branch}` on the remote has the commit',
      );
      return;
    }

    final stderr = _git.stderrOf(pushResult);
    final detail = _git.detailOf(pushResult);
    if (arrived == null) {
      final cause = _context.isInterrupted
          ? 'interrupted while pushing'
          : 'git failed to push (exit ${pushResult.exitCode}) and the remote '
                'could not be asked about';
      throw VaultPushOutcomeUnknownException(
        '$cause vault changes to `${_config.branch}`; the push may or may not '
        'have arrived$detail',
      );
    }

    final lower = stderr.toLowerCase();
    if (lower.contains('non-fast-forward') || lower.contains('fetch first')) {
      final output = stderr.isEmpty ? '' : ' ($stderr)';
      throw ShipException(
        'concurrent push conflict while pushing certificate vault branch '
        '`${_config.branch}` — another sync updated the remote branch '
        'first; re-run `certsSync` to pull the latest vault state and retry'
        '$output',
      );
    }
    // A hook or a protected branch also prints "rejected"; re-running does
    // not help there, so the message must not promise a retry.
    if (lower.contains('rejected') || lower.contains('remote:')) {
      throw ShipException(
        'the remote refused the push to certificate vault branch '
        '`${_config.branch}` (rejected by a hook or branch protection, not a '
        'concurrent push)$detail',
      );
    }
    throw _git.failure(
      'git failed to push vault changes to `${_config.branch}`',
      pushResult,
    );
  }

  /// Whether the branch on the remote holds the local commit, or `null` when
  /// that cannot be found out, as after Ctrl-C, when no command is started.
  Future<bool?> _remoteHasHead() async {
    final ref = 'refs/heads/${_config.branch}';
    try {
      final head = await _runGit([
        'rev-parse',
        'HEAD',
      ], action: 'read the vault commit');
      final listed = await _runGit([
        'ls-remote',
        'origin',
        ref,
      ], action: 'list the remote vault branch');
      final tip = _lsRemoteCommit(listed.stdout, ref);
      if (tip == null) {
        return false;
      }
      if (tip == head.stdout.trim()) {
        return true;
      }
      // Somebody may have pushed on top of the commit since it arrived.
      await _runGit([
        'fetch',
        'origin',
        ref,
      ], action: 'fetch the remote vault branch');
      final ancestry = await _captureGit([
        'merge-base',
        '--is-ancestor',
        'HEAD',
        'FETCH_HEAD',
      ], action: 'compare the vault branches');
      return switch (ancestry.exitCode) {
        0 => true,
        1 => false,
        _ => null,
      };
    } on Object {
      return null;
    }
  }

  File _resolveSafeFile(String relativePath) {
    final safe = validateVaultRelativePath(relativePath);
    final segments = safe.split('/');
    final repoNorm = p.normalize(p.absolute(_repoDir.path));
    final targetNorm = p.normalize(p.joinAll([repoNorm, ...segments]));
    if (!p.isWithin(repoNorm, targetNorm)) {
      throw ShipException(
        'vault path `$relativePath` escapes repository root',
        exitCode: ExitCode.invalidFile,
      );
    }

    // Walk every path prefix from the repo root downward to ensure no existing
    // directory or file along the path is a symbolic link.
    var cursor = repoNorm;
    for (final segment in segments) {
      cursor = p.join(cursor, segment);
      if (FileSystemEntity.isLinkSync(cursor)) {
        throw ShipException(
          'refusing symbolic link in certificate vault path `$relativePath`',
          exitCode: ExitCode.invalidFile,
        );
      }
    }
    return File(targetNorm);
  }

  void _collectFiles(
    Directory dir,
    String relativePrefix,
    List<String> out,
    String? filterPrefix,
  ) {
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is Link) {
        continue;
      }
      final name = p.basename(entity.path);
      if (name.toLowerCase() == '.git') {
        continue;
      }
      final rel = relativePrefix.isEmpty ? name : '$relativePrefix/$name';
      if (entity is Directory) {
        _collectFiles(entity, rel, out, filterPrefix);
      } else if (entity is File) {
        if (filterPrefix == null || matchesPrefix(rel, filterPrefix)) {
          out.add(rel);
        }
      }
    }
  }

  Future<Captured> _captureGit(
    List<String> args, {
    required String action,
    bool checkAfter = true,
  }) {
    if (_context.isInterrupted) {
      throw ShipException('interrupted while attempting to $action');
    }
    return _git.capture(
      args,
      workingDirectory: _repoDir.path,
      interrupted: checkAfter
          ? 'interrupted while attempting to $action'
          : null,
    );
  }

  Future<Captured> _runGit(List<String> args, {required String action}) async {
    final result = await _captureGit(args, action: action);
    if (result.exitCode != ExitCode.success) {
      throw _git.failure('git failed to $action', result);
    }
    return result;
  }
}

/// git as a vault runs it: with the environment that carries the credentials,
/// and with those kept out of what a failure says.
final class _Git {
  _Git(this._context, this._env, this._redactions);

  final VerbContext _context;
  final Map<String, String> _env;
  final List<String> _redactions;

  /// What `git [args]` answered. With [interrupted], Ctrl-C arriving meanwhile
  /// is a failure that says so.
  Future<Captured> capture(
    List<String> args, {
    required String workingDirectory,
    String? interrupted,
  }) async {
    final result = await _context.capture(
      ['git', ...args],
      workingDirectory: workingDirectory,
      env: _env,
    );
    if (interrupted != null && _context.isInterrupted) {
      throw ShipException(interrupted);
    }
    return result;
  }

  /// What [result] wrote to stderr, without the secrets.
  String stderrOf(Captured result) =>
      redactSecrets(result.stderr.trim(), _redactions);

  /// [stderrOf] as the tail of a message, or nothing.
  String detailOf(Captured result) {
    final stderr = stderrOf(result);
    return stderr.isEmpty ? '' : ': $stderr';
  }

  /// The failure of a command: [what], its exit code after [about], and what it
  /// said.
  ShipException failure(String what, Captured result, {String about = ''}) =>
      ShipException(
        '$what (${about}exit ${result.exitCode})${detailOf(result)}',
        exitCode: result.exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
}

/// Clones a git-backed certificate vault described by [config] into a temporary
/// scratch directory managed by [VerbContext.withScratchDir], runs [body], and
/// deletes the scratch directory (including any materialized SSH key or askpass
/// helper) when [body] completes.
///
/// When [GitVaultConfig.readonly] is `false` and the remote repository is empty
/// or does not yet contain [GitVaultConfig.branch], initializes a local branch
/// wired to `origin` so new vaults and branches can be bootstrapped cleanly.
///
/// Preserves [ExitCode.missingTool] (`3`) if `git` is unavailable. Refuses
/// repository URLs containing embedded HTTP/HTTPS credentials.
Future<T> withGitVault<T>(
  VerbContext context,
  GitVaultConfig config,
  Future<T> Function(GitVaultBackend backend) body, {
  ShipHost? host,
}) {
  _validateGitVaultConfig(config);
  if (context.isInterrupted) {
    return Future.error(
      const ShipException('interrupted before cloning certificate vault'),
    );
  }
  final effectiveHost = host ?? ShipHost.current();
  final knownHosts = _resolveKnownHosts(context, config, effectiveHost);
  final url = _gitAddress(
    context,
    config.repositoryUrl.trim(),
    effectiveHost,
  );

  return context.withScratchDir((scratchDir) async {
    final gitEnv = <String, String>{
      'GIT_TERMINAL_PROMPT': '0',
      // git holds to this list after `url.<base>.insteadOf` and redirects
      // too, so with a token no setting of the machine leads it to `http`.
      'GIT_ALLOW_PROTOCOL': config.gitToken == null
          ? 'https:http:ssh:git:file'
          : 'https:ssh:git:file',
    };
    final redactions = <String>[];
    final git = _Git(context, gitEnv, redactions);

    if (config.gitToken case final tokenSource?) {
      final token = await resolveSecretString(
        context,
        tokenSource,
        host: effectiveHost,
      );
      emitCiMask(context, token, host: effectiveHost);
      redactions.add(token);

      final askpassFile = await _createAskpassHelper(
        context,
        scratchDir,
        host: effectiveHost,
      );
      final askpassPath = effectiveHost.isWindows
          ? askpassFile.path.replaceAll(r'\', '/')
          : askpassFile.path;
      gitEnv['GIT_ASKPASS'] = askpassPath;
      gitEnv['XTASK_GIT_USERNAME'] = config.gitUsername.trim();
      gitEnv['XTASK_GIT_TOKEN'] = token;
      gitEnv['XTASK_GIT_HOST'] = _tokenHost(url);
      // Disable global/system credential helpers (e.g. osxkeychain / GCM) so
      // GIT_ASKPASS is always used and ephemeral CI tokens are never persisted.
      gitEnv['GIT_CONFIG_COUNT'] = '2';
      gitEnv['GIT_CONFIG_KEY_0'] = 'credential.helper';
      gitEnv['GIT_CONFIG_VALUE_0'] = '';
      // The helper reads the server out of the prompt: unencoded, a user name
      // in an address could pass for it.
      gitEnv['GIT_CONFIG_KEY_1'] = 'credential.sanitizePrompt';
      gitEnv['GIT_CONFIG_VALUE_1'] = 'true';
    }

    if (config.sshPrivateKey != null || knownHosts != null) {
      String? sshKeyPath;
      if (config.sshPrivateKey case final sshKeySource?) {
        final keyFile = await materializeSecretFile(
          context,
          sshKeySource,
          scratchDir,
          'vault_ssh_key',
          host: effectiveHost,
        );
        emitCiMask(
          context,
          utf8.decode(keyFile.readAsBytesSync(), allowMalformed: true),
          host: effectiveHost,
        );
        sshKeyPath = effectiveHost.isWindows
            ? keyFile.path.replaceAll(r'\', '/')
            : keyFile.path;
      }
      // ssh reads `%` in this option as the start of a token.
      final knownHostsOption = knownHosts == null
          ? null
          : (effectiveHost.isWindows
                    ? knownHosts.replaceAll(r'\', '/')
                    : knownHosts)
                .replaceAll('%', '%%');
      final sshArgs = <String>[
        'ssh',
        if (sshKeyPath != null) ...[
          '-i',
          _posixShellQuote(sshKeyPath),
          '-o',
          'IdentitiesOnly=yes',
        ],
        '-o',
        'BatchMode=yes',
        if (knownHostsOption != null) ...[
          '-o',
          _posixShellQuote('UserKnownHostsFile="$knownHostsOption"'),
          '-o',
          'StrictHostKeyChecking=yes',
        ],
      ];
      gitEnv['GIT_SSH_COMMAND'] = sshArgs.join(' ');
    }

    final repoDir = Directory(p.join(scratchDir.path, 'repo'));
    if (context.isInterrupted) {
      throw const ShipException('interrupted before cloning certificate vault');
    }

    final cloneResult = await git.capture(
      [
        'clone',
        if (config.shallowClone) '--depth=1',
        '--branch',
        config.branch,
        '--',
        url,
        repoDir.path,
      ],
      workingDirectory: scratchDir.path,
      interrupted: 'interrupted while cloning certificate vault',
    );
    if (cloneResult.exitCode != ExitCode.success) {
      ShipException cloneFailure() => git.failure(
        'failed to clone certificate vault '
        '`${_redactRepoUrl(url)}`',
        cloneResult,
        about: 'branch `${config.branch}`, ',
      );
      if (cloneResult.exitCode == ExitCode.missingTool) {
        throw cloneFailure();
      }

      var bootstrapped = false;
      if (!config.readonly) {
        final probeResult = await git.capture(
          [
            'ls-remote',
            '--heads',
            '--',
            url,
            config.branch,
          ],
          workingDirectory: scratchDir.path,
          interrupted: 'interrupted while probing certificate vault branch',
        );
        if (probeResult.exitCode == ExitCode.success &&
            !_lsRemoteHasBranch(probeResult.stdout, config.branch)) {
          context.log(
            'remote branch `${config.branch}` does not exist yet; '
            'initializing empty local certificate vault branch',
          );
          if (repoDir.existsSync()) {
            repoDir.deleteSync(recursive: true);
          }
          repoDir.createSync(recursive: true);

          final initResult = await git.capture(
            ['init', '-b', config.branch],
            workingDirectory: repoDir.path,
            interrupted:
                'interrupted while initializing certificate vault branch',
          );
          if (initResult.exitCode != ExitCode.success) {
            throw git.failure(
              'failed to initialize empty certificate vault branch '
              '`${config.branch}`',
              initResult,
            );
          }

          final remoteResult = await git.capture(
            ['remote', 'add', 'origin', '--', url],
            workingDirectory: repoDir.path,
            interrupted:
                'interrupted while configuring certificate vault remote',
          );
          if (remoteResult.exitCode != ExitCode.success) {
            throw git.failure(
              'failed to configure certificate vault remote '
              '`${_redactRepoUrl(url)}`',
              remoteResult,
            );
          }
          bootstrapped = true;
        }
      }

      if (!bootstrapped) {
        throw cloneFailure();
      }
    }

    final backend = GitVaultBackend._(
      context: context,
      config: config,
      repoDir: repoDir,
      git: git,
    );
    return body(backend);
  }, prefix: 'xtask_vault_');
}

/// The file [GitVaultConfig.sshKnownHostsPath] names, or `null` when it names
/// none. `git` runs outside the repository, so `ssh` is given the whole path.
String? _resolveKnownHosts(
  VerbContext context,
  GitVaultConfig config,
  ShipHost host,
) {
  final written = config.sshKnownHostsPath?.trim();
  if (written == null) {
    return null;
  }
  // A variable set to nothing must not turn the checking of the server off.
  if (written.isEmpty) {
    throw const ShipException(
      'sshKnownHostsPath is empty: name the known_hosts file, or leave the '
      "setting out to use the machine's",
      exitCode: ExitCode.invalidFile,
    );
  }
  var path = written;
  // `ssh` would expand `~` itself, from the user database, which may name
  // another directory than the one checked here.
  if (written.startsWith('~')) {
    if (!written.startsWith('~/') && !written.startsWith(r'~\')) {
      throw ShipException(
        'sshKnownHostsPath `$written`: only `~/` is expanded; write the path '
        'out',
        exitCode: ExitCode.invalidFile,
      );
    }
    var home = host.envValue('HOME', env: context.env);
    if ((home == null || home.isEmpty) && host.isWindows) {
      home = host.envValue('USERPROFILE', env: context.env);
    }
    if (home == null || !p.isAbsolute(home)) {
      throw ShipException(
        'sshKnownHostsPath `$written` needs `HOME` set to an absolute path',
        exitCode: ExitCode.invalidFile,
      );
    }
    path = p.join(home, written.substring(2));
  }
  try {
    return resolveExistingFile(context, path, label: 'sshKnownHostsPath');
  } on ShipException catch (error) {
    if (path == written) {
      rethrow;
    }
    throw ShipException(
      '${error.message} (written `$written`)',
      exitCode: ExitCode.invalidFile,
    );
  }
}

/// [url] as `git` is given it: a relative local path is made absolute, since
/// `git` runs outside the repository.
String _gitAddress(VerbContext context, String url, ShipHost host) {
  // As git tells them apart: a `:` before the first `/` is ssh's `host:path`.
  final colon = url.indexOf(':');
  final slash = url.indexOf('/');
  final remote =
      url.contains('://') ||
      colon >= 0 &&
          (slash < 0 || colon < slash) &&
          !(host.isWindows && _windowsDrive.hasMatch(url));
  return remote || p.isAbsolute(url)
      ? url
      : p.normalize(p.join(p.absolute(context.root), url));
}

/// The server the token is for, as a prompt of `git` names it; empty, which
/// matches none, when [url] is not an `https://` address.
String _tokenHost(String url) {
  final authority = _httpsAuthority.firstMatch(url)?.group(1) ?? '';
  return authority.endsWith(':443')
      ? authority.substring(0, authority.length - ':443'.length)
      : authority;
}

void _validateGitVaultConfig(GitVaultConfig config) {
  final url = config.repositoryUrl.trim();
  if (url.isEmpty) {
    throw const ShipException(
      'git vault repositoryUrl must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (url.startsWith('-') ||
      url.contains('"') ||
      url.contains('\x00') ||
      url.contains('\r') ||
      url.contains('\n')) {
    throw const ShipException(
      'git vault repositoryUrl is invalid',
      exitCode: ExitCode.invalidFile,
    );
  }
  final lowerUrl = url.toLowerCase();
  // git reads `<name>::<address>` as a helper transport. A `::` further on is
  // part of the address, as in an IPv6 host literal.
  if (RegExp('^[a-z0-9+.-]+::').hasMatch(lowerUrl)) {
    throw const ShipException(
      'refusing git vault repositoryUrl with helper transport syntax (`::`)',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (config.gitToken != null && lowerUrl.startsWith('http://')) {
    throw const ShipException(
      'refusing to send `gitToken` over `http://`, where it travels '
      'unencrypted — use an `https://` repositoryUrl',
      exitCode: ExitCode.invalidFile,
    );
  }
  final parsed = Uri.tryParse(url);
  if (lowerUrl.startsWith('http://') || lowerUrl.startsWith('https://')) {
    if (parsed == null || parsed.host.isEmpty) {
      throw const ShipException(
        'git vault repositoryUrl is not a valid HTTP(S) URI',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (parsed.userInfo.isNotEmpty) {
      throw const SecretException(
        'refusing git vault URL with embedded credentials — pass credentials '
        'via `GitVaultConfig.gitToken` instead',
      );
    }
  } else if (RegExp('^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(url)) {
    final scheme = parsed?.scheme.toLowerCase() ?? '';
    if (!const {'ssh', 'git', 'file'}.contains(scheme)) {
      throw ShipException(
        'refusing git vault repositoryUrl with unsupported scheme `$scheme`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (parsed != null && parsed.userInfo.contains(':')) {
      throw const SecretException(
        'refusing git vault URL with embedded credentials — pass credentials '
        'via `GitVaultConfig.gitToken` or `sshPrivateKey` instead',
      );
    }
  } else if (RegExp(r'^[^/@\s]+:[^/@\s]*@[^:/\s]+:').hasMatch(url)) {
    throw const SecretException(
      'refusing git vault URL with embedded credentials — pass credentials '
      'via `GitVaultConfig.gitToken` or `sshPrivateKey` instead',
    );
  }

  final branch = config.branch;
  if (branch.isEmpty ||
      branch.startsWith('-') ||
      branch.contains('..') ||
      !_safeBranchChars.hasMatch(branch)) {
    throw ShipException(
      'invalid git vault branch name `$branch`',
      exitCode: ExitCode.invalidFile,
    );
  }

  if ((config.gitToken != null && config.gitUsername.trim().isEmpty) ||
      config.gitUsername.contains('\r') ||
      config.gitUsername.contains('\n') ||
      config.gitUsername.contains('\x00')) {
    throw const ShipException(
      'invalid git vault username: must be a non-empty single-line value',
      exitCode: ExitCode.invalidFile,
    );
  }

  if (config.authorName.trim().isEmpty ||
      config.authorName.contains('\r') ||
      config.authorName.contains('\n') ||
      config.authorName.contains('\x00') ||
      config.authorEmail.trim().isEmpty ||
      config.authorEmail.contains('\r') ||
      config.authorEmail.contains('\n') ||
      config.authorEmail.contains('\x00')) {
    throw const ShipException(
      'invalid git vault authorName or authorEmail',
      exitCode: ExitCode.invalidFile,
    );
  }

  if (config.sshKnownHostsPath case final knownHosts?) {
    final trimmed = knownHosts.trim();
    if (knownHosts.contains('\r') ||
        knownHosts.contains('\n') ||
        knownHosts.contains('\x00') ||
        knownHosts.contains('"') ||
        trimmed.startsWith('-')) {
      throw const ShipException(
        'invalid sshKnownHostsPath: must not start with `-` or contain quotes '
        'or control characters',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

// The helper answers `Username for 'https://[user@]host[:port][/path]': ` and
// the `Password` one for the server of the vault only. `git` asks it for
// whatever else wants a secret too, a proxy or a client certificate, and takes
// these prompts from no translation (git `credential.c`, `credential_ask_one`).
// It fails rather than answer nothing: an empty answer would be sent.
const _askpassRefusal =
    'xtask: not giving the vault token: it goes only to the https server of '
    'repositoryUrl. A proxy needs its password in its own address; a git '
    'insteadOf or a redirect to another server needs that server in '
    'repositoryUrl. git asked';

const _askpassShell =
    '#!/bin/sh\n'
    "address=\${1#*\\'}\n"
    "address=\${address%\\'*}\n"
    'host=\n'
    'case "\$address" in\n'
    '  https://*)\n'
    '    host=\${address#https://}\n'
    '    host=\${host%%/*}\n'
    '    host=\${host##*@}\n'
    '    host=\${host%:443} ;;\n'
    'esac\n'
    'if [ -n "\$host" ] && [ "\$host" = "\$XTASK_GIT_HOST" ]; then\n'
    '  case "\$1" in\n'
    '    "Username for \'"*) printf "%s\\n" "\$XTASK_GIT_USERNAME"; exit 0 ;;\n'
    '    "Password for \'"*) printf "%s\\n" "\$XTASK_GIT_TOKEN"; exit 0 ;;\n'
    '  esac\n'
    'fi\n'
    'printf "%s: %s\\n" "$_askpassRefusal" "\$1" >&2\n'
    'exit 1\n';

const _askpassBatch =
    '@echo off\r\n'
    'setlocal DisableDelayedExpansion\r\n'
    'set "XTASK_PROMPT="\r\n'
    'set "XTASK_PROMPT=%~1"\r\n'
    'setlocal EnableDelayedExpansion\r\n'
    'set "XTASK_ADDRESS="\r\n'
    'set "XTASK_HOST="\r\n'
    'if defined XTASK_PROMPT set "XTASK_PROMPT=!XTASK_PROMPT:"=!"\r\n'
    'if defined XTASK_PROMPT for /f "tokens=2 delims=\'" %%a in '
    '("!XTASK_PROMPT!") do set "XTASK_ADDRESS=%%a"\r\n'
    'if not defined XTASK_ADDRESS goto :refuse\r\n'
    'if not "!XTASK_ADDRESS:~0,8!"=="https://" goto :refuse\r\n'
    'for /f "tokens=1 delims=/" %%a in ("!XTASK_ADDRESS:~8!") '
    'do set "XTASK_HOST=%%a"\r\n'
    'if not defined XTASK_HOST goto :refuse\r\n'
    'for /f "tokens=1,2 delims=@" %%a in ("!XTASK_HOST!") '
    'do if not "%%b"=="" set "XTASK_HOST=%%b"\r\n'
    'if "!XTASK_HOST:~-4!"==":443" set "XTASK_HOST=!XTASK_HOST:~0,-4!"\r\n'
    'if not "!XTASK_HOST!"=="!XTASK_GIT_HOST!" goto :refuse\r\n'
    'if "!XTASK_PROMPT:~0,14!"=="Username for \'" goto :user\r\n'
    'if "!XTASK_PROMPT:~0,14!"=="Password for \'" goto :token\r\n'
    ':refuse\r\n'
    'echo $_askpassRefusal: !XTASK_PROMPT! 1>&2\r\n'
    'exit 1\r\n'
    ':user\r\n'
    'echo(!XTASK_GIT_USERNAME!\r\n'
    'exit /b 0\r\n'
    ':token\r\n'
    'echo(!XTASK_GIT_TOKEN!\r\n'
    'exit /b 0\r\n';

Future<File> _createAskpassHelper(
  VerbContext context,
  Directory scratchDir, {
  required ShipHost host,
}) async {
  final fileName = host.isWindows ? 'git_askpass.cmd' : 'git_askpass.sh';
  final script = host.isWindows ? _askpassBatch : _askpassShell;
  final file = File(p.join(scratchDir.path, fileName));
  if (file.existsSync()) {
    file.deleteSync();
  }
  file.createSync(exclusive: true);
  if (host.isPosix) {
    final code = await setFileMode(context, '0700', file);
    if (context.isInterrupted) {
      throw const ShipException(
        'interrupted while preparing git askpass helper',
      );
    }
    if (code != ExitCode.success) {
      throw ShipException(
        '`chmod 0700` failed for git askpass helper (exit $code)',
        exitCode: code == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }
  }
  file.writeAsStringSync(script, flush: true);
  return file;
}

String _posixShellQuote(String value) => "'${value.replaceAll("'", r"'\''")}'";

bool _lsRemoteHasBranch(String stdout, String branch) =>
    _lsRemoteCommit(stdout, 'refs/heads/$branch') != null;

/// The commit [ref] is on in `git ls-remote` output, or `null` when absent.
String? _lsRemoteCommit(String stdout, String ref) {
  for (final rawLine in stdout.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    final tabIdx = line.indexOf('\t');
    if (tabIdx > 0 && line.substring(tabIdx + 1).trim() == ref) {
      return line.substring(0, tabIdx);
    }
  }
  return null;
}

String _redactRepoUrl(String url) {
  final parsed = Uri.tryParse(url);
  if (parsed != null && (parsed.scheme == 'http' || parsed.scheme == 'https')) {
    final authority = parsed.hasPort
        ? '${parsed.host}:${parsed.port}'
        : parsed.host;
    return '${parsed.scheme}://$authority${parsed.path}';
  }
  return url;
}
