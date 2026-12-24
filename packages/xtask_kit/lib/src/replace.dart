/// Replacing an installed directory whole, so that a failed copy leaves the
/// earlier one as it was.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'ownership.dart';

/// Copies [sources] into a fresh directory beside [into], then swaps it in
/// for whatever [into] held, and answers with an [ExitCode].
///
/// **Only a directory [owner] laid down is replaced.** [into] is refused,
/// naming why, where it exists without [owner]'s mark ([notOurDirectory]) —
/// an app unpacked there by hand, another installer's — unless [adopt] shows
/// it to be an earlier install's, by [links] or its files; and the fresh one
/// is marked before it is swapped in (a `.xtask_kit` file in it), so the next
/// run knows it.
///
/// **Only its own leftovers are cleared.** The two directories the swap goes
/// through are `<into>.xtask_kit-new-<time>` and `<into>.xtask_kit-old-<time>`.
/// The copy is marked before anything goes into it, and what is moved aside
/// before it is moved, so a run stopped at any point leaves directories the
/// next one knows: those carrying [owner]'s mark, or stopped before the mark
/// was written whole. Anything else beside [into] is somebody's, and stays. A
/// leftover that cannot be removed is said and left, and does not stop the
/// install.
///
/// `<into>.new` and `<into>.old`, which earlier versions used, are never
/// removed: `cp -a` carries the mark into a copy a person keeps under such a
/// name, so the mark does not tell it from a leftover. One that carries it is
/// named in the log, to be removed by hand.
///
/// The copy is `cp -a`, started through [context] like any other process the
/// verb starts: it keeps the executable bits, which `dart:io` cannot set, and
/// its output reaches the run's report. Until the copy has succeeded nothing
/// at [into] is touched — a full disk halfway through leaves the earlier
/// install working, and a copy the run was stopped in the middle of is cleared
/// by the next one.
///
/// POSIX only, because `cp -a` is. The window in which [into] does not exist
/// is two renames long rather than the length of a copy; it is not zero, and
/// nothing here claims it is.
Future<int> replaceDirectory(
  VerbContext context, {
  required List<String> sources,
  required String into,
  required String owner,
  EarlierInstall? adopt,
  List<String> links = const [],
}) async {
  if (notOurDirectory(into, owner: owner, adopt: adopt, links: links)
      case final why?) {
    context.log(why);
    return ExitCode.taskFailed;
  }
  final stamp = DateTime.now().millisecondsSinceEpoch;
  final fresh = _unused('$into.$_fresh', stamp);
  final old = _unused('$into.$_aside', stamp);
  // Unfinished copies go before this one is made, to give their space back.
  // What was moved aside stays until the copy has succeeded: after a swap
  // stopped half-way it is the only install there is.
  _sweep(context, into, _fresh, owner: owner);
  try {
    Directory(fresh).createSync(recursive: true);
    markDirectory(fresh, owner: owner);
  } on FileSystemException catch (error) {
    _discard(Directory(fresh));
    final reason = error.osError?.message ?? error.message;
    context.log('${error.path ?? fresh}: $reason');
    return ExitCode.taskFailed;
  }
  final copied = await context.run(['cp', '-a', '--', ...sources, fresh]);
  if (copied != ExitCode.success) {
    context.log('`cp -a` into $fresh exited with $copied');
    _discard(Directory(fresh));
    return ExitCode.taskFailed;
  }
  try {
    // Again: a source may carry a mark of its own, which the copy took.
    markDirectory(fresh, owner: owner);
    final hadInto = Directory(into).existsSync();
    if (hadInto) {
      // An adopted install has no mark yet, and moved aside without one it
      // would be nobody's.
      if (!File(p.join(into, ownerMark)).existsSync()) {
        markDirectory(into, owner: owner);
      }
      Directory(into).renameSync(old);
    }
    try {
      Directory(p.dirname(into)).createSync(recursive: true);
      Directory(fresh).renameSync(into);
    } on FileSystemException {
      if (hadInto &&
          Directory(old).existsSync() &&
          !Directory(into).existsSync()) {
        try {
          Directory(old).renameSync(into);
        } on FileSystemException {
          // Best-effort rollback; report the primary swap failure.
        }
      }
      rethrow;
    }
  } on FileSystemException catch (error) {
    _discard(Directory(fresh));
    final reason = error.osError?.message ?? error.message;
    context.log('${error.path ?? into}: $reason');
    return ExitCode.taskFailed;
  }
  // The swap is done and the install works; an earlier copy that will not
  // go is said, and tried again by the next run — not a reason to answer that
  // the install failed, which is the rule the CLI install keeps too.
  _sweep(context, into, _aside, owner: owner);
  _nameEarlierNames(context, into, owner: owner);
  return ExitCode.success;
}

/// What [replaceDirectory] names the copy it builds and the earlier install
/// it moves aside: `<into>.<this><time>`. Its own name in them, so that
/// neither is a name anybody gives a copy by hand.
const _fresh = 'xtask_kit-new-';
const _aside = 'xtask_kit-old-';

/// The first `<prefix><stamp>`, counting up from [stamp], that nothing holds.
String _unused(String prefix, int stamp) {
  var next = stamp;
  while (FileSystemEntity.typeSync('$prefix$next', followLinks: false) !=
      FileSystemEntityType.notFound) {
    next++;
  }
  return '$prefix$next';
}

/// Says which of `<into>.new` and `<into>.old` carry [owner]'s mark: left by
/// an earlier version, or a person's copy, and only they know which.
void _nameEarlierNames(
  VerbContext context,
  String into, {
  required String owner,
}) {
  for (final path in ['$into.new', '$into.old']) {
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.directory &&
        _marked(Directory(path), owner)) {
      context.log(
        '$path may be left from an install by an earlier version; it is not '
        'removed, so remove it by hand if you do not need it',
      );
    }
  }
}

/// Removes what an earlier run of [owner]'s left beside [into] under
/// [prefix], saying which would not go.
void _sweep(
  VerbContext context,
  String into,
  String prefix, {
  required String owner,
}) {
  final parent = Directory(p.dirname(into));
  if (!parent.existsSync()) {
    return;
  }
  final name = p.basename(into);
  final ours = RegExp('^${RegExp.escape('$name.$prefix')}[0-9]+\$');
  final List<FileSystemEntity> siblings;
  try {
    siblings = parent.listSync(followLinks: false);
  } on FileSystemException {
    // A parent that cannot be listed leaves the leftovers where they are.
    return;
  }
  for (final sibling in siblings.whereType<Directory>()) {
    if (!ours.hasMatch(p.basename(sibling.path)) ||
        !(_marked(sibling, owner) || _unfinished(sibling, owner))) {
      continue;
    }
    try {
      deleteMarkLast(sibling);
    } on FileSystemException catch (failure) {
      context.log(
        '${sibling.path} is left from an install and cannot be removed: '
        '${failure.osError?.message ?? failure.message}',
      );
    }
  }
}

/// Whether [directory] carries [owner]'s mark.
bool _marked(Directory directory, String owner) {
  final mark = File(p.join(directory.path, ownerMark));
  try {
    return FileSystemEntity.typeSync(mark.path, followLinks: false) ==
            FileSystemEntityType.file &&
        mark.readAsStringSync().trim() == owner;
  } on FileSystemException {
    return false;
  }
}

/// Whether [directory] holds nothing, or only the start of [owner]'s mark: a
/// run stopped between making it and marking it. Meant for the reserved
/// names alone, since under any other an empty directory may be anybody's.
bool _unfinished(Directory directory, String owner) {
  try {
    final entries = directory.listSync(followLinks: false);
    if (entries.length != 1) {
      return entries.isEmpty;
    }
    final only = entries.first;
    return only is File &&
        p.basename(only.path) == ownerMark &&
        '$owner\n'.startsWith(only.readAsStringSync());
  } on FileSystemException {
    return false;
  }
}

/// Removes the copy of a run that failed, where it can. What will not go
/// keeps its mark ([deleteMarkLast]), so the next run takes it up again.
void _discard(Directory copy) {
  if (!copy.existsSync()) {
    return;
  }
  try {
    deleteMarkLast(copy);
  } on FileSystemException {
    // The failure being reported is the one that matters.
  }
}
