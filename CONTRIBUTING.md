# Contributing

| To change | Package |
| --- | --- |
| The `xtask.yaml` format, running tasks, the command line | [`packages/xtask`](packages/xtask/README.md), the engine |
| A verb many projects need: install, versions, publish to pub | [`packages/xtask_kit`](packages/xtask_kit/README.md) |
| Building, signing and uploading apps to stores | [`packages/xtask_ship`](packages/xtask_ship/README.md) |

## Where in the package

Engine, `packages/xtask/lib/src`:

- A run starts at `runXtask` (`lib/xtask.dart`), then `cli.dart`. `request.dart`
  is the command line, `parse.dart` and `validate.dart` read and check the file.
- `graph.dart` plans, `exec.dart` runs the plan, `bodies.dart` says what a task
  comes to, `report.dart` and `report/` print.
- A verb is handed the context built in `verb_host.dart`. Processes start in
  `process.dart` (the hand-over to a project's entry, in `project_entry.dart`).

Kit, `packages/xtask_kit/lib/src`: verbs start programs through their
`VerbContext`.

- Releases: `publish.dart`, `release_tag.dart`, `pub_ready.dart`,
  `versions.dart`. Installing: `linux_app.dart`, `cli.dart`, `vscode.dart`.
  Scripts and checks: `bash.dart`, `package_tests.dart`, `drift.dart`.

Ship, `packages/xtask_ship/lib/src`:

- `android/`, `windows/`: build and sign. `apple/`: build, signing,
  notarization, App Store Connect access and provisioning.
- `app_store/` (upload, TestFlight, release), `google_play/`,
  `microsoft_store/`, `direct_release/` (files on GitHub).
- `certs/`: the three certificate verbs, over `vault/` and `crypto/`. `zip/`.
- `common/`: what every platform uses; it imports no other directory. Verbs are
  made by `shipVerb`, tools are run by `process.dart`.

## What must hold

[`boundaries_test.dart`](packages/xtask/test/boundaries_test.dart) reads the
engine's `lib/`, `bin/` and `example/`:

- Only `terminal_writer.dart` and `bin/xtask.dart` write to the terminal, and
  `process.dart` only flushes it, before a child writes. Elsewhere take a `log`
  callback, so that output can be tested.
- No message cites a section number, and nothing names `xtask.md`: the reader
  has no such document.
- No exit code is a literal number: name it from `ExitCode`.

A behaviour change in a published package needs a `CHANGELOG.md` entry, under
`## Unreleased` if the top version is already tagged.

## Checks

```shell
dart run :xtask check       # format, analyze, each package's tests
dart run :xtask releasable  # dart pub publish --dry-run in each package
```

`releasable` needs a clean tree: pub exits 65 while a checked-in file is
modified. CI runs `check` on Linux, macOS and Windows, `releasable` on Linux.

## Release (maintainer)

1. Set `version:`, and head the `CHANGELOG.md` entry with it. The engine repeats
   the version in `lib/src/version.dart`.
2. A package that needs the new version of another gets its constraint raised.
   `publish` reads the order from the manifests, and waits for pub.dev to serve
   a version before uploading what needs it.
3. Merge, wait for CI to pass on `main`, and run `dart run :xtask publish` there.

`publish` uploads each package whose version pub.dev does not serve yet, and
refuses one that differs from HEAD. Then it tags `<name>-v<version>`, pushes the
tag and, with `gh` on the PATH, makes the GitHub release.

If it stops half way, read the message: it says whether the version went up.

- Refused before the upload: fix the cause and run `publish` again. It skips
  the versions already served. The first failure stops the run; it names what
  was uploaded and what was not, and answers 4 once anything was.
- Uploaded, or exit 4: look at pub.dev. Running `publish` again never tags a
  served version, so make a missing tag or release with
  `dart run :xtask tag-release -- packages/<name> <commit>`, the commit that was
  published (HEAD if omitted). It is safe to repeat and never moves a tag.

## API contracts of ship

Tests check requests and faked answers against excerpts of the providers' APIs
in `packages/xtask_ship/test/fixtures/contracts/`; the checkers are in
`test/contracts/`. Refresh one when you call something new or the API changes:

- App Store Connect, Google Play: run `tool/contracts/asc/extract.dart` or
  `tool/contracts/play/extract.dart` from the package, on the downloaded
  specification. Its header says where from and how; a new operation also goes
  into the list in the script.
- Microsoft Store: edit `msstore/msstore_contract.json` by hand. Each entry
  names the documentation page it came from.
