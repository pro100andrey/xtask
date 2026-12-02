/// Unified 4-platform encrypted certificate vault (`CertVault`), backend
/// abstraction (`VaultBackend`, `MemoryVaultBackend`, `GitVaultBackend`),
/// Fastlane `match` read compatibility, and expiration auditing.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'crypto.dart';
import 'platform.dart';
import 'secret.dart';

final _windowsDrivePrefix = RegExp('^[A-Za-z]:');
final _safeBranchChars = RegExp(r'^[A-Za-z0-9._/@+-]+$');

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

/// Expiration health status reported by [CertVault.auditExpirations].
enum CertHealthStatus {
  /// Certificate or profile is valid beyond the warning threshold (or has no
  /// recorded expiration date).
  valid,

  /// Certificate or profile is still valid but expires within the warning
  /// window.
  expiringSoon,

  /// Certificate or profile has expired (or is otherwise invalid).
  expired,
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

  /// Parses [CertMetadata] strictly from a decoded JSON object.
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

/// A single entry's expiration evaluation produced by
/// [CertVault.auditExpirations].
final class CertAuditFinding {
  /// Creates a [CertAuditFinding].
  const CertAuditFinding({
    required this.path,
    required this.metadata,
    required this.status,
    required this.remaining,
  });

  /// Vault-relative path (or portal URI) of the audited artifact.
  final String path;

  /// Parsed metadata for the artifact.
  final CertMetadata metadata;

  /// Evaluated health status.
  final CertHealthStatus status;

  /// Time remaining until [CertMetadata.expiresAt] (negative if expired, or
  /// `null` when no expiration timestamp is recorded).
  final Duration? remaining;

  @override
  String toString() =>
      'CertAuditFinding(path: $path, status: ${status.name}, '
      'remaining: $remaining)';
}

/// Aggregate expiration audit report across a [CertVault].
final class CertAuditReport {
  /// Creates a [CertAuditReport] wrapping an immutable copy of [findings].
  CertAuditReport(List<CertAuditFinding> findings)
    : findings = List.unmodifiable(findings);

  /// All audited findings.
  final List<CertAuditFinding> findings;

  /// Findings whose status is [CertHealthStatus.valid].
  List<CertAuditFinding> get valid => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.valid) finding,
  ];

  /// Findings whose status is [CertHealthStatus.expiringSoon].
  List<CertAuditFinding> get expiringSoon => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.expiringSoon) finding,
  ];

  /// Findings whose status is [CertHealthStatus.expired].
  List<CertAuditFinding> get expired => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.expired) finding,
  ];

  /// Whether any finding is [CertHealthStatus.expiringSoon] or
  /// [CertHealthStatus.expired].
  bool get hasIssues =>
      findings.any((finding) => finding.status != CertHealthStatus.valid);

  /// Formats [findings] as an aligned text table suitable for terminal and CI
  /// logs.
  String formatTable() {
    if (findings.isEmpty) {
      return 'No certificates or provisioning profiles found.';
    }

    const headers = <String>[
      'STATUS',
      'PLATFORM',
      'KIND',
      'IDENTIFIER',
      'EXPIRES',
      'REMAINING',
      'PATH',
    ];
    final rows = <List<String>>[
      for (final finding in findings)
        <String>[
          _statusLabel(finding.status),
          finding.metadata.platform.name,
          finding.metadata.kind.name,
          finding.metadata.identifier,
          _formatDate(finding.metadata.expiresAt),
          _formatRemaining(finding.remaining, finding.status),
          finding.path,
        ],
    ];

    final widths = List<int>.generate(
      headers.length,
      (col) {
        var maxLen = headers[col].length;
        for (final row in rows) {
          if (row[col].length > maxLen) {
            maxLen = row[col].length;
          }
        }
        return maxLen;
      },
    );

    String formatRow(List<String> cells) {
      final buf = StringBuffer();
      for (var i = 0; i < cells.length; i++) {
        if (i > 0) {
          buf.write('  ');
        }
        buf.write(
          i == cells.length - 1 ? cells[i] : cells[i].padRight(widths[i]),
        );
      }
      return buf.toString();
    }

    final separator = [
      for (final width in widths) '-' * width,
    ].join('  ');

    final lines = <String>[
      formatRow(headers),
      separator,
      for (final row in rows) formatRow(row),
    ];
    return lines.join('\n');
  }
}

/// Persistence seam for encrypted vault blobs.
abstract interface class VaultBackend {
  /// Reads encrypted bytes stored at [relativePath], or `null` if absent.
  Future<Uint8List?> readEncrypted(String relativePath);

  /// Stores encrypted [bytes] at [relativePath], creating parent directories as
  /// needed.
  Future<void> writeEncrypted(String relativePath, Uint8List bytes);

  /// Deletes the encrypted entry at [relativePath] if present.
  Future<void> delete(String relativePath);

  /// Lists sorted POSIX relative paths currently stored in the backend,
  /// optionally filtered by [prefix].
  Future<List<String>> listPaths({String? prefix});

  /// Commits and pushes staged vault mutations with commit [message].
  Future<void> commitAndPush(String message);
}

/// Validates and normalizes a POSIX vault-relative file path.
///
/// Rejects empty paths, leading/trailing `/`, Windows separators (`\`) or drive
/// prefixes, NUL or newline characters, empty segments (`//`), `.` or `..`, and
/// any `.git` segment (case-insensitively).
String validateVaultRelativePath(String relativePath) {
  if (relativePath.isEmpty || relativePath.trim().isEmpty) {
    throw const ShipException(
      'vault relative path must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (relativePath.contains('\x00') ||
      relativePath.contains('\r') ||
      relativePath.contains('\n')) {
    throw const ShipException(
      'vault relative path contains control characters',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (relativePath.contains(r'\')) {
    throw ShipException(
      'vault relative path `$relativePath` must use `/` separators',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (relativePath.startsWith('/') || relativePath.endsWith('/')) {
    throw ShipException(
      'vault relative path `$relativePath` must not start or end with `/`',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (_windowsDrivePrefix.hasMatch(relativePath)) {
    throw ShipException(
      'vault relative path `$relativePath` must not contain a drive prefix',
      exitCode: ExitCode.invalidFile,
    );
  }

  final segments = relativePath.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ShipException(
        'vault relative path `$relativePath` contains disallowed segment '
        '`$segment`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (segment.toLowerCase() == '.git') {
      throw ShipException(
        'vault relative path `$relativePath` must not access `.git`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  return relativePath;
}

String? _validateVaultPrefix(String? prefix) {
  if (prefix == null || prefix.isEmpty) {
    return null;
  }
  final normalized = prefix.endsWith('/')
      ? prefix.substring(0, prefix.length - 1)
      : prefix;
  if (normalized.isEmpty) {
    throw ShipException(
      'vault path prefix `$prefix` must not start with `/`',
      exitCode: ExitCode.invalidFile,
    );
  }
  validateVaultRelativePath(normalized);
  return prefix;
}

/// In-memory [VaultBackend] implementation for offline tests and tooling.
final class MemoryVaultBackend implements VaultBackend {
  /// Creates a [MemoryVaultBackend], optionally pre-populated with encrypted
  /// [initialEntries] and/or locked into [readonly] mode.
  MemoryVaultBackend({
    Map<String, Uint8List>? initialEntries,
    this.readonly = false,
  }) {
    if (initialEntries != null) {
      for (final MapEntry(:key, :value) in initialEntries.entries) {
        final safe = validateVaultRelativePath(key);
        _entries[safe] = Uint8List.fromList(value);
      }
    }
  }

  final _entries = <String, Uint8List>{};
  final _commits = <String>[];

  /// Whether mutating operations (`writeEncrypted`, `delete`, `commitAndPush`)
  /// are refused.
  final bool readonly;

  /// Commit messages recorded by [commitAndPush], in chronological order.
  List<String> get commits => List.unmodifiable(_commits);

  /// Unmodifiable snapshot of stored encrypted blobs keyed by relative path.
  Map<String, Uint8List> get entries => Map.unmodifiable({
    for (final MapEntry(:key, :value) in _entries.entries)
      key: Uint8List.fromList(value),
  });

  @override
  Future<Uint8List?> readEncrypted(String relativePath) async {
    final safe = validateVaultRelativePath(relativePath);
    final stored = _entries[safe];
    return stored == null ? null : Uint8List.fromList(stored);
  }

  @override
  Future<void> writeEncrypted(String relativePath, Uint8List bytes) async {
    if (readonly) {
      throw const ShipException(
        'refusing to write to readonly certificate vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    final safe = validateVaultRelativePath(relativePath);
    _entries[safe] = Uint8List.fromList(bytes);
  }

  @override
  Future<void> delete(String relativePath) async {
    if (readonly) {
      throw const ShipException(
        'refusing to delete from readonly certificate vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    final safe = validateVaultRelativePath(relativePath);
    _entries.remove(safe);
  }

  @override
  Future<List<String>> listPaths({String? prefix}) async {
    final safePrefix = _validateVaultPrefix(prefix);
    final matches = <String>[
      for (final key in _entries.keys)
        if (safePrefix == null || _matchesPrefix(key, safePrefix)) key,
    ]..sort();
    return matches;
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
    _commits.add(message);
  }
}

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
  /// local bare repository path).
  final String repositoryUrl;

  /// Branch name to clone and push to.
  final String branch;

  /// Whether writes and pushes are refused (`true` by default for CI safety).
  final bool readonly;

  /// Optional HTTPS access token supplied via `GIT_ASKPASS` and environment
  /// variables (never embedded in the repository URL or argv).
  final SecretSource? gitToken;

  /// Username returned by `GIT_ASKPASS` when [gitToken] is set.
  final String gitUsername;

  /// Optional SSH private key materialized into scratch storage with mode
  /// `0600` and wired via `GIT_SSH_COMMAND`.
  final SecretSource? sshPrivateKey;

  /// Optional SSH `known_hosts` file path passed to `GIT_SSH_COMMAND`.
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
    required Map<String, String> gitEnv,
    required List<String> redactions,
  }) : _gitEnv = Map.unmodifiable(gitEnv),
       _redactions = List.unmodifiable(redactions);

  final VerbContext _context;
  final GitVaultConfig _config;
  final Directory _repoDir;
  final Map<String, String> _gitEnv;
  final List<String> _redactions;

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
    final safePrefix = _validateVaultPrefix(prefix);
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
      'commit',
      '-m',
      message,
    ], action: 'commit vault changes');

    await _runGit([
      'push',
      'origin',
      _config.branch,
    ], action: 'push vault changes to `${_config.branch}`');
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
        if (filterPrefix == null || _matchesPrefix(rel, filterPrefix)) {
          out.add(rel);
        }
      }
    }
  }

  Future<Captured> _runGit(List<String> args, {required String action}) async {
    if (_context.isInterrupted) {
      throw ShipException('interrupted while attempting to $action');
    }
    final result = await _context.capture(
      ['git', ...args],
      workingDirectory: _repoDir.path,
      env: _gitEnv,
    );
    if (_context.isInterrupted) {
      throw ShipException('interrupted while attempting to $action');
    }
    if (result.exitCode != ExitCode.success) {
      final stderr = _redactText(result.stderr.trim(), _redactions);
      final detail = stderr.isEmpty ? '' : ': $stderr';
      throw ShipException(
        'git failed to $action (exit ${result.exitCode})$detail',
        exitCode: result.exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }
    return result;
  }
}

/// Clones a git-backed certificate vault described by [config] into a temporary
/// scratch directory managed by [VerbContext.withScratchDir], runs [body], and
/// deletes the scratch directory (including any materialized SSH key or askpass
/// helper) when [body] completes.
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

  return context.withScratchDir((scratchDir) async {
    final gitEnv = <String, String>{'GIT_TERMINAL_PROMPT': '0'};
    final redactions = <String>[];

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
      gitEnv['GIT_ASKPASS'] = askpassFile.path;
      gitEnv['XTASK_GIT_USERNAME'] = config.gitUsername;
      gitEnv['XTASK_GIT_TOKEN'] = token;
    }

    if (config.sshPrivateKey case final sshKeySource?) {
      final keyFile = await materializeSecretFile(
        context,
        sshKeySource,
        scratchDir,
        'vault_ssh_key',
        host: effectiveHost,
      );
      final sshArgs = <String>[
        'ssh',
        '-i',
        _posixShellQuote(keyFile.path),
        '-o',
        'IdentitiesOnly=yes',
        '-o',
        'BatchMode=yes',
        if (config.sshKnownHostsPath case final knownHosts?
            when knownHosts.trim().isNotEmpty) ...[
          '-o',
          'UserKnownHostsFile=${_posixShellQuote(knownHosts.trim())}',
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

    final cloneArgs = <String>[
      'git',
      'clone',
      if (config.shallowClone) '--depth=1',
      '--branch',
      config.branch,
      '--',
      config.repositoryUrl,
      repoDir.path,
    ];
    final cloneResult = await context.capture(
      cloneArgs,
      workingDirectory: scratchDir.path,
      env: gitEnv,
    );
    if (context.isInterrupted) {
      throw const ShipException('interrupted while cloning certificate vault');
    }
    if (cloneResult.exitCode != ExitCode.success) {
      final stderr = _redactText(cloneResult.stderr.trim(), redactions);
      final detail = stderr.isEmpty ? '' : ': $stderr';
      throw ShipException(
        'failed to clone certificate vault '
        '`${_redactRepoUrl(config.repositoryUrl)}` '
        '(branch `${config.branch}`, exit ${cloneResult.exitCode})$detail',
        exitCode: cloneResult.exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }

    final backend = GitVaultBackend._(
      context: context,
      config: config,
      repoDir: repoDir,
      gitEnv: gitEnv,
      redactions: redactions,
    );
    return body(backend);
  }, prefix: 'xtask_vault_');
}

/// High-level encrypted certificate vault supporting Apple (iOS/macOS),
/// Android, and Windows artifacts, authenticated AES-256-GCM encryption,
/// Fastlane `match` read compatibility, and expiration auditing.
final class CertVault {
  /// Creates a [CertVault] backed by [backend] and encrypted with [passphrase].
  ///
  /// Defaults [cipher] to [Aes256GcmCipher]. When [fastlaneCompatCipher] is
  /// omitted, [readFastlaneMatchEntry] tries OpenSSL `Salted__` PBKDF2-SHA256
  /// followed by legacy `EVP_BytesToKey` MD5 and SHA-256.
  CertVault({
    required this.backend,
    required String passphrase,
    VaultCipher? cipher,
    this.fastlaneCompatCipher,
  }) : _passphrase = passphrase,
       cipher = cipher ?? Aes256GcmCipher() {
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

  /// Primary symmetric cipher used for [readBytes] and [writeBytes].
  final VaultCipher cipher;

  /// Optional explicit cipher used by [readFastlaneMatchEntry].
  final VaultCipher? fastlaneCompatCipher;

  final String _passphrase;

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

  /// Reads and decrypts the entry at [relativePath], returning `null` if
  /// absent.
  Future<Uint8List?> readBytes(String relativePath) async {
    final safe = validateVaultRelativePath(relativePath);
    final encrypted = await backend.readEncrypted(safe);
    if (encrypted == null) {
      return null;
    }
    try {
      return cipher.decrypt(encrypted, _passphrase);
    } on CryptoException catch (error) {
      throw ShipException(
        'failed to decrypt vault entry `$safe`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  /// Encrypts [plaintext] and writes it to [relativePath].
  Future<void> writeBytes(String relativePath, Uint8List plaintext) async {
    final safe = validateVaultRelativePath(relativePath);
    final encrypted = cipher.encrypt(plaintext, _passphrase);
    await backend.writeEncrypted(safe, encrypted);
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
    final safe = validateVaultRelativePath(relativePath);
    await backend.delete(safe);
    if (includeMetadata && !safe.endsWith(metadataSuffix)) {
      await backend.delete(metadataPathFor(safe));
    }
  }

  /// Reads and decrypts an entry from an existing Fastlane `match` git
  /// repository (for example `certs/distribution/<id>.cer`,
  /// `certs/distribution/<id>.p12`, or
  /// `profiles/appstore/AppStore_<bundleId>.mobileprovision`).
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

    final candidates = <VaultCipher>[
      FastlaneMatchCipher(),
      FastlaneMatchCipher(kdf: FastlaneMatchKdf.evpBytesToKeyMd5),
      FastlaneMatchCipher(kdf: FastlaneMatchKdf.evpBytesToKeySha256),
    ];
    CryptoException? lastError;
    for (final candidate in candidates) {
      try {
        return candidate.decrypt(encrypted, _passphrase);
      } on CryptoException catch (error) {
        lastError = error;
      }
    }
    throw ShipException(
      'failed to decrypt Fastlane match entry `$safe`: '
      '${lastError?.message ?? 'unknown error'}',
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
      final severityCompare = _severityOrder(
        a.status,
      ).compareTo(_severityOrder(b.status));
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
      'cipher: ${cipher.runtimeType}, passphrase: <redacted>)';
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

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

String _validateSegment(String value, String name) {
  if (value.isEmpty ||
      value.trim() != value ||
      value == '.' ||
      value == '..' ||
      value.toLowerCase() == '.git' ||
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

bool _matchesPrefix(String path, String prefix) {
  if (prefix.endsWith('/')) {
    return path.startsWith(prefix);
  }
  return path == prefix || path.startsWith('$prefix/');
}

int _severityOrder(CertHealthStatus status) => switch (status) {
  CertHealthStatus.expired => 0,
  CertHealthStatus.expiringSoon => 1,
  CertHealthStatus.valid => 2,
};

String _statusLabel(CertHealthStatus status) => switch (status) {
  CertHealthStatus.valid => 'VALID',
  CertHealthStatus.expiringSoon => 'EXPIRING',
  CertHealthStatus.expired => 'EXPIRED',
};

String _formatDate(DateTime? timestamp) {
  if (timestamp == null) {
    return 'none';
  }
  final utc = timestamp.toUtc();
  final y = utc.year.toString().padLeft(4, '0');
  final m = utc.month.toString().padLeft(2, '0');
  final d = utc.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

String _formatRemaining(Duration? remaining, CertHealthStatus status) {
  if (remaining == null) {
    return 'n/a';
  }
  if (status == CertHealthStatus.expired || remaining <= Duration.zero) {
    final overdue = remaining.abs();
    if (overdue.inDays >= 1) {
      return '-${overdue.inDays}d';
    }
    if (overdue.inHours >= 1) {
      return '-${overdue.inHours}h';
    }
    return 'expired';
  }
  if (remaining.inDays >= 1) {
    return '${remaining.inDays}d';
  }
  if (remaining.inHours >= 1) {
    return '${remaining.inHours}h';
  }
  return '${remaining.inMinutes}m';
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
      url.contains('\x00') ||
      url.contains('\r') ||
      url.contains('\n')) {
    throw const ShipException(
      'git vault repositoryUrl is invalid',
      exitCode: ExitCode.invalidFile,
    );
  }
  final lowerUrl = url.toLowerCase();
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
  } else if (parsed != null && parsed.userInfo.contains(':')) {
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

  if (config.gitUsername.contains('\r') ||
      config.gitUsername.contains('\n') ||
      config.gitUsername.contains('\x00')) {
    throw const ShipException(
      'invalid git vault username',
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
    if (knownHosts.contains('\r') ||
        knownHosts.contains('\n') ||
        knownHosts.contains('\x00')) {
      throw const ShipException(
        'invalid sshKnownHostsPath',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

Future<File> _createAskpassHelper(
  VerbContext context,
  Directory scratchDir, {
  required ShipHost host,
}) async {
  final fileName = host.isWindows ? 'git_askpass.cmd' : 'git_askpass.sh';
  final script = host.isWindows
      ? '@echo off\r\n'
            'setlocal DisableDelayedExpansion\r\n'
            'set "XTASK_PROMPT=%~1"\r\n'
            'setlocal EnableDelayedExpansion\r\n'
            'set "XTASK_PROMPT=!XTASK_PROMPT:"=!"\r\n'
            'if /I not "!XTASK_PROMPT:username=!"=="!XTASK_PROMPT!" '
            'goto :user\r\n'
            'echo(!XTASK_GIT_TOKEN!\r\n'
            'exit /b 0\r\n'
            ':user\r\n'
            'echo(!XTASK_GIT_USERNAME!\r\n'
            'exit /b 0\r\n'
      : '#!/bin/sh\n'
            'case "\$1" in\n'
            '  *Username*|*username*) printf "%s\\n" "\$XTASK_GIT_USERNAME" ;;\n'
            '  *) printf "%s\\n" "\$XTASK_GIT_TOKEN" ;;\n'
            'esac\n';
  final file = File(p.join(scratchDir.path, fileName));
  if (file.existsSync()) {
    file.deleteSync();
  }
  file.createSync(exclusive: true);
  if (host.isPosix) {
    final code = await context.run(['chmod', '0700', file.path]);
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

String _redactText(String text, List<String> secrets) {
  var result = text;
  for (final secret in secrets) {
    if (secret.isNotEmpty && result.contains(secret)) {
      result = result.replaceAll(secret, '<redacted>');
    }
  }
  return result;
}
