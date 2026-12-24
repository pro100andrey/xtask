import 'dart:io';

import 'package:path/path.dart' as p;

import 'errors.dart';
import 'exit_codes.dart';
import 'model.dart';

/// Finding the program a task's `run:` names.
///
/// This is the one place in the engine that knows starting a program means
/// different things on three platforms. There is no shell in the
/// *description* of a task; it does not say the engine may be ignorant of the
/// operating system, and an engine that refuses the shell and stops there does
/// not run on the platform its portability argument was made for.
///
/// Everything the answer depends on is injected — the environment, whether
/// this is Windows, and whether a path names something startable. Not for
/// purity: the Windows branch is the one that matters and the machines this is
/// written on are not Windows, so a version reading `Platform.isWindows`
/// directly would ship its most important rule untested. That is how the
/// reference this was ported from, `resolveOnPath()` in Lake's
/// `step_runner.dart`, has to be read as well: right, and unprovable away from
/// the platform it is about.
final class ExecutableResolver {
  ExecutableResolver({
    required this.environment,
    required this.windows,
    required this.isRunnable,
    OperatingSystem? os,
  }) : os = os ?? (windows ? OperatingSystem.windows : OperatingSystem.linux),
       assert(
         os == null || (os == OperatingSystem.windows) == windows,
         'a resolver with Windows rules is on Windows, and only then',
       ),
       _paths = p.Context(style: windows ? p.Style.windows : p.Style.posix);

  /// The resolver for the machine this process is running on.
  factory ExecutableResolver.forHost() => ExecutableResolver(
    environment: Platform.environment,
    windows: Platform.isWindows,
    os: switch (Platform.operatingSystem) {
      'windows' => OperatingSystem.windows,
      'macos' => OperatingSystem.macos,
      // Every other POSIX host Dart runs on — Linux, Android, Fuchsia — is
      // `linux` to a file: the three names are the ones a file may write, and
      // a project restricting a task to Linux means the Unix it builds on.
      _ => OperatingSystem.linux,
    },
    isRunnable: Platform.isWindows ? _existsOnWindows : _executableOnPosix,
  );

  /// A copy of this resolver reading `PATH` and `PATHEXT` from [environment].
  ExecutableResolver withEnvironment(Map<String, String> environment) =>
      ExecutableResolver(
        environment: environment,
        windows: windows,
        os: os,
        isRunnable: isRunnable,
      );

  /// Where `PATH` and `PATHEXT` are read from.
  final Map<String, String> environment;

  /// Whether the rules are Windows' rules: `;` between `PATH` entries, and a
  /// bare name that may match `dart.bat`.
  final bool windows;

  /// Which operating system this is, for a task's `platforms:`.
  ///
  /// **Here, beside [windows], because it is the same fact and is injected
  /// the same way.** Read from `Platform` by the engine itself, the rule for
  /// the two machines a test does not run on would ship untested — and a test
  /// that leaves it out gets `linux`, or `windows` where it asked for Windows'
  /// rules, rather than whatever machine happens to run it.
  final OperatingSystem os;

  /// Whether this path names something that could actually be started.
  ///
  /// **Not "does a file exist".** `execvp` and `which` skip a file without an
  /// execute bit and keep walking `PATH`; a resolver that stops at the first
  /// name-match hands back a stale non-executable `/usr/local/bin/dart` and
  /// never reaches the real toolchain further along. The caller then gets a
  /// `ProcessException: Permission denied`, which is exit 1 territory — while
  /// the exit code table gives the missing-tool case 3 precisely so that "not
  /// installed" and "the code is broken" reach different people.
  ///
  /// Injected so the Windows cases can be tested at all: they are about paths
  /// that do not exist on the machine running them.
  final bool Function(String path) isRunnable;

  final p.Context _paths;

  /// What each written name was FOUND at, this run.
  ///
  /// Finding it costs a `stat` per directory on `PATH` — nineteen of them on
  /// an ordinary machine, about 39µs — asked once per `run:` body, per member
  /// under `each:`, and for every program a verb starts.
  ///
  /// **Hits only, and re-checked before they are handed back.** The answer CAN
  /// change while a run is happening: this is an engine whose `produced-by:`
  /// sets exist because tasks make things. A remembered miss reported a
  /// binary that a task had since compiled as "not installed, or not on PATH"
  /// — exit 3, about a file sitting on disk — and a remembered hit handed out
  /// the path of a program a `clean` had deleted, so the run answered 1 "could
  /// not be started" where the table has 3 for a missing tool, and those two
  /// are repaired by different people. One `stat` on the way out keeps the
  /// walk saved and the answer true.
  final _resolved = <(String, String), String>{};

  /// The default `PATHEXT`, used when the machine does not set a usable one.
  static const defaultPathExt = '.COM;.EXE;.BAT;.CMD';

  /// What Windows can hand to `CreateProcess` directly.
  ///
  /// The complement, not a list of shims, and that is the fix for a real bug:
  /// a closed `{.bat, .cmd}` was checked against an **open** `PATHEXT`, so a
  /// stock machine's `.VBS`, `.JS`, `.WSF` or `.MSC` resolved as executables
  /// and were then told they could be started directly. `CreateProcess` can no
  /// more start a `.ps1` than a `.bat`. Everything that is not one of these
  /// goes through the shell.
  static const directlyStartable = {'.exe', '.com'};

  /// Where [executable] is, or null when nothing on `PATH` answers to it.
  ///
  /// A null here is a **missing tool**, which has an exit code of its own
  /// because "Dart is not installed on this machine" and "the code is broken"
  /// are repaired by different people, and one exit code sends both to the
  /// same one.
  ///
  /// On Windows the answer is spelled the way `PATHEXT` is, not the way the
  /// disk is: a `dart.bat` found through the entry `.BAT` comes back as
  /// `dart.BAT`. NTFS does not care and the path starts either way, but
  /// `--dry-run` prints this string , so it is behaviour rather than an
  /// implementation detail, and a test pins it.
  String? resolve(String executable, {required String from}) {
    // **Keyed on the directory only where the directory is part of the
    // answer.** A bare name is looked up on `PATH`, which `from` does not
    // touch, so keying every lookup on the pair missed the cache once per
    // member of an `each:` — `in: packages/$each` gives each member its own
    // directory — and re-walked `PATH` for a result that could not differ.
    // That is the per-member cost this cache was added to remove.
    final key = (executable, _needsTheDirectory(executable) ? from : '');
    final remembered = _resolved[key];
    if (remembered != null && isRunnable(remembered)) {
      return remembered;
    }
    final found = _find(executable, from);
    if (found == null) {
      // Forgotten rather than remembered as absent: the next task may be the
      // one that writes it.
      _resolved.remove(key);
      return null;
    }
    return _resolved[key] = found;
  }

  String? _find(String executable, String from) {
    if (executable.isEmpty) {
      return null;
    }

    // A name that is already a path is used as given (a path is used as given):
    // the author said where it is. Relative to [from], which is where the body
    // runs — `Process.start` resolves a relative executable against the
    // directory it is handed, so this agrees with the run rather than with the
    // directory the command was typed in.
    //
    // The resolved path is what comes back, and it reaches `--dry-run` and
    // every echoed command line. That is deliberate: a name found on `PATH`
    // renders as `/usr/bin/dart` for the same reason, and `--dry-run` answers
    // what would happen on THIS machine.
    if (_isAPath(executable)) {
      final candidate = _paths.isAbsolute(executable)
          ? executable
          : _paths.normalize(_paths.joinAll([from, ..._written(executable)]));
      return isRunnable(candidate) ? candidate : null;
    }

    // Read once. They are getters over the environment, and leaving them
    // inside the loop re-split `PATHEXT` for every directory on `PATH`.
    final suffixes = _suffixesFor(executable);
    for (final directory in _searchPath) {
      for (final suffix in suffixes) {
        final candidate = _paths.join(directory, '$executable$suffix');
        if (isRunnable(candidate)) {
          return candidate;
        }
      }
    }
    return null;
  }

  /// Whether [executable] is a name that already says where it is.
  ///
  /// Whether a name is a path, asked once: the cache key, the resolution and
  /// the message all ask it, and a cache must not disagree with the answer it
  /// caches.
  bool _isAPath(String executable) => _paths.split(executable).length > 1;

  /// [written]'s segments, read the way the file writes them.
  ///
  /// **The file speaks POSIX and the machine may not.** Every path in
  /// `xtask.yaml` is written with `/`, because the file is committed and read
  /// on three platforms. Joined onto a native directory without re-splitting,
  /// `./tool/gen` came out as `C:\repo/tool/gen` — which Windows accepts and
  /// `--dry-run` then printed back at a reader as the plan, and which no
  /// comparison against a path this engine built any other way matches.
  /// `boundary.dart` draws the same line for `in:` and for `remove`.
  List<String> _written(String written) => p.posix.split(written);

  /// Whether the answer for [executable] can depend on where the body runs.
  ///
  /// Only a RELATIVE path can: a bare name is looked up on `PATH` and an
  /// absolute one is returned as written, and keying either on the directory
  /// stored one entry per member of an `each:` for a lookup that cannot
  /// differ — which is the cost the key was narrowed to remove.
  bool _needsTheDirectory(String executable) =>
      _isAPath(executable) && !_paths.isAbsolute(executable);

  /// Whether starting [resolvedPath] has to go through the system shell.
  ///
  /// True on Windows for anything that is not [directlyStartable]. `dart`,
  /// `flutter` and everything `dart pub global activate` installs are
  /// `.bat`/`.cmd` files there, and `CreateProcess` will not start one: the
  /// shell is what knows how. Dart's own documentation warns that such a file
  /// **may be launched by the OS in a system shell regardless of the caller's
  /// intent**, and that its arguments are then parsed by shell rules — so a
  /// caller that gets this answer owes its arguments an escaping pass, which
  /// is an obligation and not a precaution.
  ///
  /// Compared in lower case, and that is not tidiness. `PATHEXT` is spelled in
  /// capitals, so [resolve] hands back `dart.BAT`; a case-sensitive match
  /// answers wrongly for the exact file this method exists to recognise.
  bool needsShell(String resolvedPath) =>
      windows &&
      !directlyStartable.contains(_paths.extension(resolvedPath).toLowerCase());

  /// What to tell somebody whose machine cannot start [executable].
  ///
  /// Says where it looked, because the two cures are different: install the
  /// tool, or put the directory it is already in on `PATH`.
  String missingToolMessage(String executable, {required String from}) {
    if (_isAPath(executable)) {
      // **No suffix list here.** A name that is already a path is tried once,
      // exactly as written — `_find` appends nothing to it — so naming
      // `PATHEXT` would tell a Windows reader with `tool\\gen.bat` on disk
      // that it had been looked at and was not there.
      //
      // The directory is named, because the path is read relative to it and a
      // reader standing somewhere else cannot tell which `./tool/gen` was
      // meant. An absolute one says where it is by itself.
      final where = _paths.isAbsolute(executable)
          ? 'no file at `$executable`, or it is not executable'
          : 'no file at `$executable` under `$from`, or it is not executable';
      return '`$executable` is not installed, or is not on PATH — $where';
    }
    final tried = _suffixesFor(executable).where((s) => s.isNotEmpty);
    final suffixes = windows && tried.isNotEmpty
        ? ', with any of ${tried.join(', ')}'
        : '';
    return '`$executable` is not installed, or is not on PATH — nothing '
        'runnable by that name in the ${_searchPath.length} directories on '
        'PATH$suffixes';
  }

  List<String> get _searchPath => [
    for (final directory in (_lookup('PATH') ?? '').split(windows ? ';' : ':'))
      if (directory.isNotEmpty) directory,
  ];

  /// The suffixes to try for [executable], in order.
  List<String> _suffixesFor(String executable) {
    if (!windows) {
      return const [''];
    }

    // **Only when the name already carries an extension.** cmd.exe tries a
    // bare name with the `PATHEXT` entries and with nothing else; trying the
    // empty suffix first regardless is how `flutter` loses to `flutter.bat`.
    // The Flutter SDK ships both in `bin\` — a POSIX `sh` script beside the
    // batch shim — and nodejs ships `npm` beside `npm.cmd`, so this misses on
    // exactly the two tools this exists for. What comes
    // back then is a shell script with no PE header, reported as
    // ERROR_BAD_EXE_FORMAT rather than as anything the resolver explains.
    final named = _paths.extension(executable).isNotEmpty ? [''] : <String>[];

    // An empty `PATHEXT` is not an absent one to `??`, but it is to Windows,
    // which falls back to its default. Without this, `PATHEXT=` collapses the
    // list to the bare name and `dart` is reported missing with `dart.bat`
    // sitting right there — code 3, "not installed", for an installed tool.
    final configured = _lookup('PATHEXT');
    final pathExt = (configured == null || configured.trim().isEmpty)
        ? defaultPathExt
        : configured;

    return [...named, ...pathExt.split(';').where((s) => s.isNotEmpty)];
  }

  /// Windows environment variable names are case-insensitive, and the real
  /// variable is spelled `Path`. `Platform.environment` already hides that on
  /// Windows; a map supplied by a test does not, and a lookup that works on
  /// the machine but not in the test is worse than either.
  String? _lookup(String name) {
    final direct = environment[name];
    if (direct != null || !windows) {
      return direct;
    }
    for (final entry in environment.entries) {
      if (entry.key.toUpperCase() == name) {
        return entry.value;
      }
    }
    return null;
  }
}

/// A file with an execute bit, on a platform that has them.
bool _executableOnPosix(String path) {
  final stat = FileStat.statSync(path);
  if (stat.type != FileSystemEntityType.file) {
    return false;
  }
  // Any of owner, group or other — `which` does not ask whose bit it is
  // either, and asking would need the process's own uid and groups.
  return stat.mode & 0x49 != 0;
}

/// On Windows the execute bit does not exist; what makes a file startable is
/// its extension, and [ExecutableResolver._suffixesFor] has already decided
/// that before this is asked.
bool _existsOnWindows(String path) =>
    FileStat.statSync(path).type == FileSystemEntityType.file;

/// Characters `cmd.exe` acts on rather than passes along.
///
/// `%` among them: `%PATH%` in an argument reaches a batch file as whatever
/// this machine's `PATH` is, expanded on the command line before the file
/// sees it. `\r` and `\n` end the command line in `cmd.exe`, letting a second
/// line run as another command; `!` triggers delayed variable expansion in
/// batch wrappers that enable `ENABLEDELAYEDEXPANSION`.
const _cmdMetacharacters = {
  '&',
  '|',
  '<',
  '>',
  '^',
  '(',
  ')',
  '"',
  '%',
  '!',
  '\r',
  '\n',
};

/// Human-readable label for a rejected [character] in a batch-shim diagnostic,
/// keeping control characters on a single line.
String shellCharacterLabel(String character) => switch (character) {
  '\r' => r'\r',
  '\n' => r'\n',
  _ => character,
};

/// Why `cmd.exe` would act on [character].
String shellCharacterReason(String character) => switch (character) {
  '%' => 'read as the start of a `%NAME%` the shell replaces with a variable',
  '!' => 'read as delayed `!NAME!` variable expansion',
  '\r' || '\n' => 'read as a command separator',
  _ => 'read as a shell operator',
};

/// [argument] escaped for single-line diagnostics when it holds CR or LF.
String sanitizeShellArgument(String argument) =>
    argument.replaceAll('\r', r'\r').replaceAll('\n', r'\n');

/// Refuses an argument the shell would reinterpret, when the shell is
/// unavoidable — the batch-shim rule.
///
/// A batch shim cannot be started by `CreateProcess`, so `cmd.exe` parses its
/// arguments whatever the caller intended. Quoting for both layers is
/// unverifiable from a machine that is not Windows, and passing them through
/// lets `&` end the command and start another one silently — so this refuses,
/// names the character and says what it would have done.
///
/// The cost is a task that wants `&` in an argument to a `.bat`, which it can
/// have by pointing at a `.exe` or by becoming a verb. A stated limit rather
/// than an untested claim of correctness.
void refuseShellMetacharacters(
  String task,
  String executable,
  List<String> arguments,
) {
  if (shellMetacharacterIn([executable]) case (
    :final argument,
    :final character,
  )) {
    throw RunFailure(
      ExitCode.invalidFile,
      'task `$task` starts batch file `${sanitizeShellArgument(argument)}`, '
      'whose path holds `${shellCharacterLabel(character)}` — Windows starts '
      'one through `cmd.exe` whatever the caller asks for, and it would be '
      '${shellCharacterReason(character)}. Put the real executable or a clean '
      'path ahead of it on PATH, or make this task a verb',
    );
  }
  if (shellMetacharacterIn(arguments) case (
    :final argument,
    :final character,
  )) {
    throw RunFailure(
      ExitCode.invalidFile,
      'task `$task` passes `${sanitizeShellArgument(argument)}` to '
      '`$executable`, which is a batch file. Windows starts one through the '
      'shell whatever the caller asks for, so '
      '`${shellCharacterLabel(character)}` in that argument would be '
      '${shellCharacterReason(character)} rather than as text. Point the '
      'task at a real executable, or make it a verb — a Dart function is '
      'where logic belongs anyway',
    );
  }
}

/// The first of [arguments] holding a character `cmd.exe` acts on, with the
/// character; null where there is none — the batch-shim rule's question,
/// which each caller refuses in its own words.
({String argument, String character})? shellMetacharacterIn(
  List<String> arguments,
) {
  for (final argument in arguments) {
    for (final character in _cmdMetacharacters) {
      if (argument.contains(character)) {
        return (argument: argument, character: character);
      }
    }
  }
  return null;
}

/// The file [program] starts as from [from], and whether a shell stands
/// between it and [arguments] — refused where nothing answers to the name, or
/// where that shell would reinterpret an argument.
///
/// One function for a `run:` body and for what a verb starts, so that the two
/// cannot come to disagree about what may start. [arguments] is asked only
/// once the program has been found: an absent tool is said before anything
/// about what it would have been given.
///
/// Throws [RunFailure].
({String executable, List<String> arguments, bool runInShell}) locate(
  ExecutableResolver resolver, {
  required String task,
  required String program,
  required String from,
  required List<String> Function() arguments,
}) {
  final executable = resolver.resolve(program, from: from);
  if (executable == null) {
    throw RunFailure(
      ExitCode.missingTool,
      'task `$task`: ${resolver.missingToolMessage(program, from: from)}',
    );
  }
  final given = arguments();
  final runInShell = resolver.needsShell(executable);
  if (runInShell) {
    refuseShellMetacharacters(task, executable, given);
  }
  return (executable: executable, arguments: given, runInShell: runInShell);
}
