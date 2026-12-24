# Changelog

## Unreleased

### Added

- `PublishPolicy` and `ReleaseTag` (below), and `ReleaseTag.refusal`, which
  says why a version cannot be tagged and released as asked.
- `tag:` on `pubTagRelease` and `tagRelease` carries the remote too, so a tag
  that failed for a remote other than `origin` can be made there.

### Changed

- **Breaking:** how a publish goes is one `PublishPolicy`, the same for one
  package and a workspace. `changelog:`, `requireChangelog:`, `alreadyServed:`
  and `waits:` move from `PubPackage` and `WorkspacePublishOptions` into it:

  ```dart
  // 0.3.0
  PubPackage('p', alreadyServed: AlreadyServed.skip, waits: waits)
  // now
  PubPackage(
    'p',
    policy: PublishPolicy(alreadyServed: AlreadyServed.skip, waits: waits),
  )
  ```

  `PubPackage` keeps `directory`, `waitUntilServed:` and `tag:`;
  `WorkspacePublishOptions` keeps `waitForLeaves:`, `skipPrivate:` and `tag:`.
  A policy without `alreadyServed` still means a refusal for one package and a
  skip for a workspace.
- **Breaking:** `probe:` and `pause:` of `pubPublish`, `publishToPub`,
  `pubPublishWorkspace` and `publishWorkspace` move into the policy:
  `pubPublish(package, probe: p, pause: w)` is
  `pubPublish(PubPackage('p', policy: PublishPolicy(probe: p, pause: w)))`, and
  for a workspace `options: WorkspacePublishOptions(policy: PublishPolicy(
  probe: p, pause: w))`.
- **Breaking:** a `RegistryProbe` is handed the `VerbContext` first:
  `(registry, package) async {...}` is now
  `(context, registry, package) async {...}`, and `askRegistry(registry, name)`
  is `askRegistry(context, registry, name)`.
- **Breaking:** `probeFor:` is gone, and `pubGetProbe` is itself a probe:
  `probeFor: pubGetProbe` is `PublishPolicy(probe: pubGetProbe)`. With
  settings, `pubGetProbe(context, timeout: t)` as a value is
  `(context, registry, package) =>
  pubGetProbe(context, registry, package, timeout: t)`.
- **Breaking:** the four tag settings are one `ReleaseTag`. On `PubPackage` and
  `WorkspacePublishOptions`, `tag: pattern, remote: r, prerelease: x, latest: y`
  is `tag: ReleaseTag(pattern: pattern, remote: r, prerelease: x, latest: y)`,
  and `tag: releaseTagPattern` alone is `tag: ReleaseTag()`. On `pubTagRelease`
  and `tagRelease`, `pattern:`, `remote:`, `prerelease:` and `latest:` move into
  `tag: ReleaseTag(...)`.
- `pubPublishWorkspace` and `publishWorkspace` wait for a package only where
  another of the list needs the version uploaded (`needsUnserved`). One whose
  constraint a version served already satisfies is no longer waited for, up to
  ten minutes for nothing; `waitForLeaves: true` waits for every package.

- **Breaking:** a request that is wrong before anything runs answers `2`
  everywhere, where some verbs answered `1`: `vsCodeInstall`,
  `vsCodeUninstall` and `vsCodeProfiles` for a `package.json` that is missing,
  unreadable, not JSON or without `publisher`, `name` or `version`, and
  `vsCodeInstall` and `vsCodeUninstall` for an argument other than
  `--profile <name>`; `linuxAppInstall` for an icon that would go outside the
  theme; `cliInstall` for a `forbiddenLibraries:` naming a bundle that is not
  in `bundles:`. A script that tested for `1` there is to test for `2`.
- **Breaking:** `linuxAppInstall`, `linuxAppUninstall`, `cliInstall`,
  `cliUninstall`, `vsCodeProfiles` and `pubPublish` refuse (`2`) any argument
  after `--`, which they used to ignore. Take it out of `args:` or off the
  command line. A verb of your own that calls one of them with a context that
  has arguments of its own is refused too; `installCli`, `uninstallCli` and
  `publishToPub` take any context.
- `pubPublishWorkspace` without `packages:` and with nothing after `--` no
  longer refuses: as `pubReady` does, it takes the member under `each:`, else
  the task's directory, so `ready` and `publish` name their packages the same
  way. A package found so that says `publish_to: none` is refused (`2`).

### Deprecated

- `assertFilesUnchanged`, `snapshotFiles`, `diffSnapshots`, `sha256Bytes`,
  `sha256Hex`, `FileSnapshot` and `SnapshotDiff`; the next minor version
  removes them. Name the files in a set and give the task `unchanged: <set>`,
  which the engine compares byte for byte. It differs: it compares from the
  start of the run to the end of the task rather than around one call, neither
  follows nor compares a symbolic link, and takes no `hint:`
  ([doc/versions.md](doc/versions.md#files-a-task-must-leave-as-they-are)).

Names that are the package's own workings are deprecated, and the next minor
version removes them: `servedVersions`, `publishedFiles`, `uncommittedRefusal`
and `untrackedRefusal` (`pubPublish` and `publishToPub` do this);
`profileArgs`, `installedVersion`, `readProfileNames`, `vsCodeUserDir`,
`ProfileNames` and `VsCodeManifest` (`vsCodeInstall`, `vsCodeUninstall` and
`vsCodeProfiles` do this); `markDirectory`, `ownerMark`, `notALink`,
`pointLink`, `installedDesktopEntry` and `missingFromBundle` (`linuxAppInstall`
and `cliInstall` do this). Nothing replaces one used on its own: copy what you
need into your project.

### Fixed

- `linuxAppUninstall` that cannot remove a file answers `1`, naming it, instead
  of throwing a `FileSystemException`.
- `linuxAppInstall` refuses (`2`, before anything is written) a `contents:`
  that leaves out the executable, instead of answering `0` with a link on
  `PATH` that leads nowhere.
- A publish naming a `tag` tags the commit it checked the package against,
  not whatever HEAD is once the registry serves the version.
- What `tagRelease` would refuse the tag for after the upload — a pattern
  without `{{version}}` or giving a name git does not take, a `remote` or
  changelog path it refuses, `latest` on a prerelease, a local tag of that
  name at another commit — now refuses before the upload (`2`, or `1` for the
  tag).
- A publish stopped during or after its upload says whether the version is
  out, and what to give `pubTagRelease`.
- `replaceDirectory`, and so `linuxAppInstall`, no longer deletes a
  `<dir>.old` or `<dir>.new` beside the installed directory, marked or not. It
  now works through `<dir>.xtask_kit-new-<time>` and
  `<dir>.xtask_kit-old-<time>` and clears only what an install of the same
  owner left there; a `.old` or `.new` carrying the mark, which an earlier
  version may have left, is named for you to remove. A leftover that cannot be
  removed no longer refuses the install.
- `linuxAppInstall` answers `1`, naming the file and saying the app is
  installed only in part, instead of throwing a `FileSystemException` when the
  link, the menu entry or an icon cannot be written after the app's directory
  was replaced.
- A `version:` with whitespace around it (`version: "1.2.0 "`), which pub
  refuses, is now refused (`2`) by `verifyVersions`, `bumpVersions`,
  `applyVersionBump`, `publishToPub` and `tagRelease` as it already was by
  `pubReady` and `publishWorkspace`.
- A relative bump (`bumpVersions`, `applyVersionBump`, `parseNextVersion`,
  `nextVersion`) no longer drops the build number: an integer one is counted
  up (`1.2.3+45` to `1.2.4+46`), and any other is refused (`2`, or a
  `FormatException`) with a request to name the version explicitly.

## 0.3.0

### Added

- `pubReady` / `checkPubReady` / `inspectPubPackage` (`PubReadyOptions`,
  `PubReadyIssue`): pre-release package readiness checks (`pubspec.yaml`
  fields, hosted dependency check, `README.md`, license file, changelog, and
  `pub publish --dry-run`).
- `pubPublishWorkspace` / `publishWorkspace` / `workspacePublishOrder`
  (`WorkspacePublishOptions`): dependency-ordered multi-package publishing with
  registry wait handling for downstream dependencies.
- `pubGetProbe`: `RegistryProbe` resolving packages in a scratch `PUB_CACHE` via
  `dart pub get --no-offline` for authenticated private hosted registries.
- `checkVersions` / `bumpVersions` (`verifyVersions`, `applyVersionBump`,
  `updatePubspecVersion`, `nextVersion`, `parseNextVersion`, `VersionBump`,
  `VersionFile`): synchronized SemVer verification and bumping, with the files
  already written put back where a later one cannot be.
- `assertFilesUnchanged` / `snapshotFiles` / `diffSnapshots` /
  `sha256Bytes` / `sha256Hex` (`FileSnapshot`, `SnapshotDiff`): pure-Dart
  streaming FIPS 180-4 SHA-256 snapshot and file drift detection.
- `requireChangelog` on `PubPackage`, `pubTagRelease`, and `tagRelease`;
  `remote`, `prerelease`, and `latest` overrides on `PubPackage` and
  `tagRelease`.

### Changed

- **Test migration note:** `tagRelease` now passes release notes over stdin
  (`--notes-file -`) rather than `--notes`, so downstream unit tests calling
  `tagRelease` / `pubPublish(tag: ...)` must provide `collectWith:` instead of
  `collect:` on hand-built `VerbContext` instances.
- Empty package target lists in `publishWorkspace`, `checkPubReady`,
  `verifyVersions`, and `applyVersionBump` answer `ExitCode.invalidFile` (`2`);
  `pubPublishWorkspace(packages: ...)` and `pubReady(packages: ...)` reject
  unexpected `--` arguments with `ExitCode.invalidFile` (`2`).
- `publishWorkspace` pre-validates all publishable manifests and answers
  `ExitCode.continuationFailed` (`4`) if a package fails after an earlier
  package was uploaded.
- `runBashScript`, `vsCodeInstall`, and `vsCodeUninstall` map non-zero child
  exit codes cleanly and warn on corrupt VS Code `storage.json`; `tagRelease`
  returns `ExitCode.continuationFailed` (`4`) if `gh release create` fails
  after pushing a tag.
- Windows CLI installs check shared libraries in `~/.local/lib`, preserve
  DLLs still used by sibling installs, and retire removed DLLs on upgrade.

## 0.2.0

### Added

- `tag:` on `PubPackage`: a version uploaded is tagged — `{{name}}` and
  `{{version}}` in the pattern, `releaseTagPattern` (`{{name}}-v{{version}}`)
  where a repository publishes several packages — at HEAD, the tag pushed,
  and released on GitHub with its changelog entry where `gh` is on the PATH.
  A tag that cannot be made is a `4`: the upload stands.
- `pubTagRelease` and `tagRelease`: a version published before tagged at the
  commit it went out from, the same way; run again, only what is missing is
  made, and a tag at another commit is a refusal.
- `releaseTag` and `changelogEntry`: a tag of a pattern, and what a
  changelog says under a version's heading.
- `waitUntilServed:` on `PubPackage`: false ends a publish at the upload,
  answering `0` without waiting for the registry to serve the version — for
  a package nothing published after it depends on.
- `needsUnserved`: whether one of a set of manifests depends on a package
  with a constraint no version the registry serves allows — so that a
  publish of it is to be waited for. Dev dependencies, and dependencies by
  `path:`, `git:` or `sdk:`, do not count.

### Changed

- A publish waits up to ten minutes for the registry to serve what it
  uploaded, the time pub.dev says a new version may take, rather than three
  and a half: pub.dev was seen to take all of that. It first looks after
  half a minute, and then every half minute and every minute, rather than
  at once and every few seconds.
- The wait is one line and its end, rather than a line for each look that
  found nothing; a registry that cannot be asked is said once for each new
  reason.

## 0.1.1

### Added

- `adopt:` on `LinuxApp` and `DartCli`, an `EarlierInstall`: what shows an
  installed directory without the `.xtask_kit` mark to be the project's own
  install from before it used this package — a command on `PATH` linking into
  it, or a file only that install wrote. Such a directory is replaced and
  removed like a marked one, so the first install after the move no longer
  refuses it; without the evidence it is refused as before, and so is one
  whose mark names another owner. `notOurDirectory` and `replaceDirectory`
  take the same evidence.
- `forbiddenLibraries:` on `DartCli`: native libraries a bundle must not
  carry, by bundle; the install refuses one that does before copying.
- `afterInstall:` and `beforeUninstall:` on `DartCli`, each a `CliStep` run
  with the `CliPlaces` the tool is installed to: a project's own step after a
  successful install, answering for it, and before an uninstall removes
  anything, stopping it where it fails.
- `uninstallCliWithOutcome` and `Uninstalled`: what a CLI uninstall came to
  — `removed`, `nothing` or `foreign` — which its exit code, `0` for all
  three, does not say; and `afterUninstall:` on `DartCli`, a
  `CliUninstallStep` run after an uninstall that answered `0`, handed that
  outcome. An uninstall with nothing to remove now says so rather than
  `✓ removed`.
- `findBash(context)`: the bash the `bash` verb runs a script under — `bash`
  off Windows, Git's on it — found from a verb's context, for a verb that
  starts bash itself, without handing `findGitBash` its lookups by hand.
- `foreignRetired: ForeignRetired.leave` on `DartCli`: a file under a
  `retired:` name the install did not lay down is left, with a warning,
  rather than refusing the install, which stays the default.
- `alreadyServed: AlreadyServed.skip` on `PubPackage`: a version the
  registry already serves is skipped, `⊘` and `0`, rather than refused, so
  one task can publish every package of a repository and upload only those
  that were bumped. The refusal stays the default.

### Fixed

- An uninstall stopped part-way — a file in the installed directory that
  would not go — no longer leaves what is left of the directory unmarked, and
  so refused by the next uninstall as somebody else's: the `.xtask_kit` mark
  is deleted last, for `cliUninstall` and `linuxAppUninstall` alike.

## 0.1.0

### Added

- `linuxAppInstall` and `linuxAppUninstall`: a built Linux app installed for
  the person running it under `~/.local`, linked onto `PATH`, with its menu
  entry and icons — described by a `LinuxApp`, whose icons are an `IconTree`
  or `IconFiles`. A link at `~/.local/bin/<binary>` that leads anywhere but
  the app's own directory is refused by the install and left by the uninstall,
  and so is a `~/.local/lib/<binary>` without the install's mark — the
  uninstall then removing nothing, menu entry and icons included.
- `cliInstall` and `cliUninstall`, with `installCli` and `uninstallCli` as
  functions: the bundles `dart build cli` leaves, installed into one `bin/`
  and `lib/` under `~/.local/share` with each command on `PATH` — a link, or
  on Windows a copy, with what a running process holds moved aside rather
  than failed on. Copied beside the earlier install and swapped in; a file on
  `PATH` the install did not lay down is refused rather than replaced, and so
  is a `~/.local/share/<name>` without the install's mark, which the uninstall
  leaves whole.
  `conflictingLibraries` is the check that two bundles can share one `lib/`;
  executables of one name are checked the same way.
- `replaceDirectory`, `notOurDirectory`, `markDirectory`, `ownerMark`,
  `notALink`, `notOurLink` and `pointLink`, which the install is made of: an
  installed directory replaced whole, and only where it carries the
  install's mark (`.xtask_kit`, naming its owner); a link replaced only where
  it is one and leads into the install's own directory.
- `onPathLine`: whether the command just installed is the one `PATH` finds,
  something else is, or nothing is — on Windows by every extension `PATHEXT`
  names.
- `homeOf` and `dataHome`.
- `vsCodeInstall`, `vsCodeUninstall` and `vsCodeProfiles`: a project's own VS
  Code extension, built as a VSIX, installed into the profile `PROFILE` or
  `--profile` names — checked against VS Code's profiles first, since
  `code --profile` creates a missing one empty. `installVsCodeExtension` and
  `uninstallVsCodeExtension` as functions.
- `bashScript()`: a project's shell script run under bash — on Windows Git's
  bash, never WSL's launcher (`findGitBash`, `runBashScript`).
- `packageTests()`: `flutter test` or `dart test` in each package, by whether
  its pubspec takes anything from the Flutter SDK; a package without `test/` is
  skipped, and a runner not on `PATH` answers `3` (`runPackageTests`,
  `usesFlutter`). The runner's code is translated, not flattened: a refused
  command line or configuration is `2`, a suite the run stopped `130`, a
  runner killed by a signal `128` and the signal, a failure `1` — and so is a
  filter that chose no test, unless the verb was registered with
  `allowNoTests: true`.
- `pubPublish` and `publishToPub`: a package published to pub after checking
  that the registry does not serve the version yet, the changelog names it,
  the package matches HEAD and git tracks every file pub would upload
  (`publishedFiles`, `untrackedRefusal`); then a wait until the registry
  serves it, answering `4` where the upload happened and the registry has not
  caught up, or where pub failed other than by refusing (`65`) and the
  registry does not show whether it went up. Git is asked from the package,
  so a submodule package and a committed link to a directory publish.
  The registry is pub's: `publish_to:`, `PUB_HOSTED_URL`, pub.dev.
