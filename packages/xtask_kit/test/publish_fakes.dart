/// A publish with its registry and its clock taken over.
library;

import 'package:xtask_kit/src/publish.dart';
import 'package:xtask_kit/src/publish_workspace.dart';

PublishPolicy _policy(
  PublishPolicy of,
  RegistryProbe? probe,
  Future<void> Function(Duration delay)? pause,
) => PublishPolicy(
  changelog: of.changelog,
  requireChangelog: of.requireChangelog,
  alreadyServed: of.alreadyServed,
  probe: probe ?? of.probe,
  waits: of.waits,
  pause: pause ?? of.pause,
);

PubPackage faked(
  PubPackage package, {
  RegistryProbe? probe,
  Future<void> Function(Duration delay)? pause,
}) => PubPackage(
  package.directory,
  policy: _policy(package.policy, probe, pause),
  waitUntilServed: package.waitUntilServed,
  tag: package.tag,
);

WorkspacePublishOptions fakedOptions(
  WorkspacePublishOptions options, {
  RegistryProbe? probe,
  Future<void> Function(Duration delay)? pause,
}) => WorkspacePublishOptions(
  policy: _policy(options.policy, probe, pause),
  tag: options.tag,
  waitForLeaves: options.waitForLeaves,
  skipPrivate: options.skipPrivate,
);
