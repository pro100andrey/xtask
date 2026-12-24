# Versions

`checkVersions` and `bumpVersions` keep the versions of a repository's packages
synchronized.

```dart
const packages = ['packages/my_pkg'];

exitCode = await runXtask(
  args,
  verbs: {
    'check-versions': checkVersions(packages: packages),
    'bump': bumpVersions(packages: packages, updateChangelog: true),
  },
);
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
```

## Checking versions

`checkVersions` answers `0` when every package has the same `version:`, build
number included, and each constraint one of them puts on another, under
`dependencies:` or `dev_dependencies:`, allows that version.
`checkInternalConstraints: false` leaves the constraints out. `extraFiles:`
adds other files that state the version: `VersionFile.jsonVersion`,
`VersionFile.dartConst`, or a `VersionFile` with a pattern of your own.

The version they must all have is the first package's, unless one is named:
`expected:` in Dart, or `-- <version>` or `-- --expected <version>` on the
command line, which win over `expected:`.

```shell
xtask check-versions -- 1.4.0
xtask check-versions -- --expected 1.4.0
```

A version that differs, a constraint that does not allow it, or an extra file
that is missing or does not match is listed, and the answer is `1`. It is `2`
for a missing or invalid `pubspec.yaml`, one without `name:` or `version:`, an
expected version that is not SemVer, and any other arguments.

## Bumping them

`bumpVersions` takes `major`, `minor`, `patch` or a version, after `--` or as
`spec:`, and writes it to every listed `pubspec.yaml` and every file in
`extraFiles:`. Comments, a BOM and the line endings are kept.

**It also rewrites the constraints the listed packages put on one another to
`^<new version>`**, under `dependencies:` and `dev_dependencies:`, whatever
they said before: a range such as `>=1.0.0 <3.0.0` or an exact `1.2.0` is
replaced too. A dependency by `path:`, `git:` or `sdk:` is left as it is.
`updateInternalConstraints: false` leaves every constraint alone.

`major`, `minor` and `patch` need the listed packages to be at one version, and
answer `2`, naming those that differ, where they are not. A version written
out is set whatever they were at. A relative bump counts an integer build
number up: `1.2.3+45` becomes `1.2.4+46` on `patch`, `1.3.0+46` on `minor`,
`2.0.0+46` on `major`. A build that is not one integer (`+abc`, `+1.2`) is
refused with `2`; name the next version instead, which is taken as written.

With `updateChangelog: true` each package's `CHANGELOG.md` (`changelog:` names
another) gets a `## <new version>` heading, unless it has one.

A bad argument, manifest or extra file, or a missing changelog, answers `2`
with nothing written. A file that cannot be written answers `1`, after the
files already written are put back.

## Files a task must leave as they are

That a step changed no checked-in file is the engine's own
[`unchanged:`](https://github.com/pro100andrey/xtask/blob/main/packages/xtask/doc/reference.md#unchanged),
which needs no verb: it names a set whose files the task must leave as the run
found them, byte for byte.

```yaml
version: 1

sets:
  manifests: [packages/my_pkg/pubspec.yaml]

tasks:
  analyze:
    desc: analyze, and fail if that changed a manifest
    unchanged: manifests
    run: [dart, analyze, --fatal-infos]
```

`assertFilesUnchanged`, with `snapshotFiles`, `diffSnapshots`, `sha256Bytes`,
`sha256Hex`, `FileSnapshot` and `SnapshotDiff`, is deprecated in its favour.
`unchanged:` differs from it in these ways:

- it compares from the start of the run, the task's `needs:` included, to the
  end of the task, not around one call inside a Dart verb;
- a symbolic link in the set is neither followed nor compared, where
  `assertFilesUnchanged` refuses one, or follows it with `followLinks: true`;
- a file a list set names and that is absent before and after is not reported;
- it takes no `hint:` for the failure message;
- it holds the files whole in memory rather than their hashes, so keep the set
  narrow.
