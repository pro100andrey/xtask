# Publishing to pub

`pubPublish` publishes a package and does not report success until the
registry serves it:

```dart
exitCode = await runXtask(args, verbs: {
  'publish': pubPublish(const PubPackage('packages/my_pkg')),
});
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
- that every file `dart pub publish --dry-run` lists is one git tracks — a
  `.pubignore` stops pub reading the `.gitignore` beside it, and pub never
  reads `.git/info/exclude`, so a file git ignores can be in the archive
  without `git status` showing it. Git is asked in the package, so a package
  that is a submodule is read from its own repository, and a tracked link to
  a directory covers the files pub lists under it;
- that the registry does not already serve the version, and could be asked;
- where `tag:` is set, that the tag can be made as asked — the pattern has
  `{{version}}` and names a tag git takes, `remote:` does not start with `-`,
  the changelog path stays inside the package (with `requireChangelog: false`
  too), a prerelease is not to be marked `latest` — and that no tag of that
  name is here at another commit. The remote itself is not asked before the
  upload.

## Publishing only what was bumped

A task that publishes every package of a repository, where a release bumps
only some, takes `alreadyServed: AlreadyServed.skip`:

```dart
'publish-my-pkg': pubPublish(
  const PubPackage('packages/my_pkg', alreadyServed: AlreadyServed.skip),
),
```

A version the registry already serves is then `⊘` and `0` rather than a
refusal, and is asked about first: a package nobody bumped is not held to a
clean tree or a changelog naming its version. A registry that cannot be asked
is still a refusal.

## The upload and the wait

Then `dart pub publish --force` in the package, and a bounded wait,
`registryWaits`, until the registry lists the version: ten minutes, the time
pub.dev itself says a new version may take, looked for every half minute and
then every minute. The wait is one line, `waiting until … serves …`, and its
end; a registry that cannot be asked is said once for each new reason. The
registry is where pub uploads: the `publish_to:` URL, or `PUB_HOSTED_URL`, or
pub.dev, asked through pub's API without a credential. A private registry that
requires credentials takes a custom `probe:` (or `probeFor: pubGetProbe`, which
resolves in a temporary scratch `PUB_CACHE` via `dart pub get --no-offline` using
Dart's stored pub tokens).

The wait is there for what runs next: a package that depends on the version
just uploaded resolves against the registry. Where nothing does,
`waitUntilServed: false` ends the publish at the upload, with a `0`.
`needsUnserved` says which it is: whether one of the manifests of the
packages published beside it needs a version the registry does not serve yet.

## Checking readiness

`pubReady` (and `checkPubReady` / `inspectPubPackage`) checks packages before a
release without uploading anything: required `pubspec.yaml` fields (`name`,
semver `version`, `description`, `environment.sdk`, and no `publish_to: none`),
hosted dependencies (rejecting `path:` / `git:` entries and non-empty
`dependency_overrides:`), non-empty `README.md`, a license file, a changelog
entry naming the version, and optionally `pub publish --dry-run`.

## Publishing a workspace

`pubPublishWorkspace` (and `publishWorkspace`, configured via
`WorkspacePublishOptions`) orders publishable workspace packages topologically
using `workspacePublishOrder` (`publish_to: none` packages skipped by default).
Every publishable manifest is pre-validated before the first upload, packages
that later packages depend on wait until the registry serves them, and a failure
after at least one package was uploaded answers `4`
(`ExitCode.continuationFailed`).

```dart
'publish-ws': pubPublishWorkspace(
  packages: const ['packages/core', 'packages/cli'],
  options: const WorkspacePublishOptions(
    tag: releaseTagPattern,
    alreadyServed: AlreadyServed.skip,
  ),
  probeFor: pubGetProbe,
),
```

When `packages:` is configured in Dart, extra `--` arguments on the CLI are
refused with `2`; leave `packages:` unset to pass package directories after `--`.

## Tagging what went out

`tag:` names the tag a version gets once it is uploaded, `{{name}}` and
`{{version}}` in it, as pub.dev's publishing from GitHub Actions names them:
`releaseTagPattern`, `{{name}}-v{{version}}`, where a repository publishes
several packages on their own, or `v{{version}}` where it has one. `remote:`,
`prerelease:`, and `latest:` on `PubPackage` (or `WorkspacePublishOptions`)
customize the push target and GitHub release flags.

```dart
'publish-my-pkg': pubPublish(
  const PubPackage(
    'packages/my_pkg',
    alreadyServed: AlreadyServed.skip,
    tag: releaseTagPattern,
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
`tagRelease` also accept `prerelease:` and `latest:` overrides, and fail before
tagging if both resolve true. Only a version this publish uploaded is tagged:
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
Where the publish pushes to another `remote:`, give `pubTagRelease` the same.

```yaml
version: 1

tasks:
  tag-release:
    desc: 'tag a published version: -- <package> [<commit>]'
    do: tag-release
```

## Exit codes

Three endings. Nothing was uploaded: `2` where the request or manifest is
invalid (empty target list, invalid changelog/directory path, conflicting flags,
missing/malformed `pubspec.yaml`, no name or version, `publish_to: none`,
invalid `commit`/`remote`/`tag` in `tagRelease`), `1` for any other refusal.
Uploaded and served (or tag + release created): `0`. Uploaded, and the
registry has not served it in time, or its tag or GitHub release could not be
made after uploading/pushing: `4`. Pub answering other than `0` is not proof
that nothing went up, so the registry is asked once then: serving the version
is a `0`. Not serving it is a `1` only after pub's `65`, its refusal before
the upload (validation, credentials); after any other failure, and where the
registry does not answer, it is a `4` — it may have been uploaded. The upload is not undone, and a pipeline must
not read that as a failed publish — the registry will not take the version
again.

Note for unit tests: because `tagRelease` passes release notes via stdin,
hand-built `VerbContext` instances in tests must supply `collectWith:` rather
than `collect:`.

## On Windows

Nothing differs: `git` and `dart` are started by the engine as any `run:`
body's program is.

## As functions

`publishToPub` is the same as a function, and so is `tagRelease`.
