# Publishing to pub

`pubPublish` publishes a package and does not report success until the
registry serves it. The pub it runs is `flutter pub` for a package that takes
anything from the Flutter SDK (`sdk: flutter` in `dependencies` or
`dev_dependencies`), and `dart pub` otherwise:

```dart
exitCode = await runXtask(
  args,
  verbs: {'publish': pubPublish(const PubPackage('packages/my_pkg'))},
);
```

```yaml
version: 1

tasks:
  check:
    desc: the checks a release needs
    run: [dart, analyze, --fatal-infos]

  publish:
    desc: publish my_pkg to pub.dev and wait until it is served
    needs: [check]
    do: publish
```

## What it checks before the upload

An upload cannot be taken back, and a version cannot be uploaded twice, so
before it the verb checks:

- that the `pubspec.yaml` names the package and its version and does not say
  `publish_to: none`;
- that `CHANGELOG.md` names the version in a heading (`## 1.2.0`,
  `## [1.2.0] - 2026-10-23`, `# v1.2.0`) unless `requireChangelog: false` is
  passed — pub.dev shows, for each version, the changelog it was uploaded with;
- that `git status` shows the package matching HEAD, untracked files
  included — pub packs the directory, not the index;
- that every file `pub publish --dry-run` lists is one git tracks — a
  `.pubignore` stops pub reading the `.gitignore` beside it, and pub never
  reads `.git/info/exclude`, so a file git ignores can be in the archive
  without `git status` showing it. Git is asked in the package, so a package
  that is a submodule is read from its own repository, and a tracked link to
  a directory covers the files pub lists under it;
- that the registry does not already serve the version, and could be asked;
- where `tag:` is set, that the tag can be made as asked — the pattern has
  `{{version}}` and names a tag git takes, the `remote` does not start with `-`,
  the changelog path stays inside the package (with `requireChangelog: false`
  too), a prerelease is not to be marked `latest` — and that no tag of that
  name is here at another commit. The remote itself is not asked before the
  upload.

`pubPublish` takes no argument after `--`: one is refused with `2`, so a
`--dry-run` written there does not publish. The engine's own `--dry-run`, before
the task's name, plans and runs nothing.

## Publishing only what was bumped

A task that publishes every package of a repository, where a release bumps
only some, takes `PublishPolicy(alreadyServed: AlreadyServed.skip)`:

```dart
'publish-my-pkg': pubPublish(
  const PubPackage(
    'packages/my_pkg',
    policy: PublishPolicy(alreadyServed: AlreadyServed.skip),
  ),
),
```

A version the registry already serves is then `⊘` and `0` rather than a
refusal, and is asked about first: a package nobody bumped is not held to a
clean tree or a changelog naming its version. A registry that cannot be asked
is still a refusal.

## The upload and the wait

Then `pub publish --force` in the package, and a bounded wait,
`registryWaits`, until the registry lists the version: ten minutes, the time
pub.dev itself says a new version may take, looked for every half minute and
then every minute. The wait is one line, `waiting until … serves …`, and its
end; a registry that cannot be asked is said once for each new reason. The
registry is where pub uploads: the `publish_to:` URL, or `PUB_HOSTED_URL`, or
pub.dev, asked through pub's API without a credential. A private registry that
requires credentials takes `PublishPolicy(probe: pubGetProbe)`, which resolves
in a temporary scratch `PUB_CACHE` via `dart pub get --no-offline` using Dart's
stored pub tokens, or a probe of the project's own.

The wait is there for what runs next: a package that depends on the version
just uploaded resolves against the registry. Where nothing does,
`waitUntilServed: false` ends the publish at the upload, with a `0`.
`needsUnserved` says which it is: whether one of the manifests of the
packages published beside it needs a version the registry does not serve yet.

## The settings of a publish

`pubPublish` takes a `PubPackage` — the package's directory, `policy:`,
`waitUntilServed:` and `tag:` — and `pubPublishWorkspace` takes
`WorkspacePublishOptions`: `policy:`, `tag:`, `waitForLeaves:` and
`skipPrivate:`.

| setting | default | what it does |
| --- | --- | --- |
| `policy` | `PublishPolicy()` | how a publish goes (the next table) |
| `tag` | none | the `ReleaseTag` an uploaded version gets ([below](#tagging-what-went-out)) |
| `waitUntilServed` | `true` | `PubPackage` only: wait for the registry before answering `0` |
| `waitForLeaves` | `false` | workspace only: wait also for a package nothing later needs the new version of |
| `skipPrivate` | `true` | workspace only: leave out a `publish_to: none` package rather than refuse it |

One `PublishPolicy` serves one package, or every package of a workspace:

| `PublishPolicy` | default | what it does |
| --- | --- | --- |
| `changelog` | `CHANGELOG.md` | the changelog, from the package's directory |
| `requireChangelog` | `true` | refuse a version the changelog does not name |
| `alreadyServed` | `pubPublish`: `refuse`; workspace: `skip` | what a version the registry already serves comes to |
| `probe` | `askRegistry` | what asks the registry what it serves |
| `waits` | `registryWaits` | the pauses before each look at the registry; the wait lasts their sum at most |
| `pause` | the clock | what waits out each pause, for a test |

A `ReleaseTag`:

| `ReleaseTag` | default | what it does |
| --- | --- | --- |
| `pattern` | `releaseTagPattern` | the tag's name, `{{name}}` and `{{version}}` in it |
| `remote` | `origin` | where the tag is pushed |
| `prerelease` | from the version: `true` for `1.2.0-dev.1` | marks the GitHub release as a prerelease |
| `latest` | left to GitHub | marks the GitHub release as the latest, or not |

## Checking readiness

`pubReady` checks packages before a release and uploads nothing:

```dart
exitCode = await runXtask(
  args,
  verbs: {
    'ready': pubReady(
      options: const PubReadyOptions(requireChangelogVersion: false),
    ),
  },
);
```

```yaml
version: 1

sets:
  packages:
    include: [packages/*]
    containing: [pubspec.yaml]

tasks:
  ready:
    desc: every package is ready to publish
    each: packages
    in: $each
    do: ready
```

Of each package it asks that `pubspec.yaml` has a `name` pub takes, a SemVer
`version`, a `description`, an `environment.sdk` constraint, no
`publish_to: none`, and a `publish_to:` that, where there is one, is an
`http` or `https` URL. `PubReadyOptions` turns the rest off:

| flag | default | asks for |
| --- | --- | --- |
| `requireReadme` | `true` | a `README.md` that is not empty |
| `requireLicense` | `true` | a `LICENSE`, `LICENSE.md` or `LICENSE.txt` that is not empty |
| `requireChangelog` | `true` | a changelog that is not empty; `changelog:` names another than `CHANGELOG.md` |
| `requireChangelogVersion` | `true` | a heading of the changelog naming the version; not asked without `requireChangelog` |
| `checkHostedDependencies` | `true` | no `path:` or `git:` under `dependencies:`, and no `dependency_overrides:` |
| `runDryRun` | `true` | `pub publish --dry-run` answering `0`, run where the checks above pass |

A dry run answers `65` for a warning too — an uncommitted file is one — so a
warning fails the check.

The packages are those `pubReady(packages:)` names, else those after `--`, else
the member under `each:`, else the task's directory. Every package is checked
and every finding listed. The answer is `0` where all are ready, `1` where one
is not, and `2` for an empty list, a flag after `--`, or any `--` argument
where `packages:` is set. `checkPubReady` is the same as a function, and
`inspectPubPackage` returns one package's findings, without the dry run.

## Publishing a workspace

`pubPublishWorkspace` (and `publishWorkspace`, configured via
`WorkspacePublishOptions`) publishes several packages, each after those of the
list it has under `dependencies:` (`workspacePublishOrder`). A version the
registry already serves is skipped unless the policy's `alreadyServed` says
otherwise, and a package is waited for until the registry serves it where
another of the list needs that new version: one whose constraint a version
served already satisfies resolves without it (`needsUnserved`). The first
failure stops the run, so nothing that depends on the failed package is
uploaded.

Every manifest is read before the first upload, and nothing is uploaded, with
`2`, for an empty list, a directory outside the repository or without a
readable `pubspec.yaml`, a package without a name or a valid version, a name
listed twice, or a dependency cycle. Once a package is uploaded, a later
failure answers `4` (`ExitCode.continuationFailed`) and names what was
uploaded and what was not.

```dart
'publish-ws': pubPublishWorkspace(
  packages: const ['packages/core', 'packages/cli'],
  options: const WorkspacePublishOptions(
    policy: PublishPolicy(probe: pubGetProbe),
    tag: ReleaseTag(),
  ),
),
```

The packages are found as `pubReady`'s are: those `packages:` names, else those
after `--`, else the member under `each:`, else the task's directory. With
`packages:` configured in Dart, `--` arguments are refused with `2`, and so is a
flag. A package found as the member or the task's directory that says
`publish_to: none` is refused with `2` rather than skipped, since there would be
nothing else to publish.

## Tagging what went out

`tag:` takes a `ReleaseTag`, the tag a version gets once it is uploaded. Its
`pattern` has `{{name}}` and `{{version}}` in it, as pub.dev's publishing from
GitHub Actions names them: `releaseTagPattern`, `{{name}}-v{{version}}`, the
default, where a repository publishes several packages on their own, or
`v{{version}}` where it has one. `remote`, `prerelease` and `latest` are the
push target and the GitHub release flags.

```dart
'publish-my-pkg': pubPublish(
  const PubPackage(
    'packages/my_pkg',
    policy: PublishPolicy(alreadyServed: AlreadyServed.skip),
    tag: ReleaseTag(),
  ),
),
'tag-release': pubTagRelease(),
```

The tag is annotated, `my_pkg 1.2.0`, at the commit that was HEAD when the
checks before the upload found the package matching it, though HEAD may have
moved by the time the registry serves the version, and pushed to `remote` (`origin` by
default); with `gh` on the PATH the tag gets a GitHub release too, titled the
same, its notes the changelog's entry for the version passed via `--notes-file
-` on stdin (unless `requireChangelog: false`). `pubTagRelease` and
`tagRelease` take the same `tag:`, and fail before tagging if `prerelease` and
`latest` both resolve true. Only a version this publish uploaded is tagged:
one the registry served already may have gone out from an older commit. A tag
that cannot be made, or a `gh release create` failure after the tag was pushed,
is a `4` (`ExitCode.continuationFailed`), as the upload / pushed tag stands. A
run stopped after the upload says that the version is out and what to give
`pubTagRelease`: run again, the publish would not tag it.

`pubTagRelease` tags a version published before, or one whose tag failed:
its arguments are the package and the commit it went out from (HEAD where
none is given), the version and the notes being that commit's. Run again, it
makes only what is missing; a tag already at another commit, here or on the
remote, is a refusal, since a tag is not moved under whoever fetched it.
Where the publish has a `tag:` other than `const ReleaseTag()`, give
`pubTagRelease` the same.

```yaml
version: 1

tasks:
  tag-release:
    desc: 'tag a published version: -- <package> [<commit>]'
    do: tag-release
```

## Exit codes

Three endings. Nothing was uploaded: `2` where the request or manifest is
invalid (empty target list, invalid changelog/directory path, conflicting
flags, missing/malformed `pubspec.yaml`, no name or version, `publish_to:
none`, invalid `commit`/`remote`/`tag` in `tagRelease`), `1` for any other
refusal. Uploaded and served (or tag + release created): `0`. Uploaded, and
the registry has not served it in time, or its tag or GitHub release could not
be made after uploading/pushing: `4`. A run stopped by Ctrl-C answers `130`,
and one stopped by `SIGTERM` `143`, before the upload or after it, so the code
does not say whether the version is out: the output does. The verb itself, and
`publishToPub`, return `1` then. Pub answering other than `0` is not proof
that nothing went up, so the registry is asked once then: serving the version
is a `0`. Not serving it is a `1` only after pub's `65`, its refusal before
the upload (validation, credentials); after any other failure, and where the
registry does not answer, it is a `4` — it may have been uploaded. The upload
is not undone, and a pipeline must not read that as a failed publish — the
registry will not take the version again.

Note for unit tests: because `tagRelease` passes release notes via stdin,
hand-built `VerbContext` instances in tests must supply `collectWith:` rather
than `collect:`.

## On Windows

Nothing differs: `git`, `dart` and `flutter` are started by the engine as any
`run:` body's program is.

## As functions

`publishToPub` is the same as a function, and so is `tagRelease`.
