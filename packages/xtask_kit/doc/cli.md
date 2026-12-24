# Installing command-line tools

`cliInstall` and `cliUninstall` install what `dart build cli` leaves — a
bundle with `bin/` and `lib/` — for whoever runs the task, and remove it
again:

```dart
const cli = DartCli(
  name: 'mytool',
  bundles: ['build/cli/bundle', 'build/server/bundle'],
  commands: {'mytool': 'mytool', 'mytool-server': 'server'},
);

exitCode = await runXtask(
  args,
  verbs: {'install': cliInstall(cli), 'uninstall': cliUninstall(cli)},
);
```

```yaml
version: 1

tasks:
  build-cli:
    desc: build the command-line bundle
    run: [dart, build, cli]

  install:
    desc: put mytool on your PATH
    needs: [build-cli]
    do: install

  uninstall:
    desc: remove what install laid down
    do: uninstall
```

## Where it goes

Every bundle goes into one `~/.local/share/<name>/bin` and one `.../lib`, so
each executable finds every native library at `../lib`, where a Dart
executable looks. That makes a library — or an executable — two bundles carry
under one name a conflict unless it is the same file, and the install refuses
one that is not, before anything is copied. The bundles are copied into
`<name>.new` beside the earlier install and swapped in once the copy is whole,
so a copy that fails halfway leaves the earlier install working and answers
`1`, naming the file; an uninstall removes the `<name>.new` it leaves. Once
the new install is in place it has succeeded: an earlier one that cannot be
removed stays as `<name>.old-<time>`, and the next install removes it.

The directory carries a `.xtask_kit` file naming the tool, the mark that
tells it from a `~/.local/share/<name>` somebody else made: `~/.local/share`
is every application's, and the install refuses a `<name>` there without the
mark — before anything is copied — rather than replace it. The uninstall
leaves such a directory whole, and what on `PATH` links into it, says why,
and answers `0`.

Each command goes to `~/.local/bin`: a link on Linux and macOS, a copy on
Windows — no symlink without developer mode — with the libraries copied to
`~/.local/lib`, which is `../lib` from the copy.

On Windows, shared native libraries in `~/.local/lib` are tracked across all
`xtask_kit`-installed CLI tools in `~/.local/share`: installing refuses to
overwrite a differing library that belongs to another installed CLI tool or an
unknown owner, upgrading retires libraries dropped by the new release when no
other tool uses them, and uninstalling leaves shared libraries untouched while
another installed tool still carries them.

## What is somebody else's

That directory is not only this tool's, so the install replaces only what it
laid down there: on Linux and macOS a link into `~/.local/share/<name>` — not
one pipx or `uv tool` made — on Windows a copy of an executable the earlier
install holds, written as `<command>.new` and renamed into place so that a
copy cut off halfway does not pass for somebody else's. Anything else of a
command's name is somebody else's; the install refuses, naming it, and the
uninstall leaves it and says so.

`retired:` names commands an earlier version put on `PATH` and this one does
not; both verbs remove them, under the same rule as any other command. A file
under a retired name that the install did not lay down is refused like any
other, unless `foreignRetired: ForeignRetired.leave` says to leave it: the
install then goes on and says it left it. That is for a project whose earlier
version removed whatever was there, so somebody's own file under that name
would otherwise stop every install after the move.

`adopt:` takes a `~/.local/share/<name>` without the mark as this tool's own
— the install a project's verbs laid down before it used this package — on
the evidence an `EarlierInstall` names: `linked: true`, a command or a retired
one on `PATH` linking into it (on Linux and macOS, where a command is a link),
or `files:`, a file from the directory only that install wrote, such as
`files: ['bin/BUILD']`. Either is enough for both verbs to treat it as
marked; without it, the directory is refused as before.

## A library a bundle must not carry

A shared `lib/` hands every library in it to every executable, so a library
the build pulled into the wrong bundle — a model only a server is to load,
built into the client through a stray dependency — is installed for both.
`forbiddenLibraries:` names, by the bundle as `bundles:` writes it, what that
bundle must not carry; the install refuses one that does, before anything is
copied:

```dart
const cli = DartCli(
  // ...
  forbiddenLibraries: {
    'build/cli/bundle': ['libmodel.so', 'libmodel.dylib', 'model.dll'],
  },
);
```

## Steps of the project's own

`afterInstall:` and `beforeUninstall:` are a project's steps around the
install, each a `CliStep` handed the verb's context and the `CliPlaces` the
tool is installed to — a build stamp beside the executables, a key in a
registry, a command the installed tool runs once — so that they need no verb
wrapped around these:

```dart
Future<int> stamp(VerbContext context, CliPlaces places) async {
  File(p.join(places.bin, 'BUILD')).writeAsStringSync('built from source\n');
  return 0;
}

const cli = DartCli(
  // ...
  afterInstall: stamp,
);
```

`afterInstall` runs once the install has succeeded, after the lines about
`PATH`, and what it answers is what the install answers; a failed install
does not run it. `beforeUninstall` runs before the uninstall removes
anything, while what was installed is still there to run — on a machine with
nothing installed too, so it is to be as tolerant as the uninstall — and not
over an install that is somebody else's. Anything but `0` from it stops the
uninstall with nothing removed, and is what the uninstall answers.

`afterUninstall:` runs once the uninstall has answered `0`, handed what it
came to as well — `Uninstalled.removed`, `nothing` or `foreign` — since the
exit code is `0` for all three. A key that names the tool is to be forgotten
only where the tool is gone:

```dart
Future<int> forget(
  VerbContext context,
  CliPlaces places,
  Uninstalled outcome,
) async {
  if (outcome == Uninstalled.removed) {
    // forget the key that names the tool
  }
  return 0;
}
```

What it answers is what the uninstall answers.

## Refusals and exit codes

Neither verb takes an argument after `--`, and a `forbiddenLibraries:` naming
a bundle that is not in `bundles:` is a mistake in the description: both are
`2`. The install refuses with `1`, before anything is copied, without `HOME` (on
Windows, `USERPROFILE`), where a bundle has not been built, where a command
starts an executable no bundle has, where a bundle carries a library
`forbiddenLibraries:` keeps out of it, where two bundles carry different files
of one name, where a shared library in Windows `~/.local/lib` conflicts with
another tool or foreign file, where a command's place on `PATH` is somebody else's, and where
`~/.local/share/<name>` is. A file
it cannot copy or remove answers `1` too, naming it; so does an uninstall
without `HOME`. `0` is the tool installed, or removed.

## On Windows

A running executable cannot be deleted but can be renamed, so what the install
cannot remove it moves aside as `<file>.old-<time>`, and the next install
removes what nothing holds any more — only names of exactly that shape, and
only on Windows; elsewhere nothing is moved aside, and a `.old-` file is
somebody's backup. It is meant to reinstall the
tool an editor is running; this package's own suite runs on Windows but does
not hold a file open while it does.

## As functions

`installCli` and `uninstallCli` are the same work as functions, for an install
that does more after it: call it first, and go on where it answers `0`.
`uninstallCliWithOutcome` is `uninstallCli` answering what it came to as
well, as `(code: 0, outcome: Uninstalled.removed)`.
