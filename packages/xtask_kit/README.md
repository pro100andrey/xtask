# xtask_kit

Verbs for [`xtask`](https://pub.dev/packages/xtask) that projects otherwise
write again each.

A verb is a Dart function a project registers with `runXtask`. Some of them
turn out to be the same function in every project that has one — installing a
built Linux app under `~/.local` was written twice, line for line, before it
was written here. This package is those, configured with data and registered
like any verb of the project's own.

## Verbs

| Verb | What it does | Details |
| --- | --- | --- |
| `linuxAppInstall`, `linuxAppUninstall` | A built Linux app installed under `~/.local`, linked onto `PATH`, with its menu entry and icons. | [doc/linux-app.md](doc/linux-app.md) |
| `cliInstall`, `cliUninstall` | The bundles `dart build cli` leaves, installed with each command on `PATH`. | [doc/cli.md](doc/cli.md) |
| `vsCodeInstall`, `vsCodeUninstall`, `vsCodeProfiles` | A project's own VS Code extension installed into a profile that is checked to exist. | [doc/vscode.md](doc/vscode.md) |
| `bashScript` | A project's shell script run under bash — on Windows Git's bash, never WSL's launcher. | [doc/bash.md](doc/bash.md) |
| `packageTests` | One package's tests, with `flutter test` or `dart test` as its pubspec needs. | [doc/package-tests.md](doc/package-tests.md) |
| `pubPublish` | A package published to pub after the checks an upload needs, then waited for until the registry serves it. | [doc/publish.md](doc/publish.md) |
| `pubReady` | Pre-release checks (`pubspec.yaml`, README, license, changelog, hosted deps, `pub publish --dry-run`). | [doc/publish.md](doc/publish.md#checking-readiness) |
| `pubPublishWorkspace` | Dependency-ordered multi-package publishing (`askRegistry` by default; pass `PublishPolicy(probe: pubGetProbe)` for private registries). | [doc/publish.md](doc/publish.md#publishing-a-workspace) |
| `checkVersions`, `bumpVersions` | Synchronized version verification and bumping across workspace packages and extra files. | [doc/versions.md](doc/versions.md) |

### Helpers

- `pubGetProbe` — registry probe resolving packages in a scratch `PUB_CACHE` via `dart pub get --no-offline` (useful for authenticated private hosted registries).
- `PubPackage`, `PublishPolicy`, `ReleaseTag` — what a publish takes: the package, how it goes, and the tag an uploaded version gets.
- `workspacePublishOrder`, `publishWorkspace`, `WorkspacePublishOptions` — dependency-ordered workspace publishing functions and configuration.
- `checkPubReady`, `inspectPubPackage`, `PubReadyOptions`, `PubReadyIssue` — synchronous and verb-level pub release readiness checks.
- `verifyVersions`, `applyVersionBump`, `updatePubspecVersion`, `nextVersion`, `parseNextVersion`, `VersionBump`, `VersionFile` — SemVer verification, comment-preserving pubspec edits, and synchronized version bumps.
- `assertFilesUnchanged`, `snapshotFiles`, `diffSnapshots`, `sha256Bytes`, `sha256Hex`, `FileSnapshot`, `SnapshotDiff` — pure-Dart streaming SHA-256 snapshot and drift detection around an action.

## Quick start

In a Dart or Flutter project, add the engine and the kit where its
`pubspec.yaml` is:

```shell
dart pub add xtask xtask_kit
```

Here, installing the project's own Linux app. The verbs are registered in
`bin/xtask.dart`:

```dart
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

const app = LinuxApp(
  binary: 'myapp',
  applicationId: 'dev.example.myapp',
  bundle: 'build/linux/x64/release/bundle',
  desktopEntry: 'linux/packaging/dev.example.myapp.desktop',
  requires: ['lib/libapp.so'],
  icons: IconTree('linux/packaging/icons/hicolor'),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'install': linuxAppInstall(app),
      'uninstall': linuxAppUninstall(app),
    },
  );
}
```

`xtask.yaml`, beside `pubspec.yaml`, names them in `do:`:

```yaml
version: 1

tasks:
  build-linux:
    desc: build the release bundle
    run: [flutter, build, linux, --release]

  install:
    desc: install the app for you under ~/.local (Linux only)
    needs: [build-linux]
    do: install

  uninstall:
    desc: remove what install laid down
    do: uninstall
```

The menu entry and the icons are files your project provides, at the paths
above. Then:

```shell
dart run :xtask install     # build, then install
dart run :xtask uninstall
```

[Installing a Linux app](doc/linux-app.md) is what these two verbs do and take;
[Dart verbs](https://github.com/pro100andrey/xtask/blob/main/packages/xtask/doc/dart-verbs.md) is `bin/xtask.dart`, a verb of
your own and the installed `xtask` command.

## License

MIT — see [LICENSE](LICENSE).
