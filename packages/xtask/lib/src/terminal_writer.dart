/// This process's two output streams, and what is asked of the terminal behind
/// them.
library;

import 'dart:async';
import 'dart:io';

import 'markers.dart';
import 'process.dart' show isAClosedPipe;
import 'style.dart';

/// The writer on this process's standard output.
///
/// Given [environment], it asks the terminal's width when an inheriting child
/// may have left the cursor mid-line — only on an interactive ANSI terminal,
/// never on a pipe, `TERM=dumb`, the legacy Windows console, or GitHub
/// Actions' workflow-command stream.
TerminalWriter standardOutput([
  Map<String, String> environment = const {},
]) => TerminalWriter(
  stdout,
  columns:
      LogMarkers.forHost(environment) is! GitHubMarkers &&
          terminalDrawsAnsi(
            environment: environment,
            terminal: stdout.hasTerminal,
            ansiEscapes: stdout.supportsAnsiEscapes,
            windows: Platform.isWindows,
          )
      ? _stdoutColumns
      : null,
);

int? _stdoutColumns() {
  try {
    final columns = stdout.terminalColumns;
    return columns > 0 ? columns : null;
  } on StdoutException {
    return null;
  }
}

/// The writer on this process's standard error.
TerminalWriter standardError() => TerminalWriter(stderr);

/// The style of what is written to standard output, as [environment] and the
/// terminal there have it.
Style standardOutputStyle(Map<String, String> environment) => Style.choose(
  environment: environment,
  terminal: stdout.hasTerminal,
  ansiEscapes: stdout.supportsAnsiEscapes,
  windows: Platform.isWindows,
);

/// Writing a line to a sink, and the one place that knows whether anybody is
/// still reading it.
///
/// **`xtask --list | head -2` is an ordinary thing to type.** `head` closes the
/// pipe as soon as it has what it wants, and the next write raises
/// `FileSystemException: Broken pipe` — which nothing caught, so the run ended
/// on a stack trace and exit 255, a number the exit code table does not have,
/// for output that arrived exactly as asked. Every well-behaved command
/// answers a closed pipe by stopping, and this is how it stops: the remaining
/// lines go nowhere, because there is nowhere for them to go.
///
/// **A value rather than a closure, because the fact outlives the write.** The
/// writer stops when the reader goes away; so must the starter, which
/// otherwise flushes a descriptor nobody reads and hands it to every child it
/// inherits into. Asked twice, in two places, that becomes two answers to one
/// question, and two answers to one question is two things that can disagree.
final class TerminalWriter {
  TerminalWriter(this._sink, {this._columns}) {
    // **Claimed up front, because the write is not where it surfaces.** An
    // `IOSink` is asynchronous: `writeln` returns before the bytes reach the
    // pipe, so a `try` around it catches nothing and the failure arrives later
    // as an unhandled error that ends the process at 255. Claiming `done` is
    // what makes a closed pipe ours to ignore.
    //
    // **And only a closed pipe.** Marking every sink error handled would
    // swallow the ones that matter: `xtask check > report.txt` on a full disk
    // would write a truncated report and answer 0, with nothing on stderr — a
    // green result nobody checked, which is the failure this whole tool is
    // against. Anything else is left unhandled, exactly as loud as it was.
    unawaited(
      _sink.done.catchError(
        (Object error) => _closed = true,
        test: isAClosedPipe,
      ),
    );
  }

  final IOSink _sink;
  final int? Function()? _columns;
  var _closed = false;
  var _dirty = false;
  var _midLine = false;
  Future<void>? _pendingFlush;

  /// Lines written while a flush was in flight, in the order they were
  /// written.
  final _held = <String>[];

  /// Whether the reader has gone away.
  bool get gone => _closed;

  /// Records that an inheriting child process has written (or is running and
  /// may write) directly to this terminal descriptor, so the cursor may no
  /// longer sit at column 1.
  void noteExternalOutput() {
    if (!_closed && _columns != null) {
      _midLine = true;
    }
  }

  String _consumeFreshLinePrefix() {
    if (!_midLine) {
      return '';
    }
    _midLine = false;
    final width = _columns?.call();
    if (width == null || width <= 0) {
      return '';
    }
    return '${' ' * width}\r\x1B[K';
  }

  /// Flushes the sink, holding back what is written until it has settled.
  ///
  /// **The starter's ordering flush, so that the window it opens is visible
  /// from here.** The flush exists to put this process's buffered lines ahead
  /// of an inheriting child's direct ones, and for as long as it is in flight
  /// the sink is bound: a `writeln` then throws rather than writes. Held
  /// lines go out in order the moment it settles, which is what the flush was
  /// asked for in the first place.
  ///
  /// The hold lasts as long as the real flush and not a moment less. A caller
  /// may stop WAITING on this — the starter bounds it, because a flush on a
  /// pipe whose reader has gone can return a future nothing completes — but
  /// the sink is bound until it settles either way, so releasing the hold at
  /// a deadline would only put the crash back. Where that future never
  /// settles there is no reader left, `done` latches [gone], and a held line
  /// had nowhere to go.
  Future<void> flush() async {
    var flushedOnce = false;
    while (!_closed) {
      if (_pendingFlush case final pending?) {
        await pending;
        flushedOnce = true;
        continue;
      }
      if (_midLine) {
        final prefix = _consumeFreshLinePrefix();
        if (prefix.isNotEmpty) {
          try {
            _dirty = true;
            _sink.write(prefix);
          } on FileSystemException catch (error) {
            if (!isAClosedPipe(error)) {
              rethrow;
            }
            _closed = true;
            break;
          }
        }
      }
      if (flushedOnce && !_dirty && _held.isEmpty) {
        break;
      }
      _dirty = false;
      flushedOnce = true;
      await (_pendingFlush = _sink.flush().whenComplete(_letHeldOut));
    }
  }

  void _letHeldOut() {
    _pendingFlush = null;
    if (_held.isEmpty) {
      return;
    }
    final waiting = List<String>.of(_held);
    _held.clear();
    waiting.forEach(write);
  }

  void write(String line) {
    if (_closed) {
      return;
    }
    if (_pendingFlush != null) {
      _held.add(line);
      return;
    }
    try {
      _dirty = true;
      final prefix = _consumeFreshLinePrefix();
      _sink.writeln(prefix.isEmpty ? line : '$prefix$line');
    } on FileSystemException catch (error) {
      if (!isAClosedPipe(error)) {
        rethrow;
      }
      _closed = true;
    }
  }
}
