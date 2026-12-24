import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xtask/src/terminal_writer.dart';

/// A sink that keeps its lines, and is bound while a flush is in flight, as
/// an [IOSink] is.
final class _Sink implements IOSink {
  final lines = <String>[];

  /// What the next [writeln] throws.
  Object? failure;

  final closing = Completer<void>();
  Completer<void>? flushing;

  @override
  Future<void> get done => closing.future;

  @override
  void writeln([Object? object = '']) {
    if (flushing != null) {
      throw StateError('StreamSink is bound to a stream');
    }
    if (failure case final thrown?) {
      // ignore: only_throw_errors, the test's own choice of failure
      throw thrown;
    }
    lines.add('$object');
  }

  @override
  Future<void> flush() {
    final flush = flushing = Completer<void>();
    return flush.future;
  }

  void settle() {
    final flush = flushing!;
    flushing = null;
    flush.complete();
  }

  @override
  void noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

/// The error a write to a pipe whose reader has gone raises here.
FileSystemException get _brokenPipe => FileSystemException(
  'writeFrom failed',
  '',
  OSError('Broken pipe', Platform.isWindows ? 232 : 32),
);

FileSystemException get _fullDisk => const FileSystemException(
  'writeFrom failed',
  '',
  OSError('No space left on device', 28),
);

void main() {
  // ignore: close_sinks, a fake with nothing to close
  late _Sink sink;

  setUp(() => sink = _Sink());

  test('a write to a closed pipe stops the writing, and throws nothing', () {
    final writer = TerminalWriter(sink)..write('one');
    sink.failure = _brokenPipe;
    writer.write('two');
    sink.failure = null;
    writer.write('three');

    expect(writer.gone, isTrue);
    expect(sink.lines, ['one']);
  });

  test('a closed pipe reported after the write stops it the same', () async {
    final writer = TerminalWriter(sink);
    sink.closing.completeError(_brokenPipe);
    await pumpEventQueue();
    writer.write('one');

    expect(writer.gone, isTrue);
    expect(sink.lines, isEmpty);
  });

  test('any other failure of a write is the caller to hear of', () {
    final writer = TerminalWriter(sink);
    sink.failure = _fullDisk;

    expect(() => writer.write('one'), throwsA(isA<FileSystemException>()));
    expect(writer.gone, isFalse);
  });

  test('and reported after the write, is left unhandled', () async {
    final unhandled = <Object>[];
    late TerminalWriter writer;
    runZonedGuarded(() {
      // A sink of its own, so that `done` is claimed in the zone that hears.
      // ignore: close_sinks, a fake with nothing to close
      final own = _Sink();
      writer = TerminalWriter(own);
      own.closing.completeError(_fullDisk);
    }, (error, _) => unhandled.add(error));
    await pumpEventQueue();

    expect(unhandled, hasLength(1));
    expect(writer.gone, isFalse);
  });

  test('what is written during a flush is held, and goes out in order when '
      'it has settled', () async {
    final writer = TerminalWriter(sink)..write('one');
    var flushed = false;
    final flush = writer.flush().then((_) => flushed = true);
    writer
      ..write('two')
      ..write('three');
    expect(sink.lines, ['one']);

    sink.settle();
    await pumpEventQueue();
    expect(sink.lines, ['one', 'two', 'three']);
    expect(flushed, isFalse, reason: 'the held lines are flushed too');

    sink.settle();
    await flush;
    expect(flushed, isTrue);
  });
}
