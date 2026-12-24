# xtask

A task runner whose tasks are **data**: an `xtask.yaml`, run without a shell.

The engine, and everything about using it, is in
[`packages/xtask`](packages/xtask/README.md). Verbs that projects otherwise
write again each — installing a Linux app under `~/.local`, for one — are in
[`packages/xtask_kit`](packages/xtask_kit/README.md). Release verbs —
building, signing and uploading iOS, macOS, Android and Windows apps to their
stores — are in [`packages/xtask_ship`](packages/xtask_ship/README.md).

This repository is a Dart workspace. Its own tasks are in
[`xtask.yaml`](xtask.yaml) and run through its own entry point,
[`bin/xtask.dart`](bin/xtask.dart):

```shell
dart run :xtask check
```

To change something, read [`CONTRIBUTING.md`](CONTRIBUTING.md): where the code
is, what must hold, how to check it and how a release is made.

To put this checkout's engine on the PATH instead of the published one:

```shell
dart install "xtask@{path: $PWD/packages/xtask}"
```
