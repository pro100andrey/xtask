// The engine as a project's own entry point would start it, for the tests
// that send it a real signal. It writes its own pid first: the process the
// test started is `dart run`, and a signal meant for the engine has to reach
// the engine and not the wrapper around it.
import 'dart:io';

import 'package:xtask/xtask.dart';

Future<void> main(List<String> args) async {
  File('engine.pid').writeAsStringSync('$pid');
  exitCode = await runXtask(
    args,
    verbs: {
      // A verb that starts a program and waits for it: the verb itself is
      // Dart nothing can stop, so what a signal can reach is the program.
      'hold': (context) async {
        final code = await context.run(['sh', '-c', _holds]);
        context.log('the verb went on after its program, which answered $code');
        return code;
      },
      // A verb that takes something and gives it back however it ends: what
      // it gives back with is a program too, and has to start after the
      // signal.
      'borrow': (context) async {
        try {
          return await context.run(['sh', '-c', _holds]);
        } finally {
          final given = await context.cleanup(
            ['sh', '-c', context.args.single],
            timeout: const Duration(seconds: 20),
          );
          context.log('given back: ${given.exitCode} ${given.stdout.trim()}');
        }
      },
      'give-up': (context) async {
        try {
          return await context.run(['sh', '-c', _holds]);
        } finally {
          final given = await context.cleanup(
            ['sh', '-c', r'echo $$ > cleanup.pid; exec sleep 60'],
            timeout: const Duration(seconds: 2),
          );
          context.log('given back: ${given.exitCode}');
        }
      },
      // Runs each shell snippet sequentially via context.run, inheriting stdio
      // on a real terminal so consecutive children share the cursor position.
      'chain': (context) async {
        for (final script in context.args) {
          final code = await context.run(['sh', '-c', script]);
          if (code != ExitCode.success) {
            return code;
          }
        }
        return ExitCode.success;
      },
    },
  );
}

// `exec`, so the pid the body writes is the process the engine started.
const _holds = r'echo $$ > body.pid; exec sleep 60';
