/// Whether a command just installed is the one a shell would start.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import 'env.dart';

/// The line an install ends with about [installed], an absolute path, as the
/// command [command] on [environment]'s `PATH`.
///
/// Three outcomes, not two: the build just installed is what `PATH` finds,
/// something else of that name is found first, or nothing is. Calling the
/// second a success is the failure worth naming — the person runs the old
/// binary and reports that the fix did not work.
///
/// On Windows a command is found by every extension `PATHEXT` names, in its
/// order, in each directory: `demo.bat` in an earlier directory is what cmd
/// and PowerShell start for `demo`, ahead of the `demo.exe` just installed.
/// Without `PATHEXT` — or when it holds no extensions — it is Windows' own
/// default list.
String onPathLine(
  Map<String, String> environment, {
  required String command,
  required String installed,
  required bool windows,
}) {
  final parsedExts = windows
      ? [
          for (final raw
              in (envValue(environment, 'PATHEXT', windows: true) ?? '').split(
                ';',
              ))
            if (raw.trim() case final extension when extension.isNotEmpty)
              // Lower case because Windows does not tell them apart and this
              // is checked on other systems too, which do.
              '$command${extension.toLowerCase()}',
        ]
      : const <String>[];
  final names = windows
      ? (parsedExts.isEmpty
            ? [
                for (final extension in const ['.com', '.exe', '.bat', '.cmd'])
                  '$command$extension',
              ]
            : parsedExts)
      : [command];
  final path = envValue(environment, 'PATH', windows: windows) ?? '';
  final directory = p.dirname(installed);
  for (final rawEntry in path.split(windows ? ';' : ':')) {
    var entry = rawEntry;
    if (windows &&
        entry.length >= 2 &&
        entry.startsWith('"') &&
        entry.endsWith('"')) {
      entry = entry.substring(1, entry.length - 1);
    }
    if (entry.isEmpty) {
      continue;
    }
    for (final name in names) {
      final found = p.join(entry, name);
      if (_isRunnable(found, windows: windows)) {
        return p.equals(found, installed)
            ? '✓ $found'
            : '⚠ `$command` on PATH is $found — not the build just '
                  'installed. Put this earlier on PATH: $directory';
      }
    }
  }
  return '⚠ installed, but `$command` is not on PATH — add this to it: '
      '$directory';
}

bool _isRunnable(String path, {required bool windows}) {
  final stat = FileStat.statSync(path);
  if (stat.type != FileSystemEntityType.file) {
    return false;
  }
  return windows || (stat.mode & 0x49) != 0;
}
