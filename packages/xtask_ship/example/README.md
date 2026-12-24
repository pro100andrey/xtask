# Publishing to Google Play

`bin/xtask.dart` registers two verbs of `xtask_ship`, and `xtask.yaml` names
them: the [quick start](../README.md#quick-start), which says what to set up
before a real run. Here these need neither an SDK nor a secret:

```shell
dart run :xtask --list
dart run :xtask --dry-run ship-android
```
