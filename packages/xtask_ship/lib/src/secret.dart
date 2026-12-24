/// Secret resolution, secure scratch materialization, CI log masking, and
/// typed [ShipException] exit-code mapping.
///
/// Secrets are never interpolated into exception messages or logs. Files
/// materialized onto disk are locked to mode `0600` on POSIX hosts before
/// secret bytes are written.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'platform.dart';

/// Minimum length for a value passed to GitHub Actions `::add-mask::`.
///
/// Matches `xtask`'s own `secretMinimumLength`: masking 1–3 character strings
/// would corrupt logs while hiding nothing meaningful.
const ciMaskMinimumLength = 4;

/// Base exception for `xtask_ship` operations, carrying the [ExitCode] a verb
/// should return when catching it.
class ShipException implements Exception {
  /// Creates a [ShipException] with an actionable [message] and an [ExitCode]
  /// (`1`, `2`, `3`, or `4`).
  const ShipException(
    this.message, {
    this.exitCode = ExitCode.taskFailed,
    this.cause,
  }) : assert(
         exitCode == ExitCode.taskFailed ||
             exitCode == ExitCode.invalidFile ||
             exitCode == ExitCode.missingTool ||
             exitCode == ExitCode.continuationFailed,
         'exitCode must be one of ExitCode 1, 2, 3, or 4',
       );

  /// Actionable diagnostic message safe for terminal and CI logs.
  final String message;

  /// Process exit code from [ExitCode] (`1`, `2`, `3`, or `4`).
  final int exitCode;

  /// Optional underlying non-sensitive cause.
  final Object? cause;

  @override
  String toString() => message;
}

/// Exception thrown when a required secret is missing, malformed, tracked in
/// git, or cannot be materialized safely.
final class SecretException extends ShipException {
  /// Creates a [SecretException], defaulting to [ExitCode.invalidFile] (`2`)
  /// because missing or malformed credentials are pre-flight configuration
  /// refusals.
  const SecretException(
    super.message, {
    super.exitCode = ExitCode.invalidFile,
    super.cause,
  });
}

/// How the string value of an [EnvSecret] or [InlineSecret] is decoded into
/// raw bytes.
enum SecretEncoding {
  /// Plain UTF-8 text (for example a PEM key, JSON key, or passphrase).
  utf8,

  /// Standard base64-encoded bytes (whitespace and line breaks are stripped).
  base64,

  /// A file path whose raw bytes are read from disk.
  rawFilePath,
}

/// Where a secret is loaded from.
sealed class SecretSource {
  const SecretSource();
}

/// A secret read from an environment variable in [VerbContext.env].
final class EnvSecret extends SecretSource {
  /// Reads [envVar] from [VerbContext.env] using [encoding].
  ///
  /// [refuseGitTracked] applies to [SecretEncoding.rawFilePath], as it does to
  /// a [FileSecret].
  const EnvSecret(
    this.envVar, {
    this.encoding = SecretEncoding.utf8,
    this.refuseGitTracked = true,
  });

  /// Name of the environment variable holding the secret.
  final String envVar;

  /// How the environment variable's value is decoded.
  final SecretEncoding encoding;

  /// Whether to refuse a file tracked in git when the value is its path.
  final bool refuseGitTracked;

  @override
  String toString() => 'EnvSecret($envVar, encoding: ${encoding.name})';
}

/// A secret read from a file on disk (relative to [VerbContext.root] or
/// absolute).
final class FileSecret extends SecretSource {
  /// Reads raw bytes from [path].
  ///
  /// When [refuseGitTracked] is `true` (the default), the file is checked with
  /// `git ls-files --error-unmatch` and refused if tracked by git, whether it
  /// is inside [VerbContext.root] or in another repository.
  const FileSecret(this.path, {this.refuseGitTracked = true});

  /// File path, relative to [VerbContext.root] or absolute.
  final String path;

  /// Whether to refuse files tracked in git.
  final bool refuseGitTracked;

  @override
  String toString() => 'FileSecret($path, refuseGitTracked: $refuseGitTracked)';
}

/// An in-memory secret value, intended for tests or programmatically derived
/// credentials.
final class InlineSecret extends SecretSource {
  /// Wraps [value] using [encoding].
  ///
  /// [refuseGitTracked] applies to [SecretEncoding.rawFilePath], as it does to
  /// a [FileSecret].
  const InlineSecret(
    this.value, {
    this.encoding = SecretEncoding.utf8,
    this.refuseGitTracked = true,
  });

  /// The secret payload.
  final String value;

  /// How [value] is decoded into bytes.
  final SecretEncoding encoding;

  /// Whether to refuse a file tracked in git when [value] is its path.
  final bool refuseGitTracked;

  /// Never exposes [value].
  @override
  String toString() => 'InlineSecret(<redacted>, encoding: ${encoding.name})';
}

/// Resolves [source] into raw bytes, throwing [SecretException] on missing,
/// malformed, or refused secrets without leaking secret values.
Future<Uint8List> resolveSecretBytes(
  VerbContext context,
  SecretSource source, {
  ShipHost? host,
}) => Future.sync(() {
  final effectiveHost = host ?? ShipHost.current();
  return switch (source) {
    EnvSecret(:final envVar, :final encoding, :final refuseGitTracked) =>
      _resolveEnvSecret(
        context,
        effectiveHost,
        envVar,
        encoding,
        refuseGitTracked: refuseGitTracked,
      ),
    FileSecret(:final path, :final refuseGitTracked) => _resolveFileSecret(
      context,
      effectiveHost,
      path,
      refuseGitTracked: refuseGitTracked,
    ),
    InlineSecret(:final value, :final encoding, :final refuseGitTracked) =>
      _decodeSecretValue(
        context,
        effectiveHost,
        value,
        encoding,
        label: 'inline secret',
        refuseGitTracked: refuseGitTracked,
      ),
  };
});

/// Resolves [source] and decodes the bytes as UTF-8 text.
///
/// Throws [SecretException] if the secret cannot be resolved or is not valid
/// UTF-8 (without leaking raw bytes).
Future<String> resolveSecretString(
  VerbContext context,
  SecretSource source, {
  ShipHost? host,
}) async {
  final bytes = await resolveSecretBytes(context, source, host: host);
  try {
    return utf8.decode(bytes);
  } on FormatException {
    throw const SecretException('resolved secret is not valid UTF-8');
  }
}

/// Materializes [source] into a flat file named [fileName] inside [scratchDir].
///
/// Validates that [fileName] is a flat file name without path separators (`/`,
/// `\`), `..`, line breaks, or NUL bytes. On POSIX hosts (all non-Windows
/// hosts), stages the file inside a private `0700` temporary directory created
/// under [scratchDir], applies `chmod 0600` through [VerbContext.run],
/// writes the secret bytes with `flush: true`, and atomically renames the
/// locked file into place so the secret is never exposed with broader
/// permissions.
Future<File> materializeSecretFile(
  VerbContext context,
  SecretSource source,
  Directory scratchDir,
  String fileName, {
  ShipHost? host,
}) async {
  validateFlatFileName(fileName, 'fileName');
  if (!scratchDir.existsSync()) {
    throw const SecretException(
      'cannot materialize secret: scratch directory does not exist',
    );
  }
  final effectiveHost = host ?? ShipHost.current();
  final bytes = await resolveSecretBytes(context, source, host: effectiveHost);
  final scratchNorm = p.normalize(scratchDir.path);
  final targetPath = p.normalize(p.join(scratchNorm, fileName));
  if (!p.isWithin(scratchNorm, targetPath)) {
    throw ArgumentError.value(
      fileName,
      'fileName',
      'must resolve inside scratchDir',
    );
  }
  if (FileSystemEntity.isLinkSync(targetPath)) {
    throw SecretException(
      'refusing to materialize secret over symbolic link `$fileName`',
    );
  }

  if (effectiveHost.isPosix) {
    Directory? stagingDir;
    try {
      stagingDir = scratchDir.createTempSync('.xtask_secret_');
      final stagedFile = File(p.join(stagingDir.path, fileName))
        ..createSync(exclusive: true);
      final code = await setFileMode(context, '0600', stagedFile);
      if (context.isInterrupted) {
        throw SecretException(
          'interrupted while securing secret file `$fileName`',
          exitCode: ExitCode.taskFailed,
        );
      }
      if (code != ExitCode.success) {
        throw SecretException(
          '`chmod 0600` failed for secret file `$fileName` (exit $code)',
          exitCode: code == ExitCode.missingTool
              ? ExitCode.missingTool
              : ExitCode.taskFailed,
        );
      }
      stagedFile.writeAsBytesSync(bytes, flush: true);
      if (FileSystemEntity.isLinkSync(targetPath)) {
        throw SecretException(
          'refusing to materialize secret over symbolic link `$fileName`',
        );
      }
      stagedFile.renameSync(targetPath);
      return File(targetPath);
    } on SecretException {
      rethrow;
    } on FileSystemException catch (error) {
      throw SecretException(
        'failed to materialize secret file `$fileName`: '
        '${error.osError?.message ?? error.message}',
        exitCode: ExitCode.taskFailed,
      );
    } finally {
      if (stagingDir != null) {
        _deleteDirBestEffort(stagingDir);
      }
    }
  }

  final file = File(targetPath);
  try {
    if (file.existsSync()) {
      file.deleteSync();
    }
    file
      ..createSync(exclusive: true)
      ..writeAsBytesSync(bytes, flush: true);
    return file;
  } on SecretException {
    rethrow;
  } on FileSystemException catch (error) {
    _deleteBestEffort(file);
    throw SecretException(
      'failed to materialize secret file `$fileName`: '
      '${error.osError?.message ?? error.message}',
      exitCode: ExitCode.taskFailed,
    );
  }
}

/// Emits GitHub Actions `::add-mask::` workflow commands for [secret] via
/// [VerbContext.log] when running under GitHub Actions (`GITHUB_ACTIONS=true`).
///
/// Multi-line secrets emit one mask per line meeting [ciMaskMinimumLength],
/// escaping `%`, `\r`, and `\n` in the order GitHub Actions requires (`%`
/// first). Does nothing outside GitHub Actions or when [secret] is shorter than
/// [ciMaskMinimumLength].
void emitCiMask(VerbContext context, String secret, {ShipHost? host}) {
  final effectiveHost = host ?? ShipHost.current();
  if (effectiveHost.envValue('GITHUB_ACTIONS', env: context.env) != 'true') {
    return;
  }
  if (secret.length < ciMaskMinimumLength) {
    return;
  }
  final lines = secret.contains('\n')
      ? secret.split(RegExp(r'\r?\n'))
      : <String>[secret];
  final emitted = <String>{};
  for (final line in lines) {
    if (line.length < ciMaskMinimumLength) {
      continue;
    }
    if (emitted.add(line)) {
      context.log('::add-mask::${_workflowEscaped(line)}');
    }
  }
}

Future<Uint8List> _resolveEnvSecret(
  VerbContext context,
  ShipHost host,
  String envVar,
  SecretEncoding encoding, {
  required bool refuseGitTracked,
}) {
  if (envVar.trim().isEmpty) {
    throw const SecretException(
      'secret environment variable name must not be empty',
    );
  }
  final value = host.envValue(envVar, env: context.env);
  if (value == null || value.isEmpty) {
    throw SecretException(
      'missing required secret environment variable `$envVar`',
    );
  }
  return _decodeSecretValue(
    context,
    host,
    value,
    encoding,
    label: 'environment variable `$envVar`',
    refuseGitTracked: refuseGitTracked,
  );
}

Future<Uint8List> _decodeSecretValue(
  VerbContext context,
  ShipHost host,
  String value,
  SecretEncoding encoding, {
  required String label,
  required bool refuseGitTracked,
}) async {
  if (value.isEmpty) {
    throw SecretException('$label is empty');
  }
  return switch (encoding) {
    SecretEncoding.utf8 => Uint8List.fromList(utf8.encode(value)),
    SecretEncoding.base64 => _decodeBase64Secret(value, label: label),
    SecretEncoding.rawFilePath => await _readRawFilePath(
      context,
      host,
      value,
      label,
      refuseGitTracked: refuseGitTracked,
    ),
  };
}

Uint8List _decodeBase64Secret(String value, {required String label}) {
  final cleaned = value.replaceAll(RegExp(r'\s+'), '');
  if (cleaned.isEmpty) {
    throw SecretException('$label is empty after stripping whitespace');
  }
  try {
    return Uint8List.fromList(base64.decode(base64.normalize(cleaned)));
  } on FormatException {
    throw SecretException('$label is not valid base64');
  }
}

const int _maxSecretFileBytes = 16 * 1024 * 1024;

Future<Uint8List> _readRawFilePath(
  VerbContext context,
  ShipHost host,
  String rawPath,
  String label, {
  required bool refuseGitTracked,
}) async {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) {
    throw SecretException('$label does not contain a file path');
  }
  final resolvedPath = _resolvePath(context.root, trimmed);
  final file = File(resolvedPath);
  if (!file.existsSync()) {
    throw SecretException('secret file referenced by $label does not exist');
  }
  if (refuseGitTracked &&
      (context.collect != null || context.collectWith != null)) {
    await _refuseIfGitTracked(context, host, rawPath, resolvedPath);
  }
  try {
    if (file.lengthSync() > _maxSecretFileBytes) {
      throw SecretException(
        'secret file referenced by $label exceeds maximum size '
        '($_maxSecretFileBytes bytes)',
      );
    }
    return file.readAsBytesSync();
  } on FileSystemException catch (error) {
    throw SecretException(
      'cannot read secret file referenced by $label: '
      '${error.osError?.message ?? error.message}',
    );
  }
}

Future<Uint8List> _resolveFileSecret(
  VerbContext context,
  ShipHost host,
  String path, {
  required bool refuseGitTracked,
}) async {
  final trimmed = path.trim();
  if (trimmed.isEmpty) {
    throw const SecretException('secret file path must not be empty');
  }
  final resolvedPath = _resolvePath(context.root, trimmed);
  final file = File(resolvedPath);
  if (!file.existsSync()) {
    throw SecretException('secret file `$path` does not exist');
  }
  if (refuseGitTracked) {
    await _refuseIfGitTracked(context, host, path, resolvedPath);
  }
  try {
    if (file.lengthSync() > _maxSecretFileBytes) {
      throw SecretException(
        'secret file `$path` exceeds maximum size '
        '($_maxSecretFileBytes bytes)',
      );
    }
    return file.readAsBytesSync();
  } on FileSystemException catch (error) {
    throw SecretException(
      'cannot read secret file `$path`: '
      '${error.osError?.message ?? error.message}',
    );
  }
}

bool _hasGitAncestor(String directoryPath) {
  var current = p.normalize(p.absolute(directoryPath));
  while (true) {
    if (FileSystemEntity.typeSync(
          p.join(current, '.git'),
          followLinks: false,
        ) !=
        FileSystemEntityType.notFound) {
      return true;
    }
    final parent = p.dirname(current);
    if (parent == current) {
      return false;
    }
    current = parent;
  }
}

Future<void> _refuseIfGitTracked(
  VerbContext context,
  ShipHost host,
  String originalPath,
  String resolvedPath,
) async {
  final rootNorm = p.normalize(p.absolute(context.root));
  final fileNorm = p.normalize(p.absolute(resolvedPath));
  final rootReal = _tryResolveLinks(rootNorm);
  final fileReal = _tryResolveLinks(fileNorm);
  final caseInsensitive = host.isWindows || host.isMacOS;

  final candidateRelPaths = <String>{};
  if (p.isWithin(rootNorm, fileNorm)) {
    candidateRelPaths.add(_toPosixRelative(rootNorm, fileNorm));
  }
  if (rootReal != null && fileReal != null && p.isWithin(rootReal, fileReal)) {
    candidateRelPaths.add(_toPosixRelative(rootReal, fileReal));
  }

  final probes = <(List<String>, bool)>[];
  if (candidateRelPaths.isNotEmpty) {
    for (final relPath in candidateRelPaths) {
      probes.add((
        caseInsensitive
            ? <String>[
                'git',
                'ls-files',
                '--error-unmatch',
                '--',
                ':(icase,literal)$relPath',
              ]
            : <String>[
                'git',
                '--literal-pathspecs',
                'ls-files',
                '--error-unmatch',
                '--',
                relPath,
              ],
        true,
      ));
    }
  } else {
    final targetPath = fileReal ?? fileNorm;
    final targetDir = p.dirname(targetPath);
    if (!_hasGitAncestor(targetDir)) {
      return;
    }
    final baseName = p.basename(targetPath);
    probes.add((
      caseInsensitive
          ? <String>[
              'git',
              '-C',
              targetDir,
              'ls-files',
              '--error-unmatch',
              '--',
              ':(icase,literal)$baseName',
            ]
          : <String>[
              'git',
              '-C',
              targetDir,
              '--literal-pathspecs',
              'ls-files',
              '--error-unmatch',
              '--',
              baseName,
            ],
      true,
    ));
  }

  for (final (argv, _) in probes) {
    final result = context.collectWith != null
        ? await context.capture(
            argv,
            workingDirectory: context.root,
            env: const {'LC_ALL': 'C'},
          )
        : await context.capture(argv, workingDirectory: context.root);
    if (context.isInterrupted) {
      throw SecretException(
        'interrupted while checking whether secret file `$originalPath` is '
        'tracked in git',
        exitCode: ExitCode.taskFailed,
      );
    }
    if (result.exitCode == ExitCode.success) {
      throw SecretException(
        'refusing to load git-tracked secret file `$originalPath` — remove it '
        'from version control or pass `refuseGitTracked: false` if intentional',
      );
    }
    // Exit 1 means untracked; exit 128 when not in a git repository is also
    // safe. Any other failure (for example missing git or broken repo) is
    // refused so tracked secrets cannot slip past silently.
    if (result.exitCode == 1) {
      continue;
    }
    final stderrLower = result.stderr.toLowerCase();
    if (result.exitCode == 128 &&
        stderrLower.contains('not a git repository')) {
      return;
    }
    throw SecretException(
      '`git ls-files` failed (exit ${result.exitCode}) while checking whether '
      'secret file `$originalPath` is tracked: ${result.stderr.trim()}',
      exitCode: result.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed,
    );
  }
}

String _resolvePath(String root, String path) =>
    p.isAbsolute(path) ? p.normalize(path) : p.normalize(p.join(root, path));

String _toPosixRelative(String root, String target) =>
    p.posix.joinAll(p.split(p.relative(target, from: root)));

String? _tryResolveLinks(String path) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    try {
      return Directory(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return null;
    }
  }
}

void _deleteBestEffort(File file) {
  try {
    if (file.existsSync()) {
      file.deleteSync();
    }
  } on FileSystemException {
    // Best-effort cleanup of partially materialized secret file.
  }
}

void _deleteDirBestEffort(Directory dir) {
  try {
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  } on FileSystemException {
    // Best-effort cleanup of temporary secret staging directory.
  }
}

String _workflowEscaped(String value) => value
    .replaceAll('%', '%25')
    .replaceAll('\r', '%0D')
    .replaceAll('\n', '%0A');
