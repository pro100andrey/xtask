import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xtask/src/terminal_writer.dart';

/// A sink that keeps its lines, and is bound while a flush is in flight, as
/// an [IOSink] is.
final class _Sink implements IOSink {
  final lines = <String>[];
  final writes = <String>[];

  /// What the next [write] or [writeln] throws.
  Object? failure;

  final closing = Completer<void>();
  Completer<void>? flushing;

  @override
  Future<void> get done => closing.future;

  @override
  void write(Object? object) {
    if (flushing != null) {
      throw StateError('StreamSink is bound to a stream');
    }
    if (failure case final thrown?) {
      // ignore: only_throw_errors, the test's own choice of failure
      throw thrown;
    }
    writes.add('$object');
  }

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

  test('after external output, the next line starts with a fresh-line wrap '
      'prefix once', () {
    final prefix = '${' ' * 40}\r\x1B[K';
    TerminalWriter(sink, columns: () => 40)
      ..noteExternalOutput()
      ..write('xtask: received SIGINT')
      ..write('after');

    expect(sink.lines, ['${prefix}xtask: received SIGINT', 'after']);
    expect(sink.writes, isEmpty);
  });

  test('after external output, flush resets the line once before another '
      'inheriting child starts', () async {
    final prefix = '${' ' * 40}\r\x1B[K';
    final writer = TerminalWriter(sink, columns: () => 40)
      ..noteExternalOutput();

    final first = writer.flush();
    expect(sink.writes, [prefix]);
    sink.settle();
    await first;

    final second = writer.flush();
    expect(sink.writes, [prefix]);
    sink.settle();
    await second;
  });

  test(
    'without a positive terminal width, external output adds no prefix',
    () async {
      final plain = TerminalWriter(sink)
        ..noteExternalOutput()
        ..write('one');
      final firstFlush = plain.flush();
      sink.settle();
      await firstFlush;

      // ignore: close_sinks, a fake with nothing to close
      final zeroSink = _Sink();
      final zero = TerminalWriter(zeroSink, columns: () => 0)
        ..noteExternalOutput()
        ..write('two');
      final secondFlush = zero.flush();
      zeroSink.settle();
      await secondFlush;

      expect(sink.lines, ['one']);
      expect(sink.writes, isEmpty);
      expect(zeroSink.lines, ['two']);
      expect(zeroSink.writes, isEmpty);
    },
  );

  test('external output noted during a flush prefixes the first held line '
      'when it settles', () async {
    final prefix = '${' ' * 40}\r\x1B[K';
    final writer = TerminalWriter(sink, columns: () => 40)..write('before');
    final flush = writer.flush();
    writer
      ..noteExternalOutput()
      ..write('held-one')
      ..write('held-two');
    expect(sink.lines, ['before']);
    expect(sink.writes, isEmpty);

    sink.settle();
    await pumpEventQueue();
    expect(sink.lines, ['before', '${prefix}held-one', 'held-two']);
    expect(sink.writes, isEmpty);

    sink.settle();
    await flush;
  });

  test('a broken pipe while flushing the fresh-line prefix stops writing and '
      'throws nothing', () async {
    final writer = TerminalWriter(sink, columns: () => 40)
      ..noteExternalOutput();
    sink.failure = _brokenPipe;

    await writer.flush();
    sink.failure = null;
    writer.write('later');

    expect(writer.gone, isTrue);
    expect(sink.writes, isEmpty);
    expect(sink.lines, isEmpty);
  });
}
