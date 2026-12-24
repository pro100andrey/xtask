/// Files that hold secrets, and removing what a step left behind.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../platform.dart';
import 'errors.dart';
import 'process.dart';

/// Writes [bytes] to [file] as a new file that only its owner reads, replacing
/// whatever file had the name. A symbolic link there is refused.
///
/// On a POSIX [host] the file is made in a private `0700` directory beside
/// [file], set to `0600` there and only then written and renamed into place, so
/// neither the name nor the content is ever readable by another user. A tool
/// that writes into the file afterwards keeps that mode.
///
/// Throws a [ShipException] otherwise, and then no file has the name.
Future<void> createPrivateFile(
  VerbContext context,
  File file,
  List<int> bytes, {
  required ShipHost host,
}) async {
  final name = p.basename(file.path);
  void refuseLink() {
    if (FileSystemEntity.isLinkSync(file.path)) {
      throw ShipException(
        'refusing to write secret file `$name` over a symbolic link',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  refuseLink();
  Directory? staging;
  try {
    if (file.existsSync()) {
      file.deleteSync();
    }
    if (!host.isPosix) {
      try {
        file
          ..createSync(exclusive: true)
          ..writeAsBytesSync(bytes, flush: true);
      } on FileSystemException {
        deleteBestEffort(file);
        rethrow;
      }
      return;
    }
    staging = file.parent.createTempSync('.xtask_secret_');
    final staged = File(p.join(staging.path, name))
      ..createSync(exclusive: true);
    final code = await setFileMode(context, '0600', staged);
    if (context.isInterrupted) {
      throw ShipException('interrupted while securing secret file `$name`');
    }
    if (code != ExitCode.success) {
      throw ShipException(
        '`chmod 0600` failed for secret file `$name` (exit $code)',
        exitCode: code == ExitCode.missingTool
            ? ExitCode.missingTool
            : ExitCode.taskFailed,
      );
    }
    staged.writeAsBytesSync(bytes, flush: true);
    refuseLink();
    staged.renameSync(file.path);
  } on FileSystemException catch (error) {
    throw ShipException(
      'failed to write secret file `$name`: '
      '${error.osError?.message ?? error.message}',
    );
  } finally {
    if (staging != null) {
      _deleteDirectoryBestEffort(staging);
    }
  }
}

/// Deletes [file] if it is there; one that cannot be deleted stays, so that the
/// failure being cleaned up after is the one reported.
void deleteBestEffort(File file) {
  try {
    if (file.existsSync()) {
      file.deleteSync();
    }
  } on FileSystemException {
    // The caller is already reporting what went wrong.
  }
}

void _deleteDirectoryBestEffort(Directory directory) {
  try {
    if (directory.existsSync()) {
      directory.deleteSync(recursive: true);
    }
  } on FileSystemException {
    // The same as for a file.
  }
}
