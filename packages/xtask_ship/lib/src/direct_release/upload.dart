/// Cross-platform direct release distribution via GitHub Releases
/// (`gh release`) with deterministic `SHA256SUMS.txt` checksum generation.
library;

import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/paths.dart';
import '../common/platform.dart';
import '../common/process.dart';
import '../common/release_notes.dart';
import '../common/ship_verb.dart';
import 'config.dart';

final _whitespaceOrControl = RegExp(r'[\s\x00-\x1F\x7F]');
final _dashVersionPattern = RegExp('-v(?=[0-9])');
final _leadingVersionVPattern = RegExp('^[vV](?=[0-9])');

/// How `gh` exits when it has no login for the host: its root command refuses
/// before the command runs (cli/cli `pkg/cmd/root/root.go`).
const _ghNeedsLogin = 4;

/// Characters that `gh release upload` expands as a glob in an asset argument.
///
/// cli/cli `pkg/cmd/release/shared/upload.go` (`AssetsFromArgs`) passes every
/// argument without `#` through `cmdutil.GlobPaths`, which fails with `no
/// matches found` when `filepath.Glob` finds nothing. Go's `hasMeta`
/// (`path/filepath/match.go`) is `*?[`, plus `\` everywhere but Windows.
bool _hasGlobMeta(String path, ShipHost host) =>
    path.contains(RegExp(r'[*?\[]')) ||
    (!host.isWindows && path.contains(r'\'));

/// Computes a GNU `sha256sum`-compatible manifest (`<hex>  <basename>\n`) for
/// [files], sorted deterministically by basename.
///
/// Streams each file through [crypto.sha256] without buffering entire files in
/// memory. Throws a [ShipException] with [ExitCode.invalidFile] if any file
/// does not exist, is not a regular file, has an unsafe basename, or shares a
/// basename with another file in [files].
Future<String> generateSha256Sums(List<File> files) async {
  if (files.isEmpty) {
    return '';
  }

  final byBasename = <String, File>{};
  for (final file in files) {
    if (!file.existsSync()) {
      throw ShipException(
        'cannot compute SHA-256 checksum: `${file.path}` does not exist',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (!FileSystemEntity.isFileSync(file.path)) {
      throw ShipException(
        'cannot compute SHA-256 checksum: `${file.path}` is not a regular file',
        exitCode: ExitCode.invalidFile,
      );
    }
    final base = p.basename(file.path);
    if (base.isEmpty ||
        base.contains('\n') ||
        base.contains('\r') ||
        base.contains('\x00')) {
      throw ShipException(
        'unsafe asset filename `$base` for SHA256SUMS manifest',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (byBasename.containsKey(base)) {
      throw ShipException(
        'duplicate asset filename `$base` in SHA256SUMS generation',
        exitCode: ExitCode.invalidFile,
      );
    }
    byBasename[base] = file;
  }

  final sortedNames = byBasename.keys.toList()..sort();
  final buffer = StringBuffer();
  for (final name in sortedNames) {
    final file = byBasename[name]!;
    final crypto.Digest digest;
    try {
      digest = await crypto.sha256.bind(file.openRead()).first;
    } on FileSystemException catch (error) {
      throw ShipException(
        'cannot read `${file.path}` for SHA-256 checksum: '
        '${error.osError?.message ?? error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
    buffer.write('$digest  $name\n');
  }
  return buffer.toString();
}

/// What [uploadDirectRelease] published.
final class DirectReleaseResult {
  const DirectReleaseResult._({
    required this.tag,
    required this.createdRelease,
    required this.assetNames,
  });

  /// The tag of the GitHub release.
  final String tag;

  /// Whether this run created the release, rather than found it there.
  final bool createdRelease;

  /// The names of the files uploaded, the checksum manifest among them.
  final List<String> assetNames;
}

/// Publishes a cross-platform direct distribution GitHub Release with optional
/// `SHA256SUMS.txt` checksum manifest via `gh release`.
///
/// Validates all configuration and local asset files before invoking `gh`.
/// Throws a [ShipException] with:
/// - [ExitCode.invalidFile] (`2`) for invalid configuration, missing assets, or
///   duplicate asset basenames.
/// - [ExitCode.missingTool] (`3`) when `gh` is not on `PATH`.
/// - [ExitCode.continuationFailed] (`4`) if uploading the assets failed or was
///   interrupted after `gh release create` made the release, or while replacing
///   the files of an existing one ([DirectReleaseConfig.clobber]).
/// - [ExitCode.taskFailed] (`1`) on other `gh` failures or interruption.
Future<DirectReleaseResult> uploadDirectRelease(
  VerbContext context,
  DirectReleaseConfig config, {
  ShipHost? host,
}) async => _publishDirectRelease(
  context,
  await _planDirectRelease(context, config, host ?? ShipHost.current()),
);

/// A release [_planDirectRelease] found nothing to refuse in.
typedef _DirectReleasePlan = ({
  DirectReleaseConfig config,
  ShipHost host,
  String ghPath,
  String tag,
  String? target,
  String? repository,
  String title,
  String notes,

  /// [VerbContext.root], absolute and normalized.
  String root,
  List<File> assetFiles,

  /// [assetFiles], each as `gh` is given it.
  List<String> assetUploadPaths,
});

/// Checks everything that can be before `gh` runs: nothing is changed here.
Future<_DirectReleasePlan> _planDirectRelease(
  VerbContext context,
  DirectReleaseConfig config,
  ShipHost effectiveHost,
) async {
  final tag = config.tag.trim();
  if (tag.isEmpty ||
      tag.startsWith('-') ||
      _whitespaceOrControl.hasMatch(tag)) {
    throw ShipException(
      'invalid release tag `${config.tag}`: must be non-empty, not start with '
      '`-`, and contain no whitespace',
      exitCode: ExitCode.invalidFile,
    );
  }

  if (config.prerelease && (config.latest ?? false)) {
    throw ShipException(
      'cannot mark prerelease `$tag` as both `prerelease` and `latest`',
      exitCode: ExitCode.invalidFile,
    );
  }

  if (config.draft && (config.latest ?? false)) {
    throw ShipException(
      'cannot mark draft release `$tag` as both `draft` and `latest`',
      exitCode: ExitCode.invalidFile,
    );
  }

  String? target;
  if (config.target case final rawTarget?) {
    final trimmed = rawTarget.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('-') ||
        _whitespaceOrControl.hasMatch(trimmed)) {
      throw ShipException(
        'invalid release target `$rawTarget`: must be a branch name or commit '
        'SHA without whitespace, not starting with `-`',
        exitCode: ExitCode.invalidFile,
      );
    }
    target = trimmed;
  }

  String? repository;
  if (config.repository case final rawRepo?) {
    final trimmed = rawRepo.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('-') ||
        _whitespaceOrControl.hasMatch(trimmed) ||
        !trimmed.contains('/')) {
      throw ShipException(
        'invalid repository `$rawRepo`: expected `OWNER/REPO` or '
        '`HOST/OWNER/REPO`',
        exitCode: ExitCode.invalidFile,
      );
    }
    repository = trimmed;
  }

  if (config.generateChecksums) {
    final checksumName = config.checksumFileName;
    try {
      validateFlatFileName(
        checksumName,
        'checksumFileName',
        rejectLeadingDash: true,
      );
    } on Object catch (error) {
      throw ShipException(
        'invalid checksumFileName `$checksumName`: $error',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (checksumName.contains('#')) {
      throw ShipException(
        'invalid checksumFileName `$checksumName`: must not contain `#` '
        '(GitHub CLI treats `#` as an asset display-label separator)',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (_hasGlobMeta(checksumName, effectiveHost)) {
      throw ShipException(
        'invalid checksumFileName `$checksumName`: must not contain glob '
        'characters (`gh release upload` expands them as a pattern)',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  if (config.assets.isEmpty) {
    throw ShipException(
      'direct release `$tag` must specify at least one asset',
      exitCode: ExitCode.invalidFile,
    );
  }

  final normalizedRoot = p.normalize(p.absolute(context.root));
  final assetFiles = <File>[];
  final assetUploadPaths = <String>[];
  final seenBasenames = <String>{};
  for (final rawAsset in config.assets) {
    final trimmed = rawAsset.trim();
    if (trimmed.isEmpty ||
        trimmed.contains('\x00') ||
        trimmed.contains('\r') ||
        trimmed.contains('\n')) {
      throw const ShipException(
        'direct release asset path must be a non-empty valid path',
        exitCode: ExitCode.invalidFile,
      );
    }
    final resolved = resolveAgainstRoot(
      context,
      trimmed,
      label: 'direct release asset',
    );
    final file = File(resolved);
    if (!file.existsSync() || !FileSystemEntity.isFileSync(resolved)) {
      throw ShipException(
        'direct release asset does not exist: `$rawAsset`',
        exitCode: ExitCode.invalidFile,
      );
    }
    final base = p.basename(resolved);
    if (base.contains('#')) {
      throw ShipException(
        'direct release asset `$base` must not contain `#` '
        '(GitHub CLI treats `#` as an asset display-label separator)',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (!seenBasenames.add(base)) {
      throw ShipException(
        'duplicate direct release asset filename `$base`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (config.generateChecksums && base == config.checksumFileName) {
      throw ShipException(
        'direct release asset `$base` collides with generated checksum file '
        '`${config.checksumFileName}`',
        exitCode: ExitCode.invalidFile,
      );
    }
    final uploadArg = _formatGhUploadPath(
      resolved,
      normalizedRoot: normalizedRoot,
      host: effectiveHost,
    );
    if (uploadArg.contains('#')) {
      throw ShipException(
        'direct release asset path `$uploadArg` contains `#`, which GitHub CLI '
        'treats as a display-label separator',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (_hasGlobMeta(uploadArg, effectiveHost)) {
      throw ShipException(
        'direct release asset path `$uploadArg` contains glob characters, '
        'which `gh release upload` expands as a pattern',
        exitCode: ExitCode.invalidFile,
      );
    }
    assetFiles.add(file);
    assetUploadPaths.add(uploadArg);
  }

  final effectiveTitle = (config.title?.trim().isNotEmpty ?? false)
      ? config.title!.trim()
      : tag;

  var notesBody = effectiveTitle;
  if (config.releaseNotes case final notesSource?) {
    final versionForNotes = (config.version?.trim().isNotEmpty ?? false)
        ? config.version!.trim()
        : _versionFromTag(tag);
    final loaded = await loadReleaseNotes(
      context,
      notesSource,
      version: versionForNotes,
    );
    final selected = _selectPrimaryNotes(loaded);
    if (selected.isNotEmpty) {
      notesBody = selected;
    }
  }

  final ghPath = ensureToolAvailable(
    context,
    'gh',
    workingDirectory: context.root,
    installHint: 'install GitHub CLI to publish direct releases',
  );

  return (
    config: config,
    host: effectiveHost,
    ghPath: ghPath,
    tag: tag,
    target: target,
    repository: repository,
    title: effectiveTitle,
    notes: notesBody,
    root: normalizedRoot,
    assetFiles: assetFiles,
    assetUploadPaths: assetUploadPaths,
  );
}

/// Creates the release of [plan] unless it is there, and uploads the assets.
Future<DirectReleaseResult> _publishDirectRelease(
  VerbContext context,
  _DirectReleasePlan plan,
) {
  final (
    :config,
    host: effectiveHost,
    :ghPath,
    :tag,
    :target,
    :repository,
    title: effectiveTitle,
    notes: notesBody,
    root: normalizedRoot,
    :assetFiles,
    :assetUploadPaths,
  ) = plan;

  if (context.isInterrupted) {
    throw const ShipException('interrupted before `gh release view`');
  }

  final repoArgs = <String>[
    if (repository != null) ...['--repo', repository],
  ];

  return context.withScratchDir((scratchDir) async {
    final uploadPaths = <String>[...assetUploadPaths];

    if (config.generateChecksums) {
      final sums = await generateSha256Sums(assetFiles);
      final sumsFile = File(p.join(scratchDir.path, config.checksumFileName))
        ..writeAsStringSync(sums, flush: true);
      final sumsUploadArg = _formatGhUploadPath(
        sumsFile.path,
        normalizedRoot: normalizedRoot,
        host: effectiveHost,
      );
      if (sumsUploadArg.contains('#')) {
        throw ShipException(
          'generated checksum file path `$sumsUploadArg` contains `#`, which '
          'GitHub CLI treats as a display-label separator',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (_hasGlobMeta(sumsUploadArg, effectiveHost)) {
        throw ShipException(
          'generated checksum file path `$sumsUploadArg` contains glob '
          'characters, which `gh release upload` expands as a pattern',
          exitCode: ExitCode.invalidFile,
        );
      }
      uploadPaths.add(sumsUploadArg);
    }

    final viewed = await context.capture([
      ghPath,
      'release',
      'view',
      tag,
      ...repoArgs,
    ], workingDirectory: context.root);

    if (context.isInterrupted) {
      throw const ShipException('interrupted during `gh release view`');
    }
    if (viewed.exitCode == ExitCode.missingTool) {
      throw const ShipException(
        '`gh` executable could not be started',
        exitCode: ExitCode.missingTool,
      );
    }

    var createdRelease = false;
    if (viewed.exitCode != ExitCode.success) {
      if (!_isReleaseNotFound(viewed)) {
        final detail = summarizeProcessOutput(viewed);
        throw ShipException(
          '`gh release view $tag` failed (exit ${viewed.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}',
        );
      }
      final createArgv = <String>[
        ghPath,
        'release',
        'create',
        tag,
        ...repoArgs,
        if (target != null) ...['--target', target],
        '--title',
        effectiveTitle,
        if (config.prerelease) '--prerelease',
        if (config.draft) '--draft',
        if (config.latest case final explicit?)
          if (explicit) '--latest' else '--latest=false',
        '--notes-file',
        '-',
      ];
      final created = await context.capture(
        createArgv,
        workingDirectory: context.root,
        stdin: notesBody,
      );
      if (created.exitCode == ExitCode.success) {
        createdRelease = true;
        if (context.isInterrupted) {
          throw ShipException(
            'interrupted right after creating GitHub release `$tag`; assets '
            'were not uploaded — re-run to upload them',
            exitCode: ExitCode.continuationFailed,
          );
        }
        context.log('created GitHub release `$tag`');
      } else {
        if (context.isInterrupted) {
          throw ShipException(
            'interrupted during `gh release create $tag`; the release may or '
            'may not have been created — check GitHub before re-running',
          );
        }
        final detail = summarizeProcessOutput(created);
        throw ShipException(
          '`gh release create $tag` failed (exit ${created.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}',
          exitCode: created.exitCode == ExitCode.missingTool
              ? ExitCode.missingTool
              : ExitCode.taskFailed,
        );
      }
    }

    final uploadArgv = <String>[
      ghPath,
      'release',
      'upload',
      tag,
      ...repoArgs,
      if (config.clobber) '--clobber',
      '--',
      ...uploadPaths,
    ];
    final uploaded = await context.capture(
      uploadArgv,
      workingDirectory: context.root,
    );

    // `gh release upload --clobber` deletes a file of the release before it
    // uploads the new one, and does not say how far it got.
    ShipException replacing(String what) => ShipException(
      '$what; files of GitHub release `$tag` that had these names may be gone '
      '— run again to upload them',
      exitCode: ExitCode.continuationFailed,
    );

    if (context.isInterrupted) {
      if (createdRelease) {
        throw ShipException(
          'GitHub release `$tag` was created, but asset upload was '
          'interrupted; re-run to upload remaining assets',
          exitCode: ExitCode.continuationFailed,
        );
      }
      final what = 'interrupted during `gh release upload $tag`';
      throw config.clobber ? replacing(what) : ShipException(what);
    }

    if (uploaded.exitCode != ExitCode.success) {
      final detail = summarizeProcessOutput(uploaded);
      if (createdRelease) {
        throw ShipException(
          'GitHub release `$tag` was created, but `gh release upload` failed '
          '(exit ${uploaded.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}; re-run to upload assets',
          exitCode: ExitCode.continuationFailed,
        );
      }
      final what =
          '`gh release upload $tag` failed (exit ${uploaded.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}';
      final startedNothing =
          uploaded.exitCode == ExitCode.missingTool ||
          uploaded.exitCode == _ghNeedsLogin;
      if (config.clobber && !startedNothing) {
        throw replacing(what);
      }
      throw ShipException(
        what,
        exitCode: uploaded.exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }

    context.log(
      '✓ uploaded ${uploadPaths.length} asset(s) to GitHub release `$tag`',
    );
    return DirectReleaseResult._(
      tag: tag,
      createdRelease: createdRelease,
      assetNames: List.unmodifiable(uploadPaths.map(p.basename)),
    );
  }, prefix: 'xtask_direct_rel_');
}

/// Returns an `xtask` [Verb] wrapping [uploadDirectRelease].
Verb directReleaseUpload(DirectReleaseConfig config, {ShipHost? host}) =>
    shipVerb(
      'directReleaseUpload',
      (context) => uploadDirectRelease(context, config, host: host),
    );

bool _isReleaseNotFound(Captured result) {
  if (result.exitCode == _ghNeedsLogin) {
    return false;
  }
  final stderrLower = result.stderr.toLowerCase();
  // `gh release view` maps every 404 to `release not found`
  // (cli/cli pkg/cmd/release/shared/fetch.go: ErrReleaseNotFound), and exits 1.
  return stderrLower.contains('release not found');
}

String _formatGhUploadPath(
  String filePath, {
  required String normalizedRoot,
  required ShipHost host,
}) {
  final normalizedFile = p.normalize(p.absolute(filePath));
  if ((normalizedRoot.contains('#') || _hasGlobMeta(normalizedRoot, host)) &&
      p.isWithin(normalizedRoot, normalizedFile)) {
    return p.relative(normalizedFile, from: normalizedRoot);
  }
  return filePath;
}

String _versionFromTag(String tag) {
  final dashMatches = _dashVersionPattern.allMatches(tag);
  if (dashMatches.isNotEmpty) {
    return tag.substring(dashMatches.last.end);
  }
  if (_leadingVersionVPattern.hasMatch(tag)) {
    return tag.substring(1);
  }
  return tag;
}

String _selectPrimaryNotes(LocalizedNotes notes) {
  if (notes.isEmpty) {
    return '';
  }
  for (final preferred in const ['en-US', 'en-us', 'en']) {
    final hit = notes[preferred];
    if (hit != null && hit.trim().isNotEmpty) {
      return hit.trim();
    }
  }
  final sortedKeys = notes.locales.toList()..sort();
  for (final key in sortedKeys) {
    final value = notes[key];
    if (value != null && value.trim().isNotEmpty) {
      return value.trim();
    }
  }
  return '';
}
