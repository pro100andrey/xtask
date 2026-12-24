/// Configuration of a release of files on GitHub.
library;

import '../common/release_notes.dart';

/// Configuration for cross-platform direct distribution via a GitHub Release
/// with optional `SHA256SUMS.txt` checksum generation.
final class DirectReleaseConfig {
  /// Creates a [DirectReleaseConfig].
  const DirectReleaseConfig({
    required this.tag,
    required this.assets,
    this.title,
    this.generateChecksums = true,
    this.checksumFileName = 'SHA256SUMS.txt',
    this.releaseNotes,
    this.version,
    this.prerelease = false,
    this.draft = false,
    this.latest,
    this.clobber = true,
    this.repository,
    this.target,
  });

  /// Git tag of the GitHub Release (for example `v1.2.3`).
  final String tag;

  /// Optional human-readable release title (defaults to [tag]).
  final String? title;

  /// Local paths of release assets to attach (relative to repository root or
  /// absolute).
  final List<String> assets;

  /// Whether to generate and upload a SHA-256 checksum manifest alongside
  /// [assets].
  final bool generateChecksums;

  /// Filename of the generated checksum manifest (defaults to
  /// `SHA256SUMS.txt`).
  final String checksumFileName;

  /// Optional release notes source passed to
  /// `gh release create --notes-file -`.
  final ReleaseNotesSource? releaseNotes;

  /// Optional version string forwarded to [releaseNotes] (defaults to [tag]
  /// with any leading `v` stripped).
  final String? version;

  /// Whether to mark the GitHub Release as a prerelease (`--prerelease`).
  final bool prerelease;

  /// Whether to create the GitHub Release as a draft (`--draft`).
  final bool draft;

  /// Optional explicit latest-release flag (`--latest` / `--latest=false`).
  final bool? latest;

  /// Whether to overwrite existing assets with the same name (`--clobber`).
  /// `gh` deletes the old file before it uploads the new one.
  final bool clobber;

  /// Optional GitHub repository override (`[HOST/]OWNER/REPO`) passed to
  /// `--repo`.
  final String? repository;

  /// Optional commitish (branch name or full SHA) the tag is created at,
  /// passed as `--target` to `gh release create`.
  ///
  /// Without it `gh` tags the head of the repository's default branch when
  /// the tag does not exist yet, which is not the commit that was built.
  final String? target;
}
