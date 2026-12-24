/// What a command-line tool is to the install: the description a project
/// hands over, and the places it goes to.
///
/// @docImport 'bundle_conflicts.dart';
/// @docImport 'cli.dart';
/// @docImport 'on_path.dart';
library;

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'ownership.dart';

/// Command-line tools built by `dart build cli`, and what [cliInstall] needs
/// to know to install them.
///
/// Each bundle is what that command leaves: `bin/` with the executables and
/// `lib/` with the native libraries they load from `../lib`. Several bundles
/// install into one `bin/` and one `lib/`, so that every executable finds
/// every library where it looks — which is why a library two bundles both
/// carry has to be the same file ([conflictingLibraries]), and an executable
/// two of them carry too.
final class DartCli {
  const DartCli({
    required this.name,
    required this.bundles,
    required this.commands,
    this.retired = const [],
    this.foreignRetired = ForeignRetired.refuse,
    this.adopt,
    this.forbiddenLibraries = const {},
    this.afterInstall,
    this.beforeUninstall,
    this.afterUninstall,
  });

  /// The directory under `~/.local/share` the bundles go into.
  final String name;

  /// The bundles, from the root.
  final List<String> bundles;

  /// The commands put on `PATH`, each with the executable in a bundle's
  /// `bin/` it starts — both without `.exe`, which is added on Windows.
  final Map<String, String> commands;

  /// Commands an earlier version laid down and this one does not, removed by
  /// an install as well as an uninstall: a command left behind would go on
  /// starting a binary that is no longer there. Only where it is one an
  /// install laid down: a file of that name that is not is refused like any
  /// other on `PATH` ([installCli]).
  final List<String> retired;

  /// What an install does with a file under a [retired] name that it did
  /// not lay down: refuse, as for any command, or leave it and say so. The
  /// second is for a project whose earlier version removed whatever was
  /// there, so that somebody's own file under that name does not stop every
  /// install after the move.
  final ForeignRetired foreignRetired;

  /// What shows a `~/.local/share/<name>` without the install's mark to be
  /// this tool's own earlier install, to replace and remove like a marked
  /// one; null for none, which refuses it. [EarlierInstall.linked] takes a
  /// command or a retired one on `PATH` leading into it as that — on POSIX
  /// only, where a command is a link.
  final EarlierInstall? adopt;

  /// Native libraries a bundle must not carry, by the bundle as [bundles]
  /// writes it: a library the build pulled into the wrong one — a model only
  /// a server is to load, built into the client by a stray dependency —
  /// which the shared `lib/` would then hand to every executable. A bundle
  /// carrying one is refused before anything is copied.
  final Map<String, List<String>> forbiddenLibraries;

  /// A step of the project's after the install has succeeded — a stamp
  /// beside the executables, a key in a registry, a command the installed
  /// tool runs once — with the places it installed to. What it answers is
  /// what the install answers; it is not run where the install failed.
  final CliStep? afterInstall;

  /// A step of the project's before the uninstall removes anything, while
  /// what was installed is still there to run, with the places it is in.
  /// Run wherever the uninstall goes ahead, a machine with nothing installed
  /// included, so it is to be as tolerant as the uninstall; not run where
  /// the install is somebody else's. Anything but `0` stops the uninstall
  /// with nothing removed, and is what it answers.
  final CliStep? beforeUninstall;

  /// A step of the project's once the uninstall has done what it does,
  /// handed what that came to — a key in a registry to forget only where
  /// the tool is gone ([Uninstalled.removed]), say. Run where the uninstall
  /// answered `0`: after a removal, on a machine with nothing installed, and
  /// over an install that is somebody else's. What it answers is what the
  /// uninstall answers.
  final CliUninstallStep? afterUninstall;
}

/// A step a project adds to [installCli] or [uninstallCli]
/// ([DartCli.afterInstall], [DartCli.beforeUninstall]): run in [context],
/// with the [places] the tool is installed to, answering an [ExitCode].
typedef CliStep = Future<int> Function(VerbContext context, CliPlaces places);

/// A step a project adds after [uninstallCli] ([DartCli.afterUninstall]): a
/// [CliStep] handed as well what the uninstall came to.
typedef CliUninstallStep =
    Future<int> Function(
      VerbContext context,
      CliPlaces places,
      Uninstalled outcome,
    );

/// What [installCli] does with a file under a [DartCli.retired] name that is
/// not one it laid down ([DartCli.foreignRetired]).
enum ForeignRetired {
  /// Refuse the install, before anything changes, as for any command.
  refuse,

  /// Leave the file as it is, say so, and go on.
  leave,
}

/// Where a [DartCli] is installed for a person whose home is `home`.
final class CliPlaces {
  CliPlaces.of(DartCli cli, {required String home, required this.windows})
    : share = p.join(home, '.local', 'share', cli.name),
      bindir = p.join(home, '.local', 'bin'),
      bindirLib = p.join(home, '.local', 'lib');

  /// Whether executables carry `.exe` and are copied rather than linked.
  final bool windows;

  /// Where the bundles are laid down: one `bin/` and one `lib/`.
  final String share;

  /// The directory on `PATH`.
  final String bindir;

  /// On Windows, the libraries the copies in [bindir] load: `../lib` from
  /// them, as from any Dart executable. A link resolves past it on POSIX.
  final String bindirLib;

  /// The installed `bin/`.
  String get bin => p.join(share, 'bin');

  /// The installed `lib/`.
  String get lib => p.join(share, 'lib');

  /// [name] as this platform spells an executable.
  String exe(String name) => windows ? '$name.exe' : name;
}

/// What [uninstallCli] came to, whatever it answered.
enum Uninstalled {
  /// It removed something of this install's.
  removed,

  /// There was nothing of this install's to remove.
  nothing,

  /// The install there is somebody else's, and nothing was removed.
  foreign,
}
