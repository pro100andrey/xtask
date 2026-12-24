/// Names that were public and are no longer meant to be: each forwards to
/// where it lives now. The next minor version deletes this file, its export,
/// and `drift.dart`, which nothing else here uses.
library;

// The lint asks that these go in this release; they stay for one, so that a
// project using them is told before it stops compiling.
// ignore_for_file: remove_deprecations_in_breaking_versions

import 'dart:io';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import 'drift.dart' as drift;
import 'linux_app.dart' as linux_app;
import 'ownership.dart' as ownership;
import 'publish.dart' as publish;
import 'vscode.dart' as vscode;

const _publish =
    'Not part of the API of xtask_kit: pubPublish and publishToPub do this. '
    'It is removed in the next minor version.';
const _vsCode =
    'Not part of the API of xtask_kit: vsCodeInstall, vsCodeUninstall and '
    'vsCodeProfiles do this. It is removed in the next minor version.';
const _install =
    'Not part of the API of xtask_kit: linuxAppInstall and cliInstall do '
    'this. It is removed in the next minor version.';
const _drift =
    'Name the files in `unchanged:` of the task, which the engine compares. It '
    'is removed in the next minor version.';

@Deprecated(_drift)
typedef FileSnapshot = drift.FileSnapshot;

@Deprecated(_drift)
typedef SnapshotDiff = drift.SnapshotDiff;

@Deprecated(_drift)
Future<int> assertFilesUnchanged(
  VerbContext context,
  Iterable<String> paths,
  Future<int> Function() action, {
  String? hint,
  bool followLinks = false,
}) => drift.assertFilesUnchanged(
  context,
  paths,
  action,
  hint: hint,
  followLinks: followLinks,
);

@Deprecated(_drift)
drift.FileSnapshot snapshotFiles(
  Directory root,
  Iterable<String> paths, {
  bool followLinks = false,
}) => drift.snapshotFiles(root, paths, followLinks: followLinks);

@Deprecated(_drift)
drift.SnapshotDiff diffSnapshots(
  drift.FileSnapshot before,
  drift.FileSnapshot after,
) => drift.diffSnapshots(before, after);

@Deprecated(_drift)
Uint8List sha256Bytes(List<int> bytes) => drift.sha256Bytes(bytes);

@Deprecated(_drift)
String sha256Hex(List<int> bytes) => drift.sha256Hex(bytes);

@Deprecated(_publish)
Set<String> servedVersions(String body) => publish.servedVersions(body);

@Deprecated(_publish)
List<String>? publishedFiles(String dryRun) => publish.publishedFiles(dryRun);

@Deprecated(_publish)
String? uncommittedRefusal(String package, List<String> porcelain) =>
    publish.uncommittedRefusal(package, porcelain);

@Deprecated(_publish)
String? untrackedRefusal(
  String package, {
  required List<String> shipped,
  required Iterable<String> tracked,
}) => publish.untrackedRefusal(package, shipped: shipped, tracked: tracked);

@Deprecated(_vsCode)
typedef ProfileNames = vscode.ProfileNames;

@Deprecated(_vsCode)
typedef VsCodeManifest = vscode.VsCodeManifest;

@Deprecated(_vsCode)
Future<({String? version, String? refusal})> installedVersion(
  VerbContext context,
  String id, {
  String? profile,
}) => vscode.installedVersion(context, id, profile: profile);

@Deprecated(_vsCode)
List<String> profileArgs(String? profile) => vscode.profileArgs(profile);

@Deprecated(_vsCode)
vscode.ProfileNames readProfileNames(Map<String, String> environment) =>
    vscode.readProfileNames(environment);

@Deprecated(_vsCode)
String? vsCodeUserDir(Map<String, String> environment) =>
    vscode.vsCodeUserDir(environment);

@Deprecated(_install)
const String ownerMark = ownership.ownerMark;

@Deprecated(_install)
void markDirectory(String directory, {required String owner}) =>
    ownership.markDirectory(directory, owner: owner);

@Deprecated(_install)
String? notALink(String path) => ownership.notALink(path);

@Deprecated(_install)
void pointLink(String path, String target) => ownership.pointLink(path, target);

@Deprecated(_install)
String installedDesktopEntry(
  String text, {
  required String binary,
  required String installed,
}) => linux_app.installedDesktopEntry(
  text,
  binary: binary,
  installed: installed,
);

@Deprecated(_install)
String? missingFromBundle(linux_app.LinuxApp app, String bundle) =>
    linux_app.missingFromBundle(app, bundle);
