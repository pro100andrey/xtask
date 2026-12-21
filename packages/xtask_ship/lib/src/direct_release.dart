/// Cross-platform direct release distribution via GitHub Releases
/// (`gh release`) with deterministic `SHA256SUMS.txt` checksum generation.
library;

import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'platform.dart';
import 'release_notes.dart';
import 'secret.dart';
import 'windows_config.dart';

final _whitespaceOrControl = RegExp(r'[\s\x00-\x1F\x7F]');
final _dashVersionPattern = RegExp('-v(?=[0-9])');
final _leadingVersionVPattern = RegExp('^[vV](?=[0-9])');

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

/// Publishes a cross-platform direct distribution GitHub Release with optional
/// `SHA256SUMS.txt` checksum manifest via `gh release`.
///
/// Validates all configuration and local asset files before invoking `gh`.
/// Returns:
/// - [ExitCode.invalidFile] (`2`) for invalid configuration, missing assets, or
///   duplicate asset basenames.
/// - [ExitCode.missingTool] (`3`) when `gh` is not on `PATH`.
/// - [ExitCode.continuationFailed] (`4`) if `gh release create` created a new
///   release but uploading the assets subsequently failed or was interrupted.
/// - [ExitCode.taskFailed] (`1`) on other `gh` failures or interruption prior
///   to creating the release.
Future<int> shipDirectRelease(
  VerbContext context,
  DirectReleaseConfig config, {
  ShipHost? host,
}) async {
  final effectiveHost = host ?? ShipHost.current();

  final tag = config.tag.trim();
  if (tag.isEmpty ||
      tag.startsWith('-') ||
      _whitespaceOrControl.hasMatch(tag)) {
    context.log(
      'invalid release tag `${config.tag}`: must be non-empty, not start with '
      '`-`, and contain no whitespace',
    );
    return ExitCode.invalidFile;
  }

  if (config.prerelease && (config.latest ?? false)) {
    context.log(
      'cannot mark prerelease `$tag` as both `prerelease` and `latest`',
    );
    return ExitCode.invalidFile;
  }

  if (config.draft && (config.latest ?? false)) {
    context.log(
      'cannot mark draft release `$tag` as both `draft` and `latest`',
    );
    return ExitCode.invalidFile;
  }

  String? target;
  if (config.target case final rawTarget?) {
    final trimmed = rawTarget.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('-') ||
        _whitespaceOrControl.hasMatch(trimmed)) {
      context.log(
        'invalid release target `$rawTarget`: must be a branch name or commit '
        'SHA without whitespace, not starting with `-`',
      );
      return ExitCode.invalidFile;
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
      context.log(
        'invalid repository `$rawRepo`: expected `OWNER/REPO` or '
        '`HOST/OWNER/REPO`',
      );
      return ExitCode.invalidFile;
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
      context.log('invalid checksumFileName `$checksumName`: $error');
      return ExitCode.invalidFile;
    }
    if (checksumName.contains('#')) {
      context.log(
        'invalid checksumFileName `$checksumName`: must not contain `#` '
        '(GitHub CLI treats `#` as an asset display-label separator)',
      );
      return ExitCode.invalidFile;
    }
    if (_hasGlobMeta(checksumName, effectiveHost)) {
      context.log(
        'invalid checksumFileName `$checksumName`: must not contain glob '
        'characters (`gh release upload` expands them as a pattern)',
      );
      return ExitCode.invalidFile;
    }
  }

  if (config.assets.isEmpty) {
    context.log('direct release `$tag` must specify at least one asset');
    return ExitCode.invalidFile;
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
      context.log('direct release asset path must be a non-empty valid path');
      return ExitCode.invalidFile;
    }
    final String resolved;
    try {
      resolved = resolveAgainstRoot(
        context,
        trimmed,
        label: 'direct release asset',
      );
    } on ShipException catch (error) {
      context.log(error.message);
      return error.exitCode;
    }
    final file = File(resolved);
    if (!file.existsSync() || !FileSystemEntity.isFileSync(resolved)) {
      context.log('direct release asset does not exist: `$rawAsset`');
      return ExitCode.invalidFile;
    }
    final base = p.basename(resolved);
    if (base.contains('#')) {
      context.log(
        'direct release asset `$base` must not contain `#` '
        '(GitHub CLI treats `#` as an asset display-label separator)',
      );
      return ExitCode.invalidFile;
    }
    if (!seenBasenames.add(base)) {
      context.log('duplicate direct release asset filename `$base`');
      return ExitCode.invalidFile;
    }
    if (config.generateChecksums && base == config.checksumFileName) {
      context.log(
        'direct release asset `$base` collides with generated checksum file '
        '`${config.checksumFileName}`',
      );
      return ExitCode.invalidFile;
    }
    final uploadArg = _formatGhUploadPath(
      resolved,
      normalizedRoot: normalizedRoot,
      host: effectiveHost,
    );
    if (uploadArg.contains('#')) {
      context.log(
        'direct release asset path `$uploadArg` contains `#`, which GitHub CLI '
        'treats as a display-label separator',
      );
      return ExitCode.invalidFile;
    }
    if (_hasGlobMeta(uploadArg, effectiveHost)) {
      context.log(
        'direct release asset path `$uploadArg` contains glob characters, '
        'which `gh release upload` expands as a pattern',
      );
      return ExitCode.invalidFile;
    }
    assetFiles.add(file);
    assetUploadPaths.add(uploadArg);
  }

  final effectiveTitle = (config.title?.trim().isNotEmpty ?? false)
      ? config.title!.trim()
      : tag;

  var notesBody = effectiveTitle;
  if (config.releaseNotes case final notesSource?) {
    try {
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
    } on ShipException catch (error) {
      context.log(error.message);
      return error.exitCode;
    }
  }

  final String ghPath;
  try {
    ghPath = ensureToolAvailable(
      context,
      'gh',
      workingDirectory: context.root,
      installHint: 'install GitHub CLI to publish direct releases',
    );
  } on ShipException catch (error) {
    context.log(error.message);
    return error.exitCode;
  }

  if (context.isInterrupted) {
    return ExitCode.taskFailed;
  }

  final repoArgs = <String>[
    if (repository != null) ...['--repo', repository],
  ];

  return context.withScratchDir((scratchDir) async {
    final uploadPaths = <String>[...assetUploadPaths];

    if (config.generateChecksums) {
      final String sums;
      try {
        sums = await generateSha256Sums(assetFiles);
      } on ShipException catch (error) {
        context.log(error.message);
        return error.exitCode;
      }
      final sumsFile = File(p.join(scratchDir.path, config.checksumFileName))
        ..writeAsStringSync(sums, flush: true);
      final sumsUploadArg = _formatGhUploadPath(
        sumsFile.path,
        normalizedRoot: normalizedRoot,
        host: effectiveHost,
      );
      if (sumsUploadArg.contains('#')) {
        context.log(
          'generated checksum file path `$sumsUploadArg` contains `#`, which '
          'GitHub CLI treats as a display-label separator',
        );
        return ExitCode.invalidFile;
      }
      if (_hasGlobMeta(sumsUploadArg, effectiveHost)) {
        context.log(
          'generated checksum file path `$sumsUploadArg` contains glob '
          'characters, which `gh release upload` expands as a pattern',
        );
        return ExitCode.invalidFile;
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
      return ExitCode.taskFailed;
    }
    if (viewed.exitCode == ExitCode.missingTool) {
      context.log('`gh` executable could not be started');
      return ExitCode.missingTool;
    }

    var createdRelease = false;
    if (viewed.exitCode != ExitCode.success) {
      if (!_isReleaseNotFound(viewed)) {
        final detail = summarizeProcessOutput(viewed);
        context.log(
          '`gh release view $tag` failed (exit ${viewed.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}',
        );
        return ExitCode.taskFailed;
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
          context.log(
            'interrupted right after creating GitHub release `$tag`; assets '
            'were not uploaded — re-run to upload them',
          );
          return ExitCode.continuationFailed;
        }
        context.log('created GitHub release `$tag`');
      } else {
        if (context.isInterrupted) {
          context.log(
            'interrupted during `gh release create $tag`; the release may or '
            'may not have been created — check GitHub before re-running',
          );
          return ExitCode.taskFailed;
        }
        final detail = summarizeProcessOutput(created);
        context.log(
          '`gh release create $tag` failed (exit ${created.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}',
        );
        return created.exitCode == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed;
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

    if (context.isInterrupted) {
      if (createdRelease) {
        context.log(
          'GitHub release `$tag` was created, but asset upload was '
          'interrupted; re-run to upload remaining assets',
        );
        return ExitCode.continuationFailed;
      }
      return ExitCode.taskFailed;
    }

    if (uploaded.exitCode != ExitCode.success) {
      final detail = summarizeProcessOutput(uploaded);
      if (createdRelease) {
        context.log(
          'GitHub release `$tag` was created, but `gh release upload` failed '
          '(exit ${uploaded.exitCode})'
          '${detail.isEmpty ? '' : ': $detail'}; re-run to upload assets',
        );
        return ExitCode.continuationFailed;
      }
      context.log(
        '`gh release upload $tag` failed (exit ${uploaded.exitCode})'
        '${detail.isEmpty ? '' : ': $detail'}',
      );
      return uploaded.exitCode == ExitCode.missingTool
          ? ExitCode.missingTool
          : ExitCode.taskFailed;
    }

    context.log(
      '✓ uploaded ${uploadPaths.length} asset(s) to GitHub release `$tag`',
    );
    return ExitCode.success;
  }, prefix: 'xtask_direct_rel_');
}

/// Returns an `xtask` [Verb] wrapping [shipDirectRelease].
Verb directReleaseUpload(DirectReleaseConfig config, {ShipHost? host}) =>
    (context) => shipDirectRelease(context, config, host: host);

bool _isReleaseNotFound(Captured result) {
  if (result.exitCode == 4) {
    // GitHub CLI exit code 4 indicates authentication failure.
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
