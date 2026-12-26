/// A run sent a real signal: what it stops, what it answers, and what it
/// leaves behind — which must be nothing.
///
/// **POSIX only.** Windows has no `SIGTERM`, and a Ctrl-C cannot be sent to
/// one process from another; what it gets is said in
/// doc/internals-and-platforms.md.
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'helpers.dart';

/// A body that writes its pid and waits a minute. `exec`, so the pid it
/// writes is the process the engine started.
const _holds = r"run: [sh, -c, 'echo $$ > body.pid; exec sleep 60']";

void main() {
  late Directory root;

  // Every pid a test read, killed by the teardown whatever the test found:
  // a failing run must not leave the sleeps it is about behind.
  late List<int> seen;

  setUp(() {
    root = tempRepo('signals');
    seen = [];
    addTearDown(() {
      for (final pid in seen) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
    });
  });

  /// Waits for the file at [path] in the repository to hold a pid.
  Future<int> pidIn(String path) async {
    final file = File(p.join(root.path, path));
    for (var tries = 0; tries < 300; tries++) {
      if (file.existsSync()) {
        if (int.tryParse(file.readAsStringSync().trim()) case final read?) {
          seen.add(read);
          return read;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    fail('`$path` was never written');
  }

  /// Whether process [pid] is still there, a zombie not counting.
  bool alive(int pid) {
    final status = File('/proc/$pid/status');
    if (status.existsSync()) {
      return !RegExp(r'State:\s+Z').hasMatch(status.readAsStringSync());
    }
    // Not Linux: `kill -0` answers whether the pid can be signalled.
    return Process.runSync('kill', ['-0', '$pid']).exitCode == 0;
  }

  /// The engine on [args] in the repository, through [withSignalDefaults].
  Future<({Process run, StringBuffer said})> engine(List<String> args) async {
    final run = await Process.start('python3', [
      '-c',
      withSignalDefaults,
      Platform.resolvedExecutable,
      'run',
      p.join(Directory.current.path, 'test', 'fixtures', 'engine.dart'),
      ...args,
    ], workingDirectory: root.path);
    final said = StringBuffer();
    run.stdout.transform(utf8.decoder).listen(said.write);
    run.stderr.transform(utf8.decoder).listen(said.write);
    return (run: run, said: said);
  }

  /// Sends [signal] to the engine, and answers with the code it ends with.
  Future<int> send(
    ProcessSignal signal,
    ({Process run, StringBuffer said}) engine,
  ) async {
    Process.killPid(await pidIn('engine.pid'), signal);
    return engine.run.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () => fail('the engine did not end:\n${engine.said}'),
    );
  }

  void file(String yaml) =>
      File(p.join(root.path, 'xtask.yaml')).writeAsStringSync(yaml);

  for (final (signal, code) in [
    (ProcessSignal.sigterm, 143),
    (ProcessSignal.sigint, 130),
  ]) {
    test(
      '$signal stops the body, leaves no orphan and answers $code',
      () async {
        file('version: 1\ntasks:\n  hold: {desc: x, $_holds}\n');
        final started = await engine(['hold', '--report', 'run.json']);
        final body = await pidIn('body.pid');

        final answered = await send(signal, started);

        expect(alive(body), isFalse, reason: 'the body was left running');
        expect(
          answered,
          code,
          reason: '128 and the signal, as a shell says it\n${started.said}',
        );
        final report =
            jsonDecode(File(p.join(root.path, 'run.json')).readAsStringSync())
                as Map<String, Object?>;
        expect(report['complete'], isTrue, reason: 'the run got to its end');
        expect(report['code'], code);
        final hold = (report['tasks']! as List<Object?>).single! as Map;
        expect(hold['result'], 'not-run');
        expect(
          hold['why'],
          'stopped part-way: the run received ${signal.name}',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  test('a task a failure stopped is not said to have been stopped by a '
      'signal that came later', () async {
    // `b` is stopped when `a` fails; the signal comes while `c` still runs.
    // Asked when the run ended, the cause was the signal for both.
    file(
      'version: 1\n'
      'tasks:\n'
      "  a: {desc: x, run: [sh, -c, 'while [ ! -f b.pid ]; do sleep 0.05; "
      "done; exit 1']}\n"
      r"  b: {desc: x, interruptible: true, run: [sh, -c, 'echo $$ > b.pid; "
      "exec sleep 60']}\n"
      r"  c: {desc: x, run: [sh, -c, 'echo $$ > c.pid; exec sleep 60']}"
      '\n'
      '  all: {desc: x, needs: [a, b, c]}\n',
    );
    final started = await engine(['all', '-j', '3', '--report', 'run.json']);
    final b = await pidIn('b.pid');
    await pidIn('c.pid');
    for (var tries = 0; alive(b) && tries < 300; tries++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(alive(b), isFalse, reason: '`a` failing stops `b`');

    expect(await send(ProcessSignal.sigint, started), 130);
    final report =
        jsonDecode(File(p.join(root.path, 'run.json')).readAsStringSync())
            as Map<String, Object?>;
    final why = {
      for (final task
          in (report['tasks']! as List<Object?>).cast<Map<String, Object?>>())
        task['task']: task['why'],
    };
    expect(
      why['b'],
      'stopped part-way: an earlier failure had already answered the run',
      reason: '${started.said}',
    );
    expect(why['c'], 'stopped part-way: the run received SIGINT');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('under -j every member of an `each:` is stopped', () async {
    for (final member in ['a', 'b']) {
      Directory(p.join(root.path, 'pkg', member)).createSync(recursive: true);
    }
    file(
      'version: 1\n'
      'sets:\n  pkgs: {include: [pkg/*]}\n'
      'tasks:\n'
      '  hold: {desc: x, each: pkgs, in: \$each, $_holds}\n',
    );
    final started = await engine(['hold', '-j', '2']);
    final members = [
      await pidIn('pkg/a/body.pid'),
      await pidIn('pkg/b/body.pid'),
    ];

    expect(await send(ProcessSignal.sigterm, started), 143);
    for (final pid in members) {
      expect(alive(pid), isFalse, reason: 'member $pid was left running');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a verb is waited for, and the program it started is stopped', () async {
    // A verb is Dart, and nothing outside it can stop it. What it started
    // can be, and the verb then carries on with the code it was handed.
    file('version: 1\ntasks:\n  hold: {desc: x, do: hold}\n');
    final started = await engine(['hold']);
    final body = await pidIn('body.pid');

    expect(await send(ProcessSignal.sigterm, started), 143);
    expect(alive(body), isFalse, reason: 'the program was left running');
    expect(
      '${started.said}',
      allOf(
        contains('the verb went on after its program, which answered 130'),
        contains('task `hold` was stopped: the run received SIGTERM'),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a verb gives back what it took after the signal, and a second one '
      'does not cut that short', () async {
    // The cleanup waits to be told to go on, so the second signal is sent
    // while it runs.
    file(
      'version: 1\ntasks:\n  hold:\n    desc: x\n    do: borrow\n'
      r"    args: ['echo $$ > cleanup.pid; "
      "while [ ! -f proceed ]; do sleep 0.05; done; echo returned']"
      '\n',
    );
    final started = await engine(['hold']);
    await pidIn('body.pid');
    final signalled = await pidIn('engine.pid');
    Process.killPid(signalled, ProcessSignal.sigint);
    final cleanup = await pidIn('cleanup.pid');
    Process.killPid(signalled, ProcessSignal.sigint);
    Process.killPid(signalled); // SIGTERM
    expect(alive(cleanup), isTrue);
    File(p.join(root.path, 'proceed')).createSync();

    expect(
      await started.run.exitCode.timeout(const Duration(seconds: 30)),
      130,
      reason: '${started.said}',
    );
    expect('${started.said}', contains('given back: 0 returned'));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a cleanup that hangs is stopped at its limit, and the run still '
      'answers the signal', () async {
    file('version: 1\ntasks:\n  hold: {desc: x, do: give-up}\n');
    final started = await engine(['hold']);
    await pidIn('body.pid');

    expect(await send(ProcessSignal.sigterm, started), 143);
    expect('${started.said}', contains('given back: 124'));
    expect(alive(await pidIn('cleanup.pid')), isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('interactive: true ignores SIGINT while running and still exits on '
      'SIGTERM', () async {
    // Part 1: SIGINT to engine.pid does not abort an interactive child;
    // touching proceed lets it finish cleanly with exit code 0.
    file(r'''
version: 1
tasks:
  repl:
    desc: x
    interactive: true
    run: [sh, -c, 'trap "" INT; echo $$ > body.pid; while [ ! -f proceed ]; do sleep 0.05; done; exit 0']
''');
    final running = await engine(['repl']);
    final body = await pidIn('body.pid');
    Process.killPid(await pidIn('engine.pid'), ProcessSignal.sigint);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(alive(body), isTrue, reason: 'interactive child survives SIGINT');

    File(p.join(root.path, 'proceed')).createSync();
    expect(
      await running.run.exitCode.timeout(const Duration(seconds: 30)),
      0,
    );

    // Part 2: SIGTERM still stops an interactive child and leaves no orphan.
    File(p.join(root.path, 'body.pid')).deleteSync();
    File(p.join(root.path, 'engine.pid')).deleteSync();
    file('version: 1\ntasks:\n  repl: {desc: x, interactive: true, $_holds}\n');
    final killed = await engine(['repl']);
    final doomed = await pidIn('body.pid');
    expect(await send(ProcessSignal.sigterm, killed), 143);
    expect(alive(doomed), isFalse, reason: 'SIGTERM still stops child');
  }, timeout: const Timeout(Duration(minutes: 2)));

  group('on a real PTY, output after an inheriting child starts on a fresh '
      'line', () {
    const ptyWidth = 100;
    const ptyRunner = '''
import errno, fcntl, os, pty, select, signal, struct, subprocess, sys, termios
width = int(sys.argv[1])
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, width, 0, 0))
env = dict(os.environ)
env['TERM'] = 'xterm-256color'
env.pop('GITHUB_ACTIONS', None)
env.pop('NO_COLOR', None)
env.pop('FORCE_COLOR', None)
def preexec():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGQUIT, signal.SIG_DFL)
proc = subprocess.Popen(
    sys.argv[2:],
    stdin=slave,
    stdout=slave,
    stderr=slave,
    env=env,
    close_fds=True,
    preexec_fn=preexec,
)
os.close(slave)
chunks = []
while True:
    r, _, _ = select.select([master], [], [], 0.2)
    if r:
        try:
            data = os.read(master, 4096)
        except OSError as e:
            if e.errno == errno.EIO:
                break
            raise
        if not data:
            break
        chunks.append(data)
    elif proc.poll() is not None:
        while True:
            r2, _, _ = select.select([master], [], [], 0.05)
            if not r2:
                break
            try:
                data = os.read(master, 4096)
            except OSError as e:
                if e.errno == errno.EIO:
                    break
                raise
            if not data:
                break
            chunks.append(data)
        break
os.close(master)
code = proc.wait()
sys.stdout.buffer.write(b''.join(chunks))
sys.stdout.buffer.flush()
sys.exit(code if code >= 0 else 128 - code)
''';

    Future<({Process run, StringBuffer said})> engineOnPty(
      List<String> args,
    ) async {
      final run = await Process.start('python3', [
        '-c',
        ptyRunner,
        '$ptyWidth',
        Platform.resolvedExecutable,
        'run',
        p.join(Directory.current.path, 'test', 'fixtures', 'engine.dart'),
        ...args,
      ], workingDirectory: root.path);
      final said = StringBuffer();
      run.stdout.transform(utf8.decoder).listen(said.write);
      run.stderr.transform(utf8.decoder).listen(said.write);
      return (run: run, said: said);
    }

    test(
      'SIGINT during a spinner puts the stopping message on a new line',
      () async {
        file(r'''
version: 1
tasks:
  build:
    desc: x
    run: [sh, -c, 'printf "Building Linux application...   ⣽"; echo $$ > body.pid; exec sleep 60']
''');
        final started = await engineOnPty(['build']);
        final body = await pidIn('body.pid');
        // Wait briefly so the printf bytes reach the PTY before SIGINT.
        await Future<void>.delayed(const Duration(milliseconds: 100));

        final answered = await send(ProcessSignal.sigint, started);
        expect(answered, 130, reason: '${started.said}');
        expect(alive(body), isFalse, reason: 'the body was left running');

        final lines = _renderVt('${started.said}', ptyWidth);
        const spinner = 'Building Linux application...   ⣽';
        const notice =
            'xtask: received SIGINT — stopping what is running and starting '
            'nothing more';
        expect(
          lines,
          contains(spinner),
          reason: 'rendered PTY lines:\n${lines.join('\n')}',
        );
        expect(
          lines,
          contains(notice),
          reason: 'rendered PTY lines:\n${lines.join('\n')}',
        );
        expect(
          lines.indexOf(notice),
          greaterThan(lines.indexOf(spinner)),
          reason: 'rendered PTY lines:\n${lines.join('\n')}',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test('consecutive context.run commands split after an unterminated line '
        'and add no blank line after a terminated one', () async {
      // Subcase A: first command leaves the cursor mid-line.
      file(
        'version: 1\n'
        'tasks:\n'
        '  run:\n'
        '    desc: x\n'
        '    do: chain\n'
        "    args: ['printf \"spinner ⣽\"', 'printf \"launching sbs\\n\"']\n",
      );
      final glued = await engineOnPty(['run']);
      expect(
        await glued.run.exitCode.timeout(const Duration(seconds: 30)),
        0,
        reason: '${glued.said}',
      );
      final gluedLines = _renderVt('${glued.said}', ptyWidth);
      final spinnerAt = gluedLines.indexOf('spinner ⣽');
      expect(
        spinnerAt,
        isNonNegative,
        reason: 'rendered PTY lines:\n${gluedLines.join('\n')}',
      );
      expect(
        gluedLines[spinnerAt + 1],
        'launching sbs',
        reason: 'rendered PTY lines:\n${gluedLines.join('\n')}',
      );

      // Subcase B: first command already ended with a newline.
      file(
        'version: 1\n'
        'tasks:\n'
        '  run:\n'
        '    desc: x\n'
        '    do: chain\n'
        "    args: ['printf \"Built sbs\\n\"', 'printf \"launching sbs\\n\"']\n",
      );
      final clean = await engineOnPty(['run']);
      expect(
        await clean.run.exitCode.timeout(const Duration(seconds: 30)),
        0,
        reason: '${clean.said}',
      );
      final cleanLines = _renderVt('${clean.said}', ptyWidth);
      final builtAt = cleanLines.indexOf('Built sbs');
      expect(
        builtAt,
        isNonNegative,
        reason: 'rendered PTY lines:\n${cleanLines.join('\n')}',
      );
      expect(
        cleanLines[builtAt + 1],
        'launching sbs',
        reason: 'rendered PTY lines:\n${cleanLines.join('\n')}',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}

/// Minimal VT100 line-buffer simulator for PTY output assertions: supports
/// `\r`, `\n`, `\b`, CSI `K` / `0K`, CSI SGR `m`, and delayed wrap at
/// [width].
List<String> _renderVt(String transcript, int width) {
  final lines = <List<String>>[[]];
  var row = 0;
  var col = 0;
  var pendingWrap = false;

  void ensureRow(int index) {
    while (lines.length <= index) {
      lines.add([]);
    }
  }

  final csi = RegExp(r'\x1B\[([0-9;?]*)([ -/]*)([@-~])');
  var i = 0;
  while (i < transcript.length) {
    if (transcript[i] == '\x1B') {
      final match = csi.matchAsPrefix(transcript, i);
      if (match != null) {
        final params = match.group(1)!;
        final finalByte = match.group(3)!;
        if (finalByte == 'K' && (params.isEmpty || params == '0')) {
          if (pendingWrap) {
            pendingWrap = false;
          }
          final line = lines[row];
          if (col < line.length) {
            line.removeRange(col, line.length);
          }
        }
        i = match.end;
        continue;
      }
    }
    var rune = transcript.codeUnitAt(i++);
    var char = String.fromCharCode(rune);
    if (rune >= 0xD800 && rune <= 0xDBFF && i < transcript.length) {
      final low = transcript.codeUnitAt(i);
      if (low >= 0xDC00 && low <= 0xDFFF) {
        i++;
        rune = 0x10000 + ((rune - 0xD800) << 10) + (low - 0xDC00);
        char = String.fromCharCode(rune);
      }
    }
    switch (char) {
      case '\r':
        col = 0;
        pendingWrap = false;
      case '\n':
        row++;
        ensureRow(row);
        pendingWrap = false;
      case '\b':
        if (pendingWrap) {
          pendingWrap = false;
        } else if (col > 0) {
          col--;
        }
      default:
        if (rune < 0x20) {
          break;
        }
        if (pendingWrap) {
          row++;
          col = 0;
          pendingWrap = false;
          ensureRow(row);
        }
        final line = lines[row];
        while (line.length <= col) {
          line.add(' ');
        }
        line[col] = char;
        if (col == width - 1) {
          pendingWrap = true;
        } else {
          col++;
        }
    }
  }
  return [for (final line in lines) line.join().trimRight()];
}
