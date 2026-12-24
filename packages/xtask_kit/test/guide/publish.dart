// The examples in `doc/publish.md`. The engine's `docs_test.dart` holds the
// page to the lines between the markers.
// The page writes a default out where it is what the text is about.
// ignore_for_file: avoid_redundant_argument_values
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

Future<void> onePackage(List<String> args) async {
  // --- example
  exitCode = await runXtask(
    args,
    verbs: {'publish': pubPublish(const PubPackage('packages/my_pkg'))},
  );
  // --- end
}

final onlyBumped = <String, Verb>{
  // --- example
  'publish-my-pkg': pubPublish(
    const PubPackage('packages/my_pkg', alreadyServed: AlreadyServed.skip),
  ),
  // --- end
};

Future<void> readiness(List<String> args) async {
  // --- example
  exitCode = await runXtask(
    args,
    verbs: {
      'ready': pubReady(
        options: const PubReadyOptions(requireChangelogVersion: false),
      ),
    },
  );
  // --- end
}

final workspace = <String, Verb>{
  // --- example
  'publish-ws': pubPublishWorkspace(
    packages: const ['packages/core', 'packages/cli'],
    options: const WorkspacePublishOptions(
      tag: releaseTagPattern,
      alreadyServed: AlreadyServed.skip,
    ),
    probeFor: pubGetProbe,
  ),
  // --- end
};

final tagged = <String, Verb>{
  // --- example
  'publish-my-pkg': pubPublish(
    const PubPackage(
      'packages/my_pkg',
      alreadyServed: AlreadyServed.skip,
      tag: releaseTagPattern,
    ),
  ),
  'tag-release': pubTagRelease(),
  // --- end
};
