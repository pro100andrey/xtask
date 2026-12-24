/// Installing command-line tools built by `dart build cli` for whoever runs
/// the verb: under `~/.local`, and onto `PATH`.
///
/// @docImport 'replace.dart';
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'args.dart';
import 'bundle_conflicts.dart';
import 'dart_cli.dart';
import 'held_files.dart';
import 'home.dart';
import 'on_path.dart';
import 'ownership.dart';
import 'paths.dart';
import 'shared_libs.dart';

/// Why [places]' directory is not [cli]'s, as [notOurDirectory] says, with
/// [DartCli.adopt] and its commands on `PATH` as the evidence it weighs.
String? _notOurDirectory(DartCli cli, CliPlaces places) => notOurDirectory(
  places.share,
  owner: _owner(cli),
  adopt: cli.adopt,
  links: [
    for (final command in [...cli.commands.keys, ...cli.retired])
      p.join(places.bindir, places.exe(command)),
  ],
);

/// `do:` a verb installing [cli] for whoever runs it ([installCli]).
Verb cliInstall(DartCli cli) =>
    (context) async => refusedArgs(context) ?? await installCli(context, cli);

/// `do:` a verb removing what [cliInstall] laid down ([uninstallCli]).
Verb cliUninstall(DartCli cli) =>
    (context) async => refusedArgs(context) ?? await uninstallCli(context, cli);

/// Installs [cli] for whoever runs [context]'s task, and answers with an
/// [ExitCode]. A function as well as a verb, for a project whose install does
/// more after it — it calls this first and goes on where it succeeds.
///
/// - every bundle's `bin/` and `lib/` into `~/.local/share/<name>`, replacing
///   what an earlier install put there, and marked as [DartCli.name]'s
///   (by a `.xtask_kit` file in it);
/// - each command at `~/.local/bin/<command>`: a link to its executable on
///   POSIX, a copy on Windows — no symlink without developer mode — with the
///   libraries copied to `~/.local/lib`, where the copy looks for them.
///
/// **Built beside the earlier install, then swapped in.** The bundles are
/// copied into `<name>.new` first and the earlier install is replaced only
/// once that copy is whole, as [replaceDirectory] does — so a full disk or an
/// unreadable file halfway through leaves the earlier install working, and
/// is a `1` naming the file rather than an exception. Once the new one is in
/// place the install has succeeded: an earlier one that cannot be removed is
/// left as `<name>.old-<time>`, which the next install removes.
///
/// **Only its own directory is replaced.** `~/.local/share` is every
/// application's, and a `<name>` there without this install's mark is
/// somebody else's ([notOurDirectory]) unless [DartCli.adopt] shows it to be
/// an earlier install's: it is refused before anything changes, as is
/// anything on `PATH` that links into it.
///
/// **Only its own files on `PATH` are replaced.** `~/.local/bin` is not this
/// tool's alone, and a file of the command's name there may be somebody
/// else's. On POSIX that is anything but a link into `~/.local/share/<name>`;
/// on Windows, where the command is a copy, it is anything other than a copy
/// of an executable the earlier install holds — which is why a copy is
/// written as `<command>.new` and renamed into place, so that one cut off
/// halfway is not mistaken for somebody else's. Either is refused before
/// anything changes, retired commands included — unless
/// [DartCli.foreignRetired] says to leave one under a retired name, which it
/// then does, saying so.
///
/// **Windows holds what is running.** A file a running process has open
/// cannot be deleted there — the very tool being reinstalled, serving an
/// editor — but it can be renamed, and the process keeps running from the
/// renamed file. So what cannot be removed is moved aside to
/// `<file>.old-<time>`, and the next install removes what nothing holds any
/// more. Neither happens on POSIX, where nothing on `PATH` is ever moved
/// aside: a file there named `.old-` is somebody's backup, and is left alone.
///
/// It refuses, naming why, without a home, when a bundle has no `bin/` or a
/// command's executable is in none of them, when a bundle carries a library
/// [DartCli.forbiddenLibraries] keeps out of it, and when two bundles carry
/// different files of one name for the shared `bin/` or `lib/`. It ends by
/// saying whether `PATH` reaches each command ([onPathLine]), and then runs
/// [DartCli.afterInstall], whose answer is its own.
Future<int> installCli(VerbContext context, DartCli cli) =>
    installCliOn(context, cli, windows: Platform.isWindows);

/// [installCli] under [windows]' rules rather than the running platform's,
/// so that both are tested on any machine.
Future<int> installCliOn(
  VerbContext context,
  DartCli cli, {
  required bool windows,
}) async {
  final home = homeOf(context.env, windows: windows);
  if (home == null) {
    context.log('no HOME${windows ? ' or USERPROFILE' : ''} is set');
    return ExitCode.taskFailed;
  }
  final places = CliPlaces.of(cli, home: home, windows: windows);
  final bundles = [
    for (final bundle in cli.bundles) context.directory(bundle).path,
  ];
  for (final bundle in bundles) {
    if (!Directory(p.join(bundle, 'bin')).existsSync()) {
      context.log('there is no bundle at $bundle — build it first');
      return ExitCode.taskFailed;
    }
  }
  for (final MapEntry(key: command, value: executable)
      in cli.commands.entries) {
    if (!bundles.any(
      (bundle) => File(
        p.join(bundle, 'bin', places.exe(executable)),
      ).existsSync(),
    )) {
      context.log(
        '`$command` starts ${places.exe(executable)}, which no bundle has',
      );
      return ExitCode.taskFailed;
    }
  }
  if (unknownForbiddenBundle(cli) case final why?) {
    context.log(why);
    return ExitCode.invalidFile;
  }
  if (forbiddenLibrary(cli, context) ??
          conflictingFiles(bundles, 'bin') ??
          conflictingLibraries(bundles)
      case final why?) {
    context.log(why);
    return ExitCode.taskFailed;
  }
  final left = <String>{};
  for (final command in [...cli.commands.keys, ...cli.retired]) {
    if (_notOurs(p.join(places.bindir, places.exe(command)), places)
        case final why?) {
      if (!cli.commands.containsKey(command) &&
          cli.foreignRetired == ForeignRetired.leave) {
        context.log('⚠ $why — retired, so left as it is');
        left.add(command);
        continue;
      }
      context.log(why);
      return ExitCode.taskFailed;
    }
  }
  if (_notOurDirectory(cli, places) case final why?) {
    context.log(why);
    return ExitCode.taskFailed;
  }
  if (windows) {
    if (sharedLibraryConflict(cli, places, bundles) case final why?) {
      context.log(why);
      return ExitCode.taskFailed;
    }
  }

  final aside = '.old-${DateTime.now().millisecondsSinceEpoch}';
  final fresh = '${places.share}.new';
  try {
    clearHeld(Directory(fresh), aside, windows: windows);
    for (final part in ['bin', 'lib']) {
      final into = Directory(p.join(fresh, part))..createSync(recursive: true);
      for (final bundle in bundles) {
        copyFiles(p.join(bundle, part), into.path, aside, windows: windows);
      }
    }
    markDirectory(fresh, owner: _owner(cli));
  } on FileSystemException catch (error) {
    context.log(
      '${describeFailure(error)}, so nothing installed was changed; fix that '
      'and install again',
    );
    return ExitCode.taskFailed;
  }

  final newLibNames = <String>{
    if (windows)
      for (final bundle in bundles)
        if (Directory(p.join(bundle, 'lib')) case final dir
            when dir.existsSync())
          for (final file in dir.listSync().whereType<File>())
            p.basename(file.path),
  };
  final retiredSharedLibs = <String>[
    if (windows) ...ownSharedLibraries(places, cli.name, except: newLibNames),
  ];

  try {
    _swapIn(fresh, places, aside);
    Directory(places.bindir).createSync(recursive: true);
    for (final command in cli.retired) {
      if (!left.contains(command)) {
        retireFile(p.join(places.bindir, places.exe(command)), aside, windows);
      }
    }
    for (final MapEntry(key: command, value: executable)
        in cli.commands.entries) {
      final target = p.join(places.bin, places.exe(executable));
      final onPath = p.join(places.bindir, places.exe(command));
      if (windows) {
        // Copied under a name of its own and renamed into place: a copy cut
        // off halfway at the command's own name is a file no install made,
        // and would refuse every install after it.
        final part = '$onPath.new';
        retireFile(part, aside, windows);
        File(target).copySync(part);
        retireFile(onPath, aside, windows);
        File(part).renameSync(onPath);
      } else {
        retireFile(onPath, aside, windows);
        Link(onPath).createSync(target);
      }
    }
    if (windows) {
      // From the bundles rather than the installed `lib/`, which on Windows
      // may hold what was moved aside — a library the running tool has open
      // — and that is not a library to load.
      Directory(places.bindirLib).createSync(recursive: true);
      for (final bundle in bundles) {
        copyFiles(
          p.join(bundle, 'lib'),
          places.bindirLib,
          aside,
          windows: windows,
          skipIdentical: true,
        );
      }
      for (final sharedPath in retiredSharedLibs) {
        retireFile(sharedPath, aside, windows);
      }
    }
  } on FileSystemException catch (error) {
    context.log(
      '${describeFailure(error)}, and ${cli.name} is installed only in part; '
      'fix that and install again',
    );
    return ExitCode.taskFailed;
  }

  context.log('✓ ${cli.name} in ${places.share}');
  for (final command in cli.commands.keys) {
    context.log(
      onPathLine(
        context.env,
        command: command,
        installed: p.join(places.bindir, places.exe(command)),
        windows: windows,
      ),
    );
  }
  return await cli.afterInstall?.call(context, places) ?? ExitCode.success;
}

/// Removes what [installCli] laid down for [cli], and answers with an
/// [ExitCode].
///
/// Tolerant and safe to repeat. A command on `PATH` that is not one this
/// install laid down ([installCli] says which those are) is somebody else's,
/// and stays, with a line saying so. A `~/.local/share/<name>` without this
/// install's mark is somebody else's whole: nothing is removed, neither it
/// nor what on `PATH` leads into it, and the uninstall says why and
/// succeeds. Otherwise [DartCli.beforeUninstall] runs first, and anything but
/// `0` from it stops the uninstall there. Where it answers `0`,
/// [DartCli.afterUninstall] runs last, with what it came to
/// ([uninstallCliWithOutcome] answers that too), and answers for it. On
/// Windows the libraries copied to `~/.local/lib` are removed by the names
/// the installed `lib/` has, because that directory is not only this tool's.
Future<int> uninstallCli(VerbContext context, DartCli cli) =>
    uninstallCliOn(context, cli, windows: Platform.isWindows);

/// [uninstallCli], answering as well what it came to ([Uninstalled]) — for
/// a project whose step after it depends on whether the tool is gone, which
/// the exit code, `0` for a removal and for an install left as somebody
/// else's alike, does not say.
Future<({int code, Uninstalled outcome})> uninstallCliWithOutcome(
  VerbContext context,
  DartCli cli,
) => _uninstallCli(context, cli, windows: Platform.isWindows);

/// [uninstallCli] under [windows]' rules rather than the running platform's.
Future<int> uninstallCliOn(
  VerbContext context,
  DartCli cli, {
  required bool windows,
}) async => (await _uninstallCli(context, cli, windows: windows)).code;

/// [uninstallCliOn], with what it came to.
Future<({int code, Uninstalled outcome})> _uninstallCli(
  VerbContext context,
  DartCli cli, {
  required bool windows,
}) async {
  final home = homeOf(context.env, windows: windows);
  if (home == null) {
    context.log('no HOME${windows ? ' or USERPROFILE' : ''} is set');
    return (code: ExitCode.taskFailed, outcome: Uninstalled.nothing);
  }
  final places = CliPlaces.of(cli, home: home, windows: windows);
  Future<({int code, Uninstalled outcome})> after(
    Uninstalled outcome,
  ) async => (
    code:
        await cli.afterUninstall?.call(context, places, outcome) ??
        ExitCode.success,
    outcome: outcome,
  );

  if (_notOurDirectory(cli, places) case final why?) {
    context.log('$why — nothing removed');
    return after(Uninstalled.foreign);
  }
  if (cli.beforeUninstall case final step?) {
    final stepped = await step(context, places);
    if (stepped != ExitCode.success) {
      context.log(
        'the step before the uninstall answered $stepped — nothing removed',
      );
      return (code: stepped, outcome: Uninstalled.nothing);
    }
  }
  final aside = '.old-${DateTime.now().millisecondsSinceEpoch}';
  var removed = false;
  void retire(String path) {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      removed = true;
    }
    retireFile(path, aside, windows);
  }

  void clear(Directory directory) {
    if (directory.existsSync()) {
      removed = true;
    }
    clearHeld(directory, aside, windows: windows);
  }

  try {
    // Marked before anything goes, where it was taken as the tool's on
    // [DartCli.adopt]'s evidence: the links that may be that evidence go
    // first, and a run stopped after them would find the directory nobody's.
    if (Directory(places.share).existsSync()) {
      markDirectory(places.share, owner: _owner(cli));
    }
    // The commands first: on Windows whether a copy is this install's is
    // read from the installed `bin/`, which goes next.
    for (final command in [...cli.commands.keys, ...cli.retired]) {
      final onPath = p.join(places.bindir, places.exe(command));
      if (_notOurs(onPath, places) case final why?) {
        context.log('$why — left as it is');
        continue;
      }
      retire(onPath);
      if (windows) {
        retire('$onPath.new');
      }
    }
    if (windows) {
      ownSharedLibraries(places, cli.name).forEach(retire);
    }
    // With what a failed install left beside it, which is this install's
    // too and nothing else removes.
    clear(Directory('${places.share}.new'));
    clear(Directory(places.share));
  } on FileSystemException catch (error) {
    context.log('${describeFailure(error)}; fix that and uninstall again');
    return (
      code: ExitCode.taskFailed,
      outcome: removed ? Uninstalled.removed : Uninstalled.nothing,
    );
  }
  if (!removed) {
    context.log('${cli.name}: nothing installed in ${places.share}');
    return after(Uninstalled.nothing);
  }
  context.log('✓ ${cli.name} removed from ${places.share}');
  return after(Uninstalled.removed);
}

/// Why [path], a command on `PATH`, is not one this install may replace or
/// remove, or null where it is — or where nothing is there.
///
/// On POSIX the install lays down links into [CliPlaces.share], and which
/// link is its own is the rule [notOurLink] holds for every install that
/// links. On Windows it lays down copies, and a copy is told
/// from somebody else's file only by its bytes: it is the install's where it
/// is the same file as an executable the earlier install holds.
String? _notOurs(String path, CliPlaces places) {
  if (!places.windows) {
    return notOurLink(path, within: places.share);
  }
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    return null;
  }
  final installed = Directory(places.bin);
  if (type == FileSystemEntityType.file &&
      installed.existsSync() &&
      installed.listSync().whereType<File>().any(
        (executable) => sameBytes(executable, File(path)),
      )) {
    return null;
  }
  return '$path is not a copy this install made; move it away first';
}

/// Replaces [places]' install with [fresh], a complete one beside it.
///
/// Two renames where nothing holds the earlier install. On Windows a running
/// executable keeps its directory from being renamed, so there the earlier
/// install is emptied in place instead ([clearHeld]) and [fresh] copied in.
void _swapIn(String fresh, CliPlaces places, String aside) {
  final windows = places.windows;
  final share = Directory(places.share);
  // On POSIX too: `<share>.old-<digits>` is the name this install gives the
  // earlier one on every platform, and one is left wherever removing it
  // failed.
  sweepAside(share.path);
  if (share.existsSync()) {
    final old = '${share.path}$aside';
    try {
      share.renameSync(old);
    } on FileSystemException {
      if (!windows) {
        rethrow;
      }
      for (final part in ['bin', 'lib']) {
        final into = p.join(share.path, part);
        clearHeld(Directory(into), aside, windows: windows);
        Directory(into).createSync(recursive: true);
        copyFiles(p.join(fresh, part), into, aside, windows: windows);
      }
      Directory(fresh).deleteSync(recursive: true);
      return;
    }
    try {
      Directory(fresh).renameSync(share.path);
    } on FileSystemException {
      // Put back rather than leave no install at all.
      Directory(old).renameSync(share.path);
      rethrow;
    }
    // The new install is in place, so a failure here is no failure of the
    // install: what could not be removed is left, at a name the next
    // install's sweep takes.
    try {
      clearHeld(Directory(old), aside, windows: windows);
    } on FileSystemException {
      // Left for the next install's sweep.
    }
    return;
  }
  Directory(p.dirname(share.path)).createSync(recursive: true);
  Directory(fresh).renameSync(share.path);
}

/// Who [cli]'s directory belongs to, as its mark says.
String _owner(DartCli cli) => 'cli ${cli.name}';
