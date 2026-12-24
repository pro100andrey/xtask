/// A YAML file read as loosely as it can be read, for those who ask one thing
/// of it and leave judging it to somebody else.
library;

import 'dart:io';

import 'package:yaml/yaml.dart';

import 'readable.dart' show withoutByteOrderMark;

/// The YAML document in the file at [path], or null where there is none to
/// read: no file, one that cannot be read, or one that is not YAML. What that
/// means is the caller's to say.
///
/// **Not the parser.** It asks only whether the text is YAML, so it reads a
/// file written for a newer `xtask`, and it refuses nothing.
Object? readYaml(String path) {
  try {
    return loadYaml(withoutByteOrderMark(File(path).readAsStringSync()));
  } on Exception {
    return null;
  }
}
