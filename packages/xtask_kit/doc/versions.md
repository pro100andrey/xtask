# Versions and file drift

`checkVersions`, `bumpVersions`, and `assertFilesUnchanged` keep multi-package
versions synchronized and catch unintended changes to checked-in files.

```dart
const packages = ['packages/my_pkg'];

exitCode = await runXtask(args, verbs: {
  'check-versions': checkVersions(packages: packages),
  'bump': bumpVersions(packages: packages, updateChangelog: true),
  'no-drift': (context) => assertFilesUnchanged(
    context,
    const ['packages/my_pkg/pubspec.yaml'],
    () => context.run(['dart', 'analyze', '--fatal-infos']),
  ),
});
```

```yaml
version: 1

tasks:
  check-versions:
    desc: verify every package shares the same version
    do: check-versions

  bump:
    desc: 'bump package versions: -- <major|minor|patch|x.y.z>'
    do: bump

  no-drift:
    desc: fail if analyze alters checked-in manifests
    do: no-drift
```

## Synchronized versions

- `checkVersions` / `verifyVersions` verifies every package's `version:` (and
  internal `dependencies:` / `dev_dependencies:` constraints unless
  `checkInternalConstraints: false`), plus any `VersionFile` entries
  (`VersionFile.jsonVersion`, `VersionFile.dartConst`, or custom regexes).
- `bumpVersions` / `applyVersionBump` accepts `major`, `minor`, `patch`, or an
  explicit SemVer string (after `--` or via `spec:`), updates `pubspec.yaml`
  in place with comments/BOM/line endings preserved via `updatePubspecVersion`,
  optionally inserts a changelog heading, and rolls back writes if an I/O error
  occurs mid-bump.
- A relative bump counts an integer build number up: `1.2.3+45` becomes
  `1.2.4+46` on `patch`, `1.3.0+46` on `minor`, `2.0.0+46` on `major`. A build
  that is not one integer (`+abc`, `+1.2`) is refused with `2`; name the next
  version explicitly, which is taken as written.

## Drift detection

`assertFilesUnchanged` hashes each path under `context.root` using
`snapshotFiles` and streaming pure-Dart FIPS 180-4 SHA-256 (`sha256Bytes` /
`sha256Hex`), runs the action, and reports added, modified, or removed files
via `diffSnapshots` if anything changed. Symlinks are refused by default unless
`followLinks: true` is passed, and symlinks resolving outside the repository
root are always refused.
