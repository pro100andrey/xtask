// This repository's own entry point, and the shape `packages/xtask/doc/
// dart-verbs.md` asks every consumer to write: the project owns the entry
// point, because the project owns the verbs. A project with verbs passes them
// here —
//
//   exitCode = await runXtask(args, verbs: {'regen': regen});
//
// — and this repository registers two of xtask_kit's: `publish`, the packages
// its task hands it, each after those it depends on, skipping a version
// pub.dev already serves, so `xtask publish` uploads what a release bumped and
// nothing else; and `tag-release` ([pubTagRelease]).
//
// The file name is the declaration. `dart run :xtask` resolves to this path and
// nothing else; no manifest entry names it. The installed `xtask` is a
// different file — `packages/xtask/bin/xtask.dart` — and hands a run here.
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      // each package's own tag: they are released apart
      'publish': pubPublishWorkspace(
        options: const WorkspacePublishOptions(tag: ReleaseTag()),
      ),
      'tag-release': pubTagRelease(),
    },
  );
}
