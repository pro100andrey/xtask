/// Removing and writing files that a running process may hold, which on
/// Windows are moved aside rather than deleted.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import 'ownership.dart';

/// Removes [directory], and on Windows moves aside what is held in it and
/// removes the rest, leaving [ownerMark] until nothing else remains.
void clearHeld(Directory directory, String aside, {required bool windows}) {
  if (!directory.existsSync()) {
    return;
  }
  try {
    deleteMarkLast(directory);
    return;
  } on FileSystemException {
    if (!windows) {
      rethrow;
    }
    // Something inside is held; take it file by file.
  }
  for (final entry in directory.listSync(followLinks: false)) {
    if (p.basename(entry.path) == ownerMark) {
      continue;
    }
    if (entry is Directory) {
      clearHeld(entry, aside, windows: windows);
    } else {
      retireFile(entry.path, aside, windows);
    }
  }
  final remaining = directory.listSync(followLinks: false);
  if (remaining.length == 1 && p.basename(remaining.single.path) == ownerMark) {
    deleteMarkLast(directory);
    return;
  }
  if (directory.listSync(followLinks: false).isEmpty) {
    try {
      directory.deleteSync();
    } on FileSystemException {
      // Still holding what was moved aside; the next install's sweep.
    }
  }
}

/// Removes [path], a file or a link; on Windows moves it aside to
/// `<path><aside>` where it is held, and first removes what an earlier
/// install moved aside beside it, where nothing holds that any more.
void retireFile(String path, String aside, bool windows) {
  if (windows) {
    sweepAside(path);
  }
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    return;
  }
  try {
    if (type == FileSystemEntityType.link) {
      Link(path).deleteSync();
    } else {
      File(path).deleteSync();
    }
  } on FileSystemException {
    if (!windows) {
      rethrow;
    }
    File(path).renameSync('$path$aside');
  }
}

/// Removes what an install moved aside from [path] — exactly
/// `<path>.old-<digits>`, the name [retireFile] gives it — where nothing holds
/// it any more. A `<path>.old-backup` is somebody's, and is not this.
void sweepAside(String path) {
  final directory = Directory(p.dirname(path));
  if (!directory.existsSync()) {
    return;
  }
  final aside = RegExp('^${RegExp.escape(p.basename(path))}\\.old-[0-9]+\$');
  for (final old in directory.listSync(followLinks: false)) {
    if (aside.hasMatch(p.basename(old.path))) {
      try {
        old.deleteSync(recursive: true);
      } on FileSystemException {
        // Still held; the next install tries again.
      }
    }
  }
}

/// Copies every file directly in [from] into [to], replacing what is there
/// ([retireFile]). A missing [from] copies nothing: a bundle with no native
/// libraries has no `lib/`.
void copyFiles(
  String from,
  String to,
  String aside, {
  required bool windows,
  bool skipIdentical = false,
}) {
  final source = Directory(from);
  if (!source.existsSync()) {
    return;
  }
  for (final file in source.listSync().whereType<File>()) {
    final target = p.join(to, p.basename(file.path));
    if (skipIdentical &&
        FileSystemEntity.typeSync(target, followLinks: false) ==
            FileSystemEntityType.file &&
        sameBytes(file, File(target))) {
      continue;
    }
    retireFile(target, aside, windows);
    file.copySync(target);
  }
}

/// Whether [a] and [b] hold the same bytes.
///
/// The lengths first, then a block at a time: the files compared are
/// executables and native libraries, and reading two of them whole to tell
/// that they differ in the first block holds both in memory for nothing.
bool sameBytes(File a, File b) {
  if (a.lengthSync() != b.lengthSync()) {
    return false;
  }
  final left = a.openSync();
  RandomAccessFile? right;
  try {
    right = b.openSync();
    const block = 64 * 1024;
    while (true) {
      final l = left.readSync(block);
      final r = right.readSync(block);
      if (l.length != r.length) {
        return false;
      }
      if (l.isEmpty) {
        return true;
      }
      for (var i = 0; i < l.length; i++) {
        if (l[i] != r[i]) {
          return false;
        }
      }
    }
  } finally {
    left.closeSync();
    right?.closeSync();
  }
}
