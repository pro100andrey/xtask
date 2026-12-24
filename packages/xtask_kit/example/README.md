# Keeping a version in step

A package states its version in `pubspec.yaml` and again in
`lib/version.dart`. `bin/xtask.dart` registers
[`checkVersions`](../doc/versions.md) for the pair, and `xtask.yaml` names it:

```shell
dart run :xtask check-versions
```

Change either version and it answers `1`, naming the difference. The other
verbs are in the [package's README](../README.md#verbs).
