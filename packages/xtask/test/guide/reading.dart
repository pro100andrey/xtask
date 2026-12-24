// The in-process reading helpers in `doc/dart-verbs.md`. `docs_test.dart`
// holds the page to the lines between the markers.
import 'dart:io';

import 'package:xtask/xtask.dart';

Object read() {
  // --- example
  // The directory holding xtask.yaml, or null.
  final root = findRoot(Directory.current.path);
  // What --gate-members prints.
  final members = gateMembers('check');
  // The resolved execution order.
  final order = planMembers('check');
  // A read-only view of the whole model.
  final info = readTaskFile();
  // --- end
  return [root, members, order, info];
}
