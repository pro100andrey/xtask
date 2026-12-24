import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart';

import 'publish_fakes.dart';

void main() {
  late Directory root;
  late List<String> logged;

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_kit_ws_publish_');
    logged = <String>[];
    addTearDown(() => root.deleteSync(recursive: true));
  });

  String git(List<String> args, {String? dir}) {
    final result = Process.runSync(
      'git',
      args,
      workingDirectory: dir ?? root.path,
    );
    if (result.exitCode != 0) {
      fail('git ${args.join(' ')}: ${result.stderr}');
    }
    return (result.stdout as String).trim();
  }

  void writePkg(
    String rel, {
    required String name,
    String version = '1.0.0',
    List<String> deps = const [],
    String? publishTo,
    bool withChangelog = true,
  }) {
    final dir = Directory(p.join(root.path, rel))..createSync(recursive: true);
    final depLines = deps.isEmpty
        ? ''
        : 'dependencies:\n${deps.map((d) => '  $d: ^1.0.0').join('\n')}\n';
    final publishLine = publishTo == null ? '' : 'publish_to: $publishTo\n';
    File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('''
name: $name
version: $version
$publishLine
environment:
  sdk: ^3.12.0
$depLines''');
    File(p.join(dir.path, 'lib', '$name.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync('// $name\n');
    if (withChangelog) {
      File(p.join(dir.path, 'CHANGELOG.md')).writeAsStringSync(
        '# Changelog\n\n## $version\n\n- Release.\n',
      );
    }
  }

  String dryRunListing(String rel) {
    final name = p.basename(rel);
    return 'Publishing $name 1.0.0 to https://pub.dev:\n'
        '├── lib\n'
        '│   └── $name.dart (<1 KB)\n'
        '└── pubspec.yaml (<1 KB)\n';
  }

  group('workspacePublishOrder', () {
    test(
      'orders dependencies before dependents and skips publish_to: none',
      () {
        writePkg('packages/app', name: 'app', deps: ['core', 'private_pkg']);
        writePkg('packages/mid', name: 'mid', deps: ['core']);
        writePkg('packages/core', name: 'core');
        writePkg('packages/private', name: 'private_pkg', publishTo: 'none');

        expect(
          workspacePublishOrder(root.path, const [
            'packages/app',
            'packages/private',
            'packages/mid',
            'packages/core',
          ]),
          ['packages/core', 'packages/app', 'packages/mid'],
        );

        expect(
          () => workspacePublishOrder(
            root.path,
            const ['packages/private'],
            skipPrivate: false,
          ),
          throwsFormatException,
        );
      },
    );

    test('detects dependency cycles', () {
      writePkg('packages/a', name: 'a', deps: ['b']);
      writePkg('packages/b', name: 'b', deps: ['a']);

      expect(
        () => workspacePublishOrder(root.path, const [
          'packages/a',
          'packages/b',
        ]),
        throwsFormatException,
      );
    });
  });

  group('publishWorkspace & PubPackage.requireChangelog', () {
    test(
      'publishes in topological order and waits only for depended-on packages',
      () async {
        git(['init', '-q']);
        git(['config', 'user.email', 'test@example.com']);
        git(['config', 'user.name', 'Test']);

        writePkg(
          'packages/top',
          name: 'top',
          deps: ['base'],
          withChangelog: false,
        );
        writePkg('packages/base', name: 'base', withChangelog: false);
        git(['add', '-A']);
        git(['commit', '-q', '-m', 'init']);

        final publishedOrder = <String>[];
        final probeCounts = <String, int>{};
        final served = <String, Set<String>>{};

        final ctx = VerbContext(
          args: const [],
          env: const {},
          root: root.path,
          workingDirectory: root.path,
          log: logged.add,
          startWith:
              (
                argv, {
                workingDirectory,
                env,
                unsetEnv,
                includeParentEnvironment = true,
                timeout,
                stdin,
              }) async {
                if (argv.take(3).join(' ') == 'dart pub publish') {
                  publishedOrder.add(workingDirectory!);
                  return ExitCode.success;
                }
                return ExitCode.success;
              },
          start: (_, {workingDirectory}) async => ExitCode.success,
          collectWith:
              (
                argv, {
                workingDirectory,
                env,
                unsetEnv,
                includeParentEnvironment = true,
                timeout,
                stdin,
              }) async {
                if (argv[0] == 'git' && argv[1] == 'status') {
                  return (exitCode: 0, stdout: '', stderr: '');
                }
                if (argv[0] == 'git' && argv[1] == 'ls-files') {
                  final r = Process.runSync(
                    'git',
                    argv.skip(1).toList(),
                    workingDirectory: p.join(
                      root.path,
                      workingDirectory ?? '.',
                    ),
                  );
                  return (
                    exitCode: r.exitCode,
                    stdout: r.stdout as String,
                    stderr: r.stderr as String,
                  );
                }
                if (argv.take(3).join(' ') == 'dart pub publish') {
                  return (
                    exitCode: 0,
                    stdout: dryRunListing(workingDirectory!),
                    stderr: '',
                  );
                }
                return (exitCode: 0, stdout: '', stderr: '');
              },
        );

        final code = await publishWorkspace(
          ctx,
          const ['packages/top', 'packages/base'],
          options: fakedOptions(
            const WorkspacePublishOptions(
              policy: PublishPolicy(
                requireChangelog: false,
                waits: [Duration.zero],
              ),
            ),
            probe: (_, _, pkg) async {
              probeCounts[pkg] = (probeCounts[pkg] ?? 0) + 1;
              // Probes: 1st pre-publish, 2nd pre-upload, 3rd post-upload wait.
              if (probeCounts[pkg]! >= 3) {
                served[pkg] = const {'1.0.0'};
              }
              return served[pkg] ?? const {};
            },
            pause: (_) async {},
          ),
        );

        expect(code, ExitCode.success, reason: logged.join('\n'));
        expect(publishedOrder, ['packages/base', 'packages/top']);
        expect(
          probeCounts['base'],
          3,
          reason: 'base waits because top depends on it',
        );
        expect(probeCounts['top'], 2, reason: 'leaf skips post-upload wait');
      },
    );

    test(
      'takes the member under each:, else the task directory, where no '
      'package is named, and refuses a private one found that way',
      () async {
        writePkg('packages/base', name: 'base');
        writePkg('packages/private', name: 'priv', publishTo: 'none');
        final asked = <String>[];
        VerbContext at(String directory, {String? member}) => VerbContext(
          args: const [],
          env: const {},
          root: root.path,
          workingDirectory: p.join(root.path, directory),
          member: member,
          log: logged.add,
          start: (_, {workingDirectory}) async => ExitCode.success,
          collect: (_, {workingDirectory, timeout}) async =>
              (exitCode: 0, stdout: '', stderr: ''),
        );
        final publish = pubPublishWorkspace(
          options: WorkspacePublishOptions(
            policy: PublishPolicy(
              probe: (_, _, name) async {
                asked.add(name);
                return const {'1.0.0'};
              },
            ),
          ),
        );

        expect(await publish(at('packages/base')), ExitCode.success);
        expect(
          await publish(at('.', member: 'packages/base')),
          ExitCode.success,
        );
        expect(asked, ['base', 'base']);
        expect(await publish(at('packages/private')), ExitCode.invalidFile);
        expect(logged.last, contains('publish_to: none'));
      },
    );

    test(
      'does not wait for a package whose dependents allow a version the '
      'registry serves already',
      () async {
        writePkg('packages/base', name: 'base', version: '1.1.0');
        writePkg('packages/top', name: 'top', deps: ['base']);

        final asked = <String, int>{};
        final ctx = VerbContext(
          args: const [],
          env: const {},
          root: root.path,
          workingDirectory: root.path,
          log: logged.add,
          start: (_, {workingDirectory}) async => ExitCode.success,
          collect: (argv, {workingDirectory, timeout}) async => (
            exitCode: 0,
            stdout: switch (argv) {
              ['git', 'ls-files', ...] =>
                'CHANGELOG.md\u0000lib/base.dart\u0000lib/top.dart\u0000'
                    'pubspec.yaml\u0000',
              ['dart', 'pub', 'publish', ...] => dryRunListing(
                workingDirectory!,
              ),
              _ => '',
            },
            stderr: '',
          ),
        );

        final code = await publishWorkspace(
          ctx,
          const ['packages/base', 'packages/top'],
          options: fakedOptions(
            const WorkspacePublishOptions(
              policy: PublishPolicy(
                requireChangelog: false,
                waits: [Duration.zero],
              ),
            ),
            probe: (_, _, name) async {
              asked[name] = (asked[name] ?? 0) + 1;
              return name == 'base' ? const {'1.0.0'} : const {};
            },
            pause: (_) async {},
          ),
        );

        expect(code, ExitCode.success, reason: logged.join('\n'));
        expect(asked['base'], 2, reason: 'top resolves with 1.0.0 already');
      },
    );

    test(
      'skips a version served already under a policy that does not say what '
      'that comes to, and refuses it under one that says refuse',
      () async {
        writePkg('packages/base', name: 'base');
        var started = 0;
        final ctx = VerbContext(
          args: const [],
          env: const {},
          root: root.path,
          workingDirectory: root.path,
          log: logged.add,
          start: (_, {workingDirectory}) async {
            started++;
            return ExitCode.success;
          },
          collect: (_, {workingDirectory, timeout}) async =>
              (exitCode: 0, stdout: '', stderr: ''),
        );
        Future<int> publish(AlreadyServed? alreadyServed) => publishWorkspace(
          ctx,
          const ['packages/base'],
          options: WorkspacePublishOptions(
            policy: PublishPolicy(
              alreadyServed: alreadyServed,
              probe: (_, _, _) async => const {'1.0.0'},
            ),
          ),
        );

        expect(await publish(null), ExitCode.success, reason: logged.last);
        expect(await publish(AlreadyServed.refuse), ExitCode.taskFailed);
        expect(started, 0);
      },
    );
  });

  group('pubGetProbe', () {
    test('reads versions from hosted .cache JSON, handles unpublished errors, '
        'and rejects unsafe inputs', () async {
      final ctx = VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: logged.add,
        start: (_, {workingDirectory}) async => 0,
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async {
              final pubCache = env!['PUB_CACHE']!;
              expect(argv, [
                'dart',
                'pub',
                'get',
                '--no-precompile',
                '--no-offline',
              ]);
              final pubspecText = File(
                p.join(workingDirectory!, 'pubspec.yaml'),
              ).readAsStringSync();
              if (pubspecText.contains('served_pkg:')) {
                File(
                    p.join(
                      pubCache,
                      'hosted',
                      'pub.internal',
                      '.cache',
                      'served_pkg-versions.json',
                    ),
                  )
                  ..createSync(recursive: true)
                  ..writeAsStringSync(
                    jsonEncode({
                      'versions': [
                        {'version': '1.0.0'},
                        {'version': '1.1.0'},
                      ],
                    }),
                  );
                return (exitCode: 0, stdout: '', stderr: '');
              }
              if (pubspecText.contains('missing_pkg:')) {
                return (
                  exitCode: 69,
                  stdout: '',
                  stderr:
                      'Could not find package missing_pkg at https://pub.internal.',
                );
              }
              return (
                exitCode: 69,
                stdout: '',
                stderr: 'Unauthorized 401 from https://pub.internal',
              );
            },
      );

      Future<Set<String>> probe(String registry, String package) =>
          pubGetProbe(ctx, registry, package);
      expect(
        await probe('https://pub.internal', 'served_pkg'),
        {'1.0.0', '1.1.0'},
      );
      expect(await probe('https://pub.internal', 'missing_pkg'), isEmpty);
      await expectLater(
        probe('https://pub.internal', 'auth_fail_pkg'),
        throwsA(isA<RegistryUnavailable>()),
      );
      await expectLater(
        probe('https://pub.internal', 'bad-pkg;name'),
        throwsA(isA<RegistryUnavailable>()),
      );
      await expectLater(
        probe('ftp://invalid.example', 'good_pkg'),
        throwsA(isA<RegistryUnavailable>()),
      );
      await expectLater(
        probe("https://pub.internal/'inject", 'good_pkg'),
        throwsA(isA<RegistryUnavailable>()),
      );
      await expectLater(
        pubGetProbe(
          ctx,
          'https://pub.internal',
          'good_pkg',
          sdkConstraint: "bad'quote",
        ),
        throwsA(isA<RegistryUnavailable>()),
      );
    });

    test('uses cached JSON on solver failure, falls back to pubspec.lock, '
        'and scopes does-not-exist text to package', () async {
      final ctx = VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: logged.add,
        start: (_, {workingDirectory}) async => 0,
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async {
              final pubCache = env!['PUB_CACHE']!;
              final pubspecText = File(
                p.join(workingDirectory!, 'pubspec.yaml'),
              ).readAsStringSync();
              if (pubspecText.contains('pre_only:')) {
                File(
                    p.join(
                      pubCache,
                      'hosted',
                      'pub.internal%3a8080',
                      '.cache',
                      'pre_only-versions.json',
                    ),
                  )
                  ..createSync(recursive: true)
                  ..writeAsStringSync(
                    jsonEncode({
                      'versions': [
                        {'version': '2.0.0-dev.1'},
                      ],
                    }),
                  );
                return (
                  exitCode: 69,
                  stdout: '',
                  stderr: 'no versions of pre_only match',
                );
              }
              if (pubspecText.contains('lock_only:')) {
                File(
                  p.join(workingDirectory, 'pubspec.lock'),
                ).writeAsStringSync(
                  'packages:\n  lock_only:\n    version: "1.4.0"\n',
                );
                return (exitCode: 0, stdout: '', stderr: '');
              }
              return (
                exitCode: 69,
                stdout: '',
                stderr: "TLS certificate file doesn't exist",
              );
            },
      );

      Future<Set<String>> probe(String registry, String package) =>
          pubGetProbe(ctx, registry, package);
      expect(await probe('https://pub.internal:8080', 'pre_only'), {
        '2.0.0-dev.1',
      });
      await expectLater(
        probe('https://pub.internal', 'lock_only'),
        throwsA(isA<RegistryUnavailable>()),
      );
      await expectLater(
        probe('https://pub.internal', 'cert_broken'),
        throwsA(isA<RegistryUnavailable>()),
      );
    });

    test('pubPublishWorkspace handles empty args, all-private workspace, '
        'probeFor, waitForLeaves, tag + requireChangelog: false, and '
        'unsafe paths', () async {
      final remote = Directory.systemTemp.createTempSync('xtask_ws_remote_');
      addTearDown(() => remote.deleteSync(recursive: true));
      git(['init', '-q', '--bare', remote.path]);
      git(['init', '-q']);
      git(['config', 'user.email', 'test@example.com']);
      git(['config', 'user.name', 'Test']);
      git(['remote', 'add', 'origin', remote.path]);
      writePkg('packages/private_only', name: 'priv', publishTo: 'none');
      writePkg('packages/solo', name: 'solo', withChangelog: false);
      git(['add', '-A']);
      git(['commit', '-q', '-m', 'init']);

      expect(
        () => workspacePublishOrder(root.path, const ['C:escape']),
        throwsFormatException,
      );
      expect(
        () => workspacePublishOrder(root.path, const ['  ']),
        throwsFormatException,
      );

      final ctx = VerbContext(
        args: const [],
        env: const {},
        root: root.path,
        workingDirectory: root.path,
        log: logged.add,
        start: (_, {workingDirectory}) async => ExitCode.success,
        locate: (_, {workingDirectory}) => null,
        collectWith:
            (
              argv, {
              workingDirectory,
              env,
              unsetEnv,
              includeParentEnvironment = true,
              timeout,
              stdin,
            }) async {
              if (argv[0] == 'git' && argv[1] == 'status') {
                return (exitCode: 0, stdout: '', stderr: '');
              }
              if (argv[0] == 'git') {
                final r = Process.runSync(
                  'git',
                  argv.skip(1).toList(),
                  workingDirectory: workingDirectory == null
                      ? root.path
                      : p.join(root.path, workingDirectory),
                );
                return (
                  exitCode: r.exitCode,
                  stdout: r.stdout as String,
                  stderr: r.stderr as String,
                );
              }
              if (argv.take(3).join(' ') == 'dart pub publish') {
                return (
                  exitCode: 0,
                  stdout: dryRunListing(workingDirectory!),
                  stderr: '',
                );
              }
              return (exitCode: 0, stdout: '', stderr: '');
            },
      );

      // Nothing named: the task's directory, here a root that is nobody's
      // package.
      expect(await pubPublishWorkspace()(ctx), ExitCode.invalidFile);
      expect(
        await publishWorkspace(ctx, const ['packages/private_only']),
        ExitCode.success,
      );

      var soloProbes = 0;
      final taggedCode = await pubPublishWorkspace(
        packages: const ['packages/solo'],
        options: fakedOptions(
          const WorkspacePublishOptions(
            waitForLeaves: true,
            policy: PublishPolicy(
              requireChangelog: false,
              waits: [Duration.zero],
            ),
            tag: ReleaseTag(),
          ),
          probe: (_, _, _) async {
            soloProbes++;
            return soloProbes >= 3 ? const {'1.0.0'} : const {};
          },
          pause: (_) async {},
        ),
      )(ctx);
      expect(taggedCode, ExitCode.success, reason: logged.join('\n'));
      expect(soloProbes, 3);
      final tagCheck = Process.runSync(
        'git',
        ['rev-parse', '-q', '--verify', 'refs/tags/solo-v1.0.0'],
        workingDirectory: root.path,
      );
      expect(tagCheck.exitCode, 0);

      expect(
        await pubPublishWorkspace(packages: const ['packages/solo'])(
          VerbContext(
            args: const ['extra'],
            env: const {},
            root: root.path,
            workingDirectory: root.path,
            log: logged.add,
            start: (_, {workingDirectory}) async => 0,
          ),
        ),
        ExitCode.invalidFile,
      );
      expect(
        await publishWorkspace(ctx, const ['../outside']),
        ExitCode.invalidFile,
      );

      // Pre-flight rejects invalid downstream version before uploading base.
      writePkg('packages/bad_leaf', name: 'bad_leaf', version: 'not a semver');
      var badProbes = 0;
      expect(
        await publishWorkspace(
          ctx,
          const ['packages/solo', 'packages/bad_leaf'],
          options: fakedOptions(
            const WorkspacePublishOptions(
              policy: PublishPolicy(
                requireChangelog: false,
              ),
            ),
            probe: (_, _, _) async {
              badProbes++;
              return const {};
            },
          ),
        ),
        ExitCode.invalidFile,
      );
      expect(badProbes, 0);
    });

    test(
      'returns continuationFailed (4) when a downstream upload fails after '
      'uploading base, and checks pubGetProbe 401/403 & %2f hosts',
      () async {
        writePkg('packages/base', name: 'base');
        writePkg('packages/top', name: 'top', deps: ['base']);
        git(['init', '-q']);
        git(['config', 'user.email', 'test@example.com']);
        git(['config', 'user.name', 'Tester']);
        git(['add', '-A']);
        git(['commit', '-q', '-m', 'init']);

        final ctx = VerbContext(
          args: const [],
          env: const {},
          root: root.path,
          workingDirectory: root.path,
          log: logged.add,
          start: (argv, {workingDirectory}) async =>
              workingDirectory!.endsWith('base')
              ? ExitCode.success
              : ExitCode.taskFailed,
          collectWith:
              (
                argv, {
                workingDirectory,
                env,
                unsetEnv,
                includeParentEnvironment = true,
                timeout,
                stdin,
              }) async {
                if (argv.take(2).join(' ') == 'git status') {
                  return (exitCode: 0, stdout: '', stderr: '');
                }
                if (argv.take(2).join(' ') == 'git ls-files') {
                  final r = Process.runSync(
                    'git',
                    argv.skip(1).toList(),
                    workingDirectory: p.join(
                      root.path,
                      workingDirectory ?? '.',
                    ),
                  );
                  return (
                    exitCode: r.exitCode,
                    stdout: r.stdout as String,
                    stderr: r.stderr as String,
                  );
                }
                if (argv.take(3).join(' ') == 'dart pub publish') {
                  return (
                    exitCode: 0,
                    stdout: dryRunListing(workingDirectory!),
                    stderr: '',
                  );
                }
                if (argv.take(3).join(' ') == 'dart pub get') {
                  final pubCache = env!['PUB_CACHE']!;
                  final pubspecText = File(
                    p.join(workingDirectory!, 'pubspec.yaml'),
                  ).readAsStringSync();
                  if (pubspecText.contains('auth_pkg:')) {
                    return (
                      exitCode: 69,
                      stdout: '',
                      stderr:
                          "Because probe depends on auth_pkg any which doesn't "
                          'exist (authorization failed), version solving '
                          'failed.',
                    );
                  }
                  if (pubspecText.contains('prefixed_pkg:')) {
                    File(
                        p.join(
                          pubCache,
                          'hosted',
                          'pub.internal%2forg%2fteam',
                          '.cache',
                          'prefixed_pkg-versions.json',
                        ),
                      )
                      ..createSync(recursive: true)
                      ..writeAsStringSync(
                        jsonEncode({
                          'versions': [
                            {'version': '0.9.0'},
                          ],
                        }),
                      );
                    return (exitCode: 0, stdout: '', stderr: '');
                  }
                  if (pubspecText.contains('ported_pkg:')) {
                    File(
                        p.join(
                          pubCache,
                          'hosted',
                          'pub.internal%3a8080',
                          '.cache',
                          'ported_pkg-versions.json',
                        ),
                      )
                      ..createSync(recursive: true)
                      ..writeAsStringSync(
                        jsonEncode({
                          'versions': [
                            {'version': '2.1.0'},
                          ],
                        }),
                      );
                    return (exitCode: 0, stdout: '', stderr: '');
                  }
                }
                return (exitCode: 0, stdout: '', stderr: '');
              },
        );

        var probes = 0;
        final code = await publishWorkspace(
          ctx,
          const ['packages/base', 'packages/top'],
          options: fakedOptions(
            const WorkspacePublishOptions(
              policy: PublishPolicy(
                waits: [Duration.zero],
              ),
            ),
            probe: (_, _, pkg) async {
              probes++;
              if (pkg == 'base' && probes >= 3) {
                return const {'1.0.0'};
              }
              return const {};
            },
            pause: (_) async {},
          ),
        );
        expect(code, ExitCode.continuationFailed);
        expect(logged.join('\n'), contains('after uploading base'));

        Future<Set<String>> probe(String registry, String package) =>
            pubGetProbe(ctx, registry, package);
        await expectLater(
          probe('https://pub.internal', 'auth_pkg'),
          throwsA(isA<RegistryUnavailable>()),
        );
        expect(
          await probe('https://pub.internal/org/team', 'prefixed_pkg'),
          {'0.9.0'},
        );
        expect(
          await probe('https://pub.internal:8080', 'ported_pkg'),
          {'2.1.0'},
        );
      },
    );
  });
}
