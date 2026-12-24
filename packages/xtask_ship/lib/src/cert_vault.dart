/// Unified 4-platform encrypted certificate vault (`CertVault`), backend
/// abstraction (`VaultBackend`, `MemoryVaultBackend`, `GitVaultBackend`),
/// Fastlane `match` read compatibility, and expiration auditing.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'crypto.dart';
import 'platform.dart';
import 'secret.dart';

final _windowsDrivePrefix = RegExp('^[A-Za-z]:');
final _safeBranchChars = RegExp(r'^[A-Za-z0-9._/@+-]+$');
final _gitShortNameSegment = RegExp(r'^\.?git~\d+$');
final _pemHeaderPattern = RegExp('-----BEGIN [A-Z0-9 ]+-----');
final _xmlElementPattern = RegExp(
  r'^<[A-Za-z_][A-Za-z0-9_.:-]*[\s>/].*</[A-Za-z_][A-Za-z0-9_.:-]*>$',
  dotAll: true,
);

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

  /// Certificate or profile is marked invalid (for example an `INVALID`
  /// App Store Connect provisioning profile) even though it has not yet
  /// expired.
  invalid,

  /// Certificate or profile has expired.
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

  /// Findings whose status is [CertHealthStatus.invalid].
  List<CertAuditFinding> get invalid => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.invalid) finding,
  ];

  /// Findings whose status is [CertHealthStatus.expired].
  List<CertAuditFinding> get expired => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.expired) finding,
  ];

  /// Whether any finding is [CertHealthStatus.expiringSoon],
  /// [CertHealthStatus.invalid], or [CertHealthStatus.expired].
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
/// prefixes, NUL or newline characters, empty segments (`//`), `.` or `..`,
/// segments ending with `.` or space (Windows NTFS canonicalization bypasses
/// such as `.git.` / `.git `), and any `.git` or Windows 8.3 `git~1` alias
/// segment (case-insensitively).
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
    if (segment.endsWith('.') || segment.endsWith(' ')) {
      throw ShipException(
        'vault relative path `$relativePath` contains disallowed trailing `.` '
        'or space in segment `$segment`',
        exitCode: ExitCode.invalidFile,
      );
    }
    final lower = segment.toLowerCase();
    if (lower == '.git' || _gitShortNameSegment.hasMatch(lower)) {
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

    final stderr = redactSecrets(pushResult.stderr.trim(), _redactions);
    final detail = stderr.isEmpty ? '' : ': $stderr';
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
    throw ShipException(
      'git failed to push vault changes to `${_config.branch}` '
      '(exit ${pushResult.exitCode})$detail',
      exitCode: pushResult.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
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
        if (filterPrefix == null || _matchesPrefix(rel, filterPrefix)) {
          out.add(rel);
        }
      }
    }
  }

  Future<Captured> _captureGit(
    List<String> args, {
    required String action,
    bool checkAfter = true,
  }) async {
    if (_context.isInterrupted) {
      throw ShipException('interrupted while attempting to $action');
    }
    final result = await _context.capture(
      ['git', ...args],
      workingDirectory: _repoDir.path,
      env: _gitEnv,
    );
    if (checkAfter && _context.isInterrupted) {
      throw ShipException('interrupted while attempting to $action');
    }
    return result;
  }

  Future<Captured> _runGit(List<String> args, {required String action}) async {
    final result = await _captureGit(args, action: action);
    if (result.exitCode != ExitCode.success) {
      final stderr = redactSecrets(result.stderr.trim(), _redactions);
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

  return context.withScratchDir((scratchDir) async {
    final gitEnv = <String, String>{
      'GIT_TERMINAL_PROMPT': '0',
      'GIT_ALLOW_PROTOCOL': 'https:http:ssh:git:file',
    };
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
      final askpassPath = effectiveHost.isWindows
          ? askpassFile.path.replaceAll(r'\', '/')
          : askpassFile.path;
      gitEnv['GIT_ASKPASS'] = askpassPath;
      gitEnv['XTASK_GIT_USERNAME'] = config.gitUsername.trim();
      gitEnv['XTASK_GIT_TOKEN'] = token;
      // Disable global/system credential helpers (e.g. osxkeychain / GCM) so
      // GIT_ASKPASS is always used and ephemeral CI tokens are never persisted.
      gitEnv['GIT_CONFIG_COUNT'] = '1';
      gitEnv['GIT_CONFIG_KEY_0'] = 'credential.helper';
      gitEnv['GIT_CONFIG_VALUE_0'] = '';
    }

    final trimmedKnownHosts = config.sshKnownHostsPath?.trim();
    final hasKnownHosts =
        trimmedKnownHosts != null && trimmedKnownHosts.isNotEmpty;
    if (config.sshPrivateKey != null || hasKnownHosts) {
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
      final normalizedKnownHosts = hasKnownHosts
          ? (effectiveHost.isWindows
                ? trimmedKnownHosts.replaceAll(r'\', '/')
                : trimmedKnownHosts)
          : null;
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
        if (normalizedKnownHosts != null) ...[
          '-o',
          _posixShellQuote('UserKnownHostsFile="$normalizedKnownHosts"'),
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
      if (cloneResult.exitCode == ExitCode.missingTool) {
        final stderr = redactSecrets(cloneResult.stderr.trim(), redactions);
        final detail = stderr.isEmpty ? '' : ': $stderr';
        throw ShipException(
          'failed to clone certificate vault '
          '`${_redactRepoUrl(config.repositoryUrl)}` '
          '(branch `${config.branch}`, exit ${cloneResult.exitCode})$detail',
          exitCode: ExitCode.missingTool,
        );
      }

      var bootstrapped = false;
      if (!config.readonly) {
        final probeResult = await context.capture(
          [
            'git',
            'ls-remote',
            '--heads',
            '--',
            config.repositoryUrl,
            config.branch,
          ],
          workingDirectory: scratchDir.path,
          env: gitEnv,
        );
        if (context.isInterrupted) {
          throw const ShipException(
            'interrupted while probing certificate vault branch',
          );
        }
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

          final initResult = await context.capture(
            ['git', 'init', '-b', config.branch],
            workingDirectory: repoDir.path,
            env: gitEnv,
          );
          if (context.isInterrupted) {
            throw const ShipException(
              'interrupted while initializing certificate vault branch',
            );
          }
          if (initResult.exitCode != ExitCode.success) {
            final detail = redactSecrets(initResult.stderr.trim(), redactions);
            throw ShipException(
              'failed to initialize empty certificate vault branch '
              '`${config.branch}` (exit ${initResult.exitCode})'
              '${detail.isEmpty ? '' : ': $detail'}',
              exitCode: initResult.exitCode == ExitCode.missingTool
                  ? ExitCode.missingTool
                  : ExitCode.taskFailed,
            );
          }

          final remoteResult = await context.capture(
            ['git', 'remote', 'add', 'origin', '--', config.repositoryUrl],
            workingDirectory: repoDir.path,
            env: gitEnv,
          );
          if (context.isInterrupted) {
            throw const ShipException(
              'interrupted while configuring certificate vault remote',
            );
          }
          if (remoteResult.exitCode != ExitCode.success) {
            final detail = redactSecrets(
              remoteResult.stderr.trim(),
              redactions,
            );
            throw ShipException(
              'failed to configure certificate vault remote '
              '`${_redactRepoUrl(config.repositoryUrl)}` '
              '(exit ${remoteResult.exitCode})'
              '${detail.isEmpty ? '' : ': $detail'}',
              exitCode: remoteResult.exitCode == ExitCode.missingTool
                  ? ExitCode.missingTool
                  : ExitCode.taskFailed,
            );
          }
          bootstrapped = true;
        }
      }

      if (!bootstrapped) {
        final stderr = redactSecrets(cloneResult.stderr.trim(), redactions);
        final detail = stderr.isEmpty ? '' : ': $stderr';
        throw ShipException(
          'failed to clone certificate vault '
          '`${_redactRepoUrl(config.repositoryUrl)}` '
          '(branch `${config.branch}`, exit ${cloneResult.exitCode})$detail',
        );
      }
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
  /// [format] is how the files are encrypted. When [fastlaneCompatCipher] is
  /// omitted, [readFastlaneMatchEntry] automatically detects Fastlane `match`
  /// V2 (`match_encrypted_v2__` AES-256-GCM via [FastlaneMatchV2Cipher]) and
  /// otherwise tries Fastlane `match` V1 (`FastlaneMatchCipher.legacyV1()`
  /// `EVP_BytesToKey` MD5, then `PBKDF2-SHA256`, then `EVP_BytesToKey` SHA-256)
  /// with payload signature verification.
  ///
  /// What [readBytes] has decrypted and [writeBytes] has written stays in this
  /// object, in memory only, and later reads are answered from there. A change
  /// made to [backend] by anything else is not seen.
  CertVault({
    required this.backend,
    required String passphrase,
    VaultFormat? format,
    this.fastlaneCompatCipher,
  }) : _passphrase = passphrase,
       format = format ?? VaultFormat() {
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

  /// Encrypted format used by [readBytes] and [writeBytes].
  final VaultFormat format;

  /// Optional explicit cipher used by [readFastlaneMatchEntry].
  final VaultCipher? fastlaneCompatCipher;

  final String _passphrase;
  final _plaintext = <String, Uint8List>{};
  Future<VaultKey?>? _existing;
  Future<VaultKey>? _created;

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

  /// Checks the passphrase against the vault before anything depends on it.
  ///
  /// A vault that holds nothing yet accepts any.
  Future<void> verifyPassphrase() => _existingKey();

  /// Reads and decrypts the entry at [relativePath], returning `null` if
  /// absent.
  Future<Uint8List?> readBytes(String relativePath) async {
    final safe = validateVaultRelativePath(relativePath);
    if (_plaintext[safe] case final known?) {
      return Uint8List.fromList(known);
    }
    final encrypted = await backend.readEncrypted(safe);
    if (encrypted == null) {
      return null;
    }
    if (VaultFormat.fileVersion(encrypted) == 1) {
      throw _formatOne(safe);
    }
    final key = await _existingKey();
    try {
      if (key == null) {
        throw const CryptoException('it is not an encrypted vault file');
      }
      final decrypted = key.open(encrypted, safe);
      _plaintext[safe] = Uint8List.fromList(decrypted);
      return decrypted;
    } on CryptoException catch (error) {
      throw ShipException(
        'failed to decrypt vault entry `$safe`: ${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  /// Encrypts [plaintext] and writes it to [relativePath].
  ///
  /// The first write into a vault that holds nothing yet writes its header.
  Future<void> writeBytes(String relativePath, Uint8List plaintext) async {
    final safe = _validateEntryPath(relativePath);
    final copy = Uint8List.fromList(plaintext);
    final key = await _existingKey() ?? await (_created ??= _createKey());
    // A write that fails may have stored anything, so nothing stays known.
    _plaintext.remove(safe);
    await backend.writeEncrypted(safe, key.seal(copy, safe));
    _plaintext[safe] = copy;
  }

  /// The key the vault's header gives, or `null` when the vault has neither a
  /// header nor an encrypted file.
  Future<VaultKey?> _existingKey() async {
    final pending = _existing ??= _readKey();
    final key = await pending;
    if (key == null && identical(_existing, pending)) {
      _existing = null;
    }
    return key;
  }

  Future<VaultKey?> _readKey() async {
    final header = await backend.readEncrypted(VaultFormat.headerPath);
    if (header != null) {
      try {
        return format.openKey(header, _passphrase);
      } on CryptoException catch (error) {
        throw ShipException(error.message, exitCode: ExitCode.invalidFile);
      }
    }
    // A new header beside files of another key would leave the vault half
    // readable.
    for (final path in await backend.listPaths()) {
      final data = await backend.readEncrypted(path);
      switch (data == null ? null : VaultFormat.fileVersion(data)) {
        case null:
          continue;
        case 1:
          throw _formatOne(path);
        default:
          throw ShipException(
            'certificate vault header `${VaultFormat.headerPath}` is missing '
            'although `$path` is encrypted: restore the header from the '
            "vault's git history",
            exitCode: ExitCode.invalidFile,
          );
      }
    }
    return null;
  }

  Future<VaultKey> _createKey() async {
    final (header, key) = format.createKey(_passphrase);
    await backend.writeEncrypted(VaultFormat.headerPath, header);
    _existing = Future.value(key);
    return key;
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
    final safe = _validateEntryPath(relativePath);
    _plaintext.remove(safe);
    await backend.delete(safe);
    if (includeMetadata && !safe.endsWith(metadataSuffix)) {
      _plaintext.remove(metadataPathFor(safe));
      await backend.delete(metadataPathFor(safe));
    }
  }

  /// Reads and decrypts an entry from an existing Fastlane `match` git
  /// repository (for example `certs/distribution/<id>.cer`,
  /// `certs/distribution/<id>.p12`, or
  /// `profiles/appstore/AppStore_<bundleId>.mobileprovision`).
  ///
  /// Supports both Fastlane `match` Encryption V2 (`match_encrypted_v2__`
  /// authenticated AES-256-GCM via [FastlaneMatchV2Cipher]) and Encryption V1
  /// (OpenSSL `Salted__` AES-256-CBC via [FastlaneMatchCipher.legacyV1] and
  /// `PBKDF2-SHA256`, validating decrypted bytes against known certificate,
  /// key, profile, JSON, or XML signatures during multi-KDF fallback).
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

    if (FastlaneMatchV2Cipher.isV2Payload(encrypted)) {
      try {
        return FastlaneMatchV2Cipher().decrypt(encrypted, _passphrase);
      } on CryptoException catch (error) {
        throw ShipException(
          'failed to decrypt Fastlane match entry `$safe`: ${error.message}',
          exitCode: ExitCode.invalidFile,
        );
      }
    }

    final candidates = <VaultCipher>[
      const FastlaneMatchCipher.legacyV1(),
      FastlaneMatchCipher(),
      FastlaneMatchCipher(kdf: FastlaneMatchKdf.evpBytesToKeySha256),
    ];
    CryptoException? lastError;
    var sawUnrecognizedPlaintext = false;
    for (final candidate in candidates) {
      try {
        final decrypted = candidate.decrypt(encrypted, _passphrase);
        if (_looksLikeValidFastlanePayload(decrypted)) {
          return decrypted;
        }
        sawUnrecognizedPlaintext = true;
      } on CryptoException catch (error) {
        lastError = error;
      }
    }
    final detail = sawUnrecognizedPlaintext
        ? 'decrypted bytes did not match any known certificate, key, or '
              'provisioning profile signature (wrong passphrase or KDF)'
        : (lastError?.message ?? 'unknown error');
    throw ShipException(
      'failed to decrypt Fastlane match entry `$safe`: $detail',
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
      'passphrase: <redacted>)';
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

String _validateEntryPath(String relativePath) {
  final safe = validateVaultRelativePath(relativePath);
  // A file system that ignores case would take the two for one file.
  if (safe.toLowerCase() == VaultFormat.headerPath) {
    throw ShipException(
      'vault path `$relativePath` is the header of the vault and cannot hold '
      'an entry',
      exitCode: ExitCode.invalidFile,
    );
  }
  return safe;
}

ShipException _formatOne(String path) => ShipException(
  'vault entry `$path` is in vault format 1 (a salt in every file), which this '
  'version of xtask_ship does not read, and nothing was converted. Decrypt the '
  'vault with the xtask_ship revision that wrote it and write the files into '
  'an empty vault branch, or point the vault at an empty branch and create new '
  'certificates and profiles with `readonly: false`',
  exitCode: ExitCode.invalidFile,
);

String _validateSegment(String value, String name) {
  final lower = value.toLowerCase();
  if (value.isEmpty ||
      value.trim() != value ||
      value == '.' ||
      value == '..' ||
      value.endsWith('.') ||
      value.endsWith(' ') ||
      lower == '.git' ||
      _gitShortNameSegment.hasMatch(lower) ||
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
  CertHealthStatus.invalid => 1,
  CertHealthStatus.expiringSoon => 2,
  CertHealthStatus.valid => 3,
};

String _statusLabel(CertHealthStatus status) => switch (status) {
  CertHealthStatus.valid => 'VALID',
  CertHealthStatus.expiringSoon => 'EXPIRING',
  CertHealthStatus.invalid => 'INVALID',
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

Future<File> _createAskpassHelper(
  VerbContext context,
  Directory scratchDir, {
  required ShipHost host,
}) async {
  final fileName = host.isWindows ? 'git_askpass.cmd' : 'git_askpass.sh';
  final script = host.isWindows
      ? '@echo off\r\n'
            'setlocal DisableDelayedExpansion\r\n'
            'set "XTASK_PROMPT="\r\n'
            'set "XTASK_PROMPT=%~1"\r\n'
            'setlocal EnableDelayedExpansion\r\n'
            'if defined XTASK_PROMPT set "XTASK_PROMPT=!XTASK_PROMPT:"=!"\r\n'
            'if defined XTASK_PROMPT if /I not '
            '"!XTASK_PROMPT:username=!"=="!XTASK_PROMPT!" goto :user\r\n'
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

bool _looksLikeValidFastlanePayload(Uint8List bytes) {
  if (bytes.isEmpty) {
    return false;
  }
  if (_looksLikeAsn1Sequence(bytes)) {
    return true;
  }
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    return false;
  }
  final trimmed = text.startsWith('\uFEFF')
      ? text.substring(1).trim()
      : text.trim();
  if (trimmed.isEmpty || _hasDisallowedTextControl(trimmed)) {
    return false;
  }
  if (_pemHeaderPattern.hasMatch(trimmed) && trimmed.contains('-----END ')) {
    return true;
  }
  if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
      (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
    try {
      jsonDecode(trimmed);
      return true;
    } on FormatException {
      return false;
    }
  }
  if ((trimmed.startsWith('<?xml') ||
          trimmed.startsWith('<!DOCTYPE plist') ||
          trimmed.startsWith('<plist') ||
          _xmlElementPattern.hasMatch(trimmed)) &&
      trimmed.endsWith('>')) {
    return true;
  }
  return false;
}

bool _looksLikeAsn1Sequence(Uint8List bytes) {
  // DER/BER X.509 certificate (.cer), PKCS#12 (.p12), DER private key, or
  // CMS/PKCS#7 provisioning profile (.mobileprovision / .provisionprofile).
  if (bytes.length < 4 || bytes[0] != 0x30) {
    return false;
  }
  final lenOctet = bytes[1];
  if (lenOctet == 0x80) {
    // Indefinite-length BER SEQUENCE terminated by EOC (0x00 0x00).
    final innerTag = bytes[2];
    final validInner = innerTag == 0x02 || innerTag == 0x06 || innerTag == 0x30;
    return validInner &&
        bytes[bytes.length - 2] == 0x00 &&
        bytes[bytes.length - 1] == 0x00;
  }
  if ((lenOctet & 0x80) == 0) {
    return 2 + lenOctet == bytes.length;
  }
  final lenBytes = lenOctet & 0x7f;
  if (lenBytes < 1 || lenBytes > 4 || 2 + lenBytes > bytes.length) {
    return false;
  }
  if (bytes[2] == 0x00) {
    return false;
  }
  var contentLen = 0;
  for (var i = 0; i < lenBytes; i++) {
    contentLen = (contentLen << 8) | bytes[2 + i];
  }
  return 2 + lenBytes + contentLen == bytes.length;
}

bool _hasDisallowedTextControl(String text) {
  for (final codeUnit in text.codeUnits) {
    if (codeUnit < 0x20 &&
        codeUnit != 0x09 &&
        codeUnit != 0x0A &&
        codeUnit != 0x0D) {
      return true;
    }
  }
  return false;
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
