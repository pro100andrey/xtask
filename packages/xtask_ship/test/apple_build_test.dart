import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/testing.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/apple/asc_auth.dart';
import 'package:xtask_ship/src/apple/build_ios.dart';
import 'package:xtask_ship/src/apple/build_macos.dart';
import 'package:xtask_ship/src/apple/codesign.dart';
import 'package:xtask_ship/src/apple/config.dart';
import 'package:xtask_ship/src/apple/notarize.dart';
import 'package:xtask_ship/src/apple/plist.dart';
import 'package:xtask_ship/src/apple/verify.dart';
import 'package:xtask_ship/src/common/errors.dart';
import 'package:xtask_ship/src/common/flutter_build.dart';
import 'package:xtask_ship/src/common/platform.dart';
import 'package:xtask_ship/src/common/secret.dart';
import 'package:xtask_ship/src/common/ship_verb.dart';
import 'package:xtask_ship/src/common/version.dart';
import 'package:xtask_ship/src/zip/model.dart';
import 'package:xtask_ship/src/zip/reader.dart';

import 'support/verb_context.dart';
import 'support/zip_writer.dart';

typedef _RecordedCmd = ({
  String kind,
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
  Duration? timeout,
});

Uint8List _machOBytes() =>
    Uint8List.fromList(const [0xCF, 0xFA, 0xED, 0xFE, 0, 0, 0, 0]);

Uint8List _fatMachOBytes() =>
    Uint8List.fromList(const [0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 1]);

Uint8List _machO32BeBytes() =>
    Uint8List.fromList(const [0xFE, 0xED, 0xFA, 0xCE, 0, 0, 0, 0]);

String _profilePlistXml({
  String uuid = 'AAAA-BBBB',
  String name = 'AppStore Profile',
  String teamId = 'TEAM123456',
  String appId = 'TEAM123456.com.example.app',
  String expirationDate = '2029-01-01T00:00:00Z',
}) {
  final certB64 = base64.encode(const [0x30, 0x82, 0x01, 0x0a]);
  return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>UUID</key>
  <string>$uuid</string>
  <key>Name</key>
  <string>$name</string>
  <key>TeamIdentifier</key>
  <array>
    <string>$teamId</string>
  </array>
  <key>CreationDate</key>
  <date>2026-01-01T00:00:00Z</date>
  <key>ExpirationDate</key>
  <date>$expirationDate</date>
  <key>DeveloperCertificates</key>
  <array>
    <data>$certB64</data>
  </array>
  <key>Entitlements</key>
  <dict>
    <key>application-identifier</key>
    <string>$appId</string>
  </dict>
</dict>
</plist>
''';
}

Uint8List _buildBinaryPlistDict(Map<String, String> entries) {
  Uint8List encodeAsciiString(String s) {
    final raw = ascii.encode(s);
    if (raw.length < 15) {
      return Uint8List.fromList([(0x5 << 4) | raw.length, ...raw]);
    }
    return Uint8List.fromList([0x5f, 0x10, raw.length, ...raw]);
  }

  final keys = entries.keys.toList();
  final count = keys.length;
  final dictHeader = count < 15
      ? <int>[(0xD << 4) | count]
      : <int>[0xDf, 0x10, count];
  final keyRefs = <int>[for (var i = 0; i < count; i++) 1 + i];
  final valRefs = <int>[for (var i = 0; i < count; i++) 1 + count + i];
  final objects = <Uint8List>[
    Uint8List.fromList([...dictHeader, ...keyRefs, ...valRefs]),
    for (final k in keys) encodeAsciiString(k),
    for (final k in keys) encodeAsciiString(entries[k]!),
  ];

  final out = BytesBuilder(copy: false)..add(ascii.encode('bplist00'));
  final offsets = <int>[];
  for (final obj in objects) {
    offsets.add(out.length);
    out.add(obj);
  }
  final offsetTableOffset = out.length;
  for (final off in offsets) {
    out.add([(off >> 8) & 0xff, off & 0xff]);
  }
  final trailer = Uint8List(32)
    ..[6] =
        2 // offsetIntSize
    ..[7] = 1; // objectRefSize
  ByteData.sublistView(trailer)
    ..setUint64(8, objects.length)
    ..setUint64(16, 0)
    ..setUint64(24, offsetTableOffset);
  out.add(trailer);
  return out.takeBytes();
}

String _infoPlistXml({
  String bundleId = 'com.example.app',
  String shortVersion = '1.2.3',
  String bundleVersion = '42',
  String? executable,
}) =>
    '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>$bundleId</string>
  <key>CFBundleShortVersionString</key>
  <string>$shortVersion</string>
  <key>CFBundleVersion</key>
  <string>$bundleVersion</string>
${executable == null ? '' : '  <key>CFBundleExecutable</key>\n  <string>$executable</string>\n'}</dict>
</plist>
''';

void _writeFakeIpa(
  File file, {
  String appName = 'Runner.app',
  Uint8List? infoPlistBytes,
  bool includeProfile = true,
  bool includeInfoPlist = true,
}) {
  final entries = <ZipEntry>[
    if (includeInfoPlist)
      ZipEntry(
        name: 'Payload/$appName/Info.plist',
        bytes:
            infoPlistBytes ?? Uint8List.fromList(utf8.encode(_infoPlistXml())),
      ),
    if (includeProfile)
      ZipEntry(
        name: 'Payload/$appName/embedded.mobileprovision',
        bytes: Uint8List.fromList(utf8.encode('FAKE-PROFILE')),
      ),
  ];
  writeZipFile(file, entries);
}

/// The exit code [run] answers with as a verb, its message in the log.
Future<int> _exitCode(
  RecordingVerbContext verb,
  Future<void> Function(VerbContext context) run,
) => shipVerb('build', run)(verb.context);

/// How one program of a build ends, and what the build answers then.
enum _Ending {
  fails(childCode: 65, code: ExitCode.taskFailed, says: 'failed (exit 65)'),
  isMissing(
    childCode: ExitCode.missingTool,
    code: ExitCode.missingTool,
    says: 'not found on PATH while running',
  ),
  isStopped(
    childCode: ExitCode.success,
    code: ExitCode.taskFailed,
    says: 'interrupted during',
  );

  const _Ending({
    required this.childCode,
    required this.code,
    required this.says,
  });

  final int childCode;
  final int code;
  final String says;
}

void _exitCodeTests() {
  group('what a failing step of a build answers', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('xtask_ship_apple_codes_');
      File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: app\n');
      Directory(
        p.join(root.path, 'Built.app', 'Contents'),
      ).createSync(recursive: true);
    });

    tearDown(() => root.deleteSync(recursive: true));

    const ios = AppleApp(
      bundleId: 'com.example.app',
      teamId: 'TEAM123456',
      platform: ApplePlatform.ios,
    );
    const mac = AppleApp(
      bundleId: 'com.example.app',
      teamId: 'TEAM123456',
      platform: ApplePlatform.macos,
    );
    const macSign = MacosSignOptions(appBundlePath: 'Built.app');
    final host = ShipHost.fake(isMacOS: true);

    final builds =
        <String, (Future<Object?> Function(VerbContext), List<String>)>{
          'flutter build ipa': (
            (c) => buildIosIpa(c, ios, host: host),
            ['flutter', 'build', 'ipa'],
          ),
          'flutter build ios --config-only': (
            (c) => buildIosIpa(
              c,
              ios,
              buildMethod: const XcodebuildArchive(),
              host: host,
            ),
            ['flutter', 'build', 'ios'],
          ),
          'xcodebuild archive': (
            (c) => buildIosIpa(
              c,
              ios,
              buildMethod: const XcodebuildArchive(),
              host: host,
            ),
            ['xcodebuild', '-workspace'],
          ),
          'xcodebuild -exportArchive': (
            (c) => buildIosIpa(
              c,
              ios,
              buildMethod: const XcodebuildArchive(),
              host: host,
            ),
            ['xcodebuild', '-exportArchive'],
          ),
          'flutter build macos': (
            (c) => buildMacosMasPkg(
              c,
              mac,
              outputPkgPath: 'out/app.pkg',
              installerIdentity: 'Installer',
              sign: macSign,
              host: host,
            ),
            ['flutter', 'build', 'macos'],
          ),
          'productbuild': (
            (c) => buildMacosMasPkg(
              c,
              mac,
              outputPkgPath: 'out/app.pkg',
              installerIdentity: 'Installer',
              sign: macSign,
              host: host,
            ),
            ['productbuild'],
          ),
          'ditto zip archive': (
            (c) => buildMacosArchive(
              c,
              mac,
              outputPath: 'out/app.zip',
              sign: const MacosSignOptions(
                appBundlePath: 'Built.app',
                signingIdentity: 'Developer ID',
              ),
              host: host,
            ),
            ['ditto', '-c'],
          ),
          for (final (name, argv) in [
            ('ditto stage app for DMG', ['ditto']),
            ('hdiutil create', ['hdiutil']),
            (
              'codesign DMG',
              ['codesign', '--force', '--sign', 'Developer ID', '--timestamp'],
            ),
          ])
            name: (
              (c) => buildMacosArchive(
                c,
                mac,
                outputPath: 'out/app.dmg',
                sign: const MacosSignOptions(
                  appBundlePath: 'Built.app',
                  signingIdentity: 'Developer ID',
                  hardenedRuntime: false,
                ),
                host: host,
              ),
              argv,
            ),
        };

    bool starts(List<String> argv, List<String> prefix) =>
        argv.length >= prefix.length &&
        List.generate(
          prefix.length,
          (i) => argv[i] == prefix[i],
        ).every((m) => m) &&
        (prefix.first != 'codesign' || argv.last.endsWith('.dmg'));

    for (final MapEntry(key: step, value: (build, prefix)) in builds.entries) {
      for (final ending in _Ending.values) {
        test('$step ${ending.name}', () async {
          late final RecordingVerbContext verb;
          verb = RecordingVerbContext(
            root: root.path,
            which: (name) => name,
            script: (call) {
              if (!starts(call.argv, prefix)) {
                return answer();
              }
              if (ending == _Ending.isStopped) {
                verb.interrupt();
              }
              return answer(exitCode: ending.childCode);
            },
          );

          expect(await _exitCode(verb, build), ending.code);
          expect(verb.logged.join('\n'), contains(ending.says));
          expect(verb.logged.join('\n'), contains(step));
          expect(starts(verb.calls.last.argv, prefix), isTrue);
        });
      }

      test('$step is not started after Ctrl-C', () async {
        final verb = RecordingVerbContext(
          root: root.path,
          which: (name) => name,
          otherwise: answer(),
        )..interrupt();

        expect(await _exitCode(verb, build), ExitCode.taskFailed);
        expect(verb.logged.join('\n'), contains('interrupted before'));
        expect(verb.calls, isEmpty);
      });
    }

    test('a package build returns the file it was asked to write', () async {
      final verb = RecordingVerbContext(
        root: root.path,
        which: (name) => name,
        otherwise: answer(),
      );

      final pkg = await buildMacosMasPkg(
        verb.context,
        mac,
        outputPkgPath: 'out/app.pkg',
        installerIdentity: 'Installer',
        sign: macSign,
        host: host,
      );

      expect(pkg.path, p.join(root.path, 'out', 'app.pkg'));
    });
  });

  group('what a notarization answers', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('xtask_ship_notary_codes_');
      File(p.join(root.path, 'app.dmg')).writeAsStringSync('dmg');
    });

    tearDown(() => root.deleteSync(recursive: true));

    const accepted = '{"id":"abc","status":"Accepted"}';
    for (final (name, program, submit, child, code, says, stops) in [
      ('xcrun is missing', 'submit', '', 3, 3, 'not found on PATH', false),
      (
        'submit is rejected',
        'submit',
        '{"status":"Invalid"}',
        0,
        1,
        'status `Invalid`',
        false,
      ),
      ('submit fails', 'submit', '', 70, 1, 'failed (exit 70)', false),
      ('submit is stopped', 'submit', '', 0, 1, 'interrupted during', false),
      ('stopped once Accepted', 'submit', accepted, 0, 4, 'right after', true),
      (
        'staple fails',
        'staple',
        '',
        70,
        4,
        'stapler staple` failed (exit 70)',
        false,
      ),
      (
        'staple never finds the ticket',
        'staple',
        '',
        65,
        4,
        'failed (exit 65)',
        false,
      ),
      ('staple is stopped', 'staple', '', 0, 4, 'interrupted during', true),
      (
        'validate fails',
        'validate',
        '',
        70,
        4,
        'validate` failed (exit 70)',
        false,
      ),
      (
        'assessment fails',
        'spctl',
        '',
        3,
        4,
        'spctl --assess` failed (exit 3)',
        false,
      ),
    ]) {
      test('$name: $code', () async {
        late final RecordingVerbContext verb;
        verb = RecordingVerbContext(
          root: root.path,
          which: (name) => name,
          script: (call) {
            final words = call.argv;
            if (words.contains(program) || words.first == program) {
              if (stops || name.endsWith('is stopped')) {
                verb.interrupt();
              }
              return answer(exitCode: child, stdout: submit);
            }
            return answer(stdout: words.contains('submit') ? accepted : '');
          },
        );

        final answered = await _exitCode(
          verb,
          (c) => notarizeMacos(
            c,
            'app.dmg',
            const NotarizationOptions(keychainProfile: 'p', assess: true),
            sleep: (_) async {},
            host: ShipHost.fake(isMacOS: true),
          ),
        );

        expect(answered, code);
        expect(verb.logged.join('\n'), contains(says));
        // The step that failed says so itself, once.
        expect(verb.logged.join('\n'), isNot(contains('post-notarization')));
      });
    }

    test('returns the id of the submission', () async {
      final verb = RecordingVerbContext(
        root: root.path,
        which: (name) => name,
        script: (call) =>
            answer(stdout: call.argv.contains('submit') ? accepted : ''),
      );

      final id = await notarizeMacos(
        verb.context,
        'app.dmg',
        const NotarizationOptions(keychainProfile: 'p'),
        host: ShipHost.fake(isMacOS: true),
      );

      expect(id, 'abc');
    });

    test('a post-notarization step that throws: 4', () async {
      final verb = RecordingVerbContext(
        root: root.path,
        which: (name) => name,
        script: (call) => call.argv.contains('submit')
            ? answer(stdout: accepted)
            : throw StateError('broken'),
      );

      final answered = await _exitCode(
        verb,
        (c) => notarizeMacos(
          c,
          'app.dmg',
          const NotarizationOptions(keychainProfile: 'p'),
          host: ShipHost.fake(isMacOS: true),
        ),
      );

      expect(answered, ExitCode.continuationFailed);
      expect(
        verb.logged.join('\n'),
        contains('post-notarization step failed: Bad state: broken'),
      );
    });
  });
}

void main() {
  _exitCodeTests();

  late Directory tempRoot;
  late Directory fakeHome;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('xtask_apple_build_test_');
    fakeHome = Directory(p.join(tempRoot.path, 'home'))..createSync();
  });

  tearDown(() {
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    Map<String, String> env = const {},
    List<String>? logs,
    List<_RecordedCmd>? commands,
    Future<int> Function(List<String> argv, {String? workingDirectory})? onRun,
    Future<Captured> Function(
      List<String> argv, {
      String? workingDirectory,
      Duration? timeout,
      String? stdin,
    })?
    onCapture,
    bool Function()? isInterrupted,
  }) => testContext(
    root: tempRoot.path,
    env: env,
    logs: logs,
    isInterrupted: isInterrupted,
    which: (name) => '/usr/bin/$name',
    script: (call) async {
      // `tee` is asked for only to show a build's output as it runs.
      if (call.kind == VerbCallKind.tee) {
        return answer();
      }
      final run = call.kind == VerbCallKind.run;
      commands?.add((
        kind: run ? 'run' : 'capture',
        argv: List<String>.from(call.argv),
        workingDirectory: call.workingDirectory,
        env: call.env.isEmpty ? null : call.env,
        timeout: call.timeout,
      ));
      if (run) {
        final code = await onRun?.call(
          call.argv,
          workingDirectory: call.workingDirectory,
        );
        return answer(exitCode: code ?? ExitCode.success);
      }
      return await onCapture?.call(
            call.argv,
            workingDirectory: call.workingDirectory,
            timeout: call.timeout,
            stdin: call.stdin,
          ) ??
          answer();
    },
  );

  group('buildIosIpa & appleBuildIpa', () {
    test('refuses off macOS and refuses macOS AppleApp', () async {
      final logs = <String>[];
      final ctx = makeContext(logs: logs);
      const iosApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
      );

      expect(
        await shipVerb(
          'build',
          (c) => buildIosIpa(c, iosApp, host: ShipHost.fake(isLinux: true)),
        )(ctx),
        ExitCode.invalidFile,
      );

      const macApp = AppleApp(
        bundleId: 'com.example.mac',
        teamId: 'TEAM123456',
        platform: ApplePlatform.macos,
      );
      expect(
        await shipVerb(
          'build',
          (c) => buildIosIpa(c, macApp, host: ShipHost.fake(isMacOS: true)),
        )(ctx),
        ExitCode.invalidFile,
      );
    });

    test('runs flutter build ipa inside withAppleSigning with generated '
        'ExportOptions.plist and full build flags', () async {
      final commands = <_RecordedCmd>[];
      String? capturedPlistXml;
      final ctx = makeContext(
        commands: commands,
        onRun: (argv, {workingDirectory}) async {
          if (argv.first == 'flutter') {
            final plistArg = argv.firstWhere(
              (a) => a.startsWith('--export-options-plist='),
            );
            final plistPath = plistArg.substring(
              '--export-options-plist='.length,
            );
            capturedPlistXml = File(plistPath).readAsStringSync();
          }
          return ExitCode.success;
        },
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          if (argv[0] == 'security' && argv[1] == 'cms') {
            return (exitCode: 0, stdout: _profilePlistXml(), stderr: '');
          }
          if (argv[0] == 'security' &&
              argv[1] == 'list-keychains' &&
              !argv.contains('-s')) {
            return (
              exitCode: 0,
              stdout: '    "/Users/ci/Library/Keychains/login.keychain-db"\n',
              stderr: '',
            );
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );

      const app = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        signing: AppleSigningConfig(
          certificateP12: InlineSecret('p12'),
          certificatePassword: InlineSecret('secret-pw'),
          provisioningProfiles: [InlineSecret('profile')],
          signingIdentity: 'Apple Distribution',
        ),
      );

      final verb = appleBuildIpa(
        app,
        version: const AppVersion(versionName: '2.3.4-rc.1', buildNumber: 99),
        host: ShipHost.fake(isMacOS: true),
        homeDirectory: fakeHome,
        now: () => DateTime.utc(2026, 12, 2),
        options: const FlutterBuildOptions(
          flavor: 'prod',
          obfuscate: true,
          splitDebugInfo: 'build/symbols',
          dartDefines: {'ENV': 'prod', 'API': 'https://api.example.com'},
          dartDefineFromFile: ['config/prod.json'],
        ),
      );

      expect(await verb(ctx), ExitCode.success);

      final flutterCmd = commands.singleWhere((c) => c.argv.first == 'flutter');
      expect(
        flutterCmd.argv,
        containsAllInOrder([
          'flutter',
          'build',
          'ipa',
          '--release',
          '--build-name=2.3.4',
          '--build-number=99',
          '--flavor',
          'prod',
          '--obfuscate',
          '--split-debug-info=build/symbols',
          '--dart-define=API=https://api.example.com',
          '--dart-define=ENV=prod',
          '--dart-define-from-file=config/prod.json',
        ]),
      );

      expect(capturedPlistXml, isNotNull);
      expect(
        capturedPlistXml,
        contains('<key>destination</key>\n  <string>export</string>'),
      );
      expect(capturedPlistXml, contains('<string>app-store-connect</string>'));
      expect(capturedPlistXml, contains('<key>teamID</key>'));
      expect(capturedPlistXml, contains('<string>TEAM123456</string>'));
      expect(capturedPlistXml, contains('<key>com.example.app</key>'));
      expect(capturedPlistXml, contains('<string>AppStore Profile</string>'));
      expect(capturedPlistXml, contains('<string>manual</string>'));

      // Ephemeral keychain deleted in finally after flutter finishes.
      expect(
        commands.any(
          (c) => c.argv.first == 'security' && c.argv[1] == 'delete-keychain',
        ),
        isTrue,
      );
    });

    test('supports native xcodebuild archive + -exportArchive for automatic '
        '(with -allowProvisioningUpdates & auth key) and manual signing '
        '(without global CODE_SIGN_STYLE=Manual) and preserves '
        'ExitCode.missingTool', () async {
      final commands = <_RecordedCmd>[];
      String? autoExportPlist;
      final ctx = makeContext(
        commands: commands,
        onRun: (argv, {workingDirectory}) async {
          if (argv.contains('-exportOptionsPlist')) {
            final idx = argv.indexOf('-exportOptionsPlist');
            autoExportPlist = File(argv[idx + 1]).readAsStringSync();
          }
          return ExitCode.success;
        },
      );
      const apiKey = AscApiKey(
        keyId: InlineSecret('KEY1234567'),
        issuerId: InlineSecret('issuer-uuid-1'),
        privateKey: InlineSecret(
          '-----BEGIN PRIVATE KEY-----\nTESTKEY\n-----END PRIVATE KEY-----',
        ),
      );
      const app = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        scheme: 'MyApp',
        workspace: 'ios/MyApp.xcworkspace',
        ascApiKey: apiKey,
      );

      final code = await shipVerb(
        'build',
        (c) => buildIosIpa(
          c,
          app,
          buildMethod: const XcodebuildArchive(),
          version: const AppVersion(versionName: '1.0.0', buildNumber: 7),
          host: ShipHost.fake(isMacOS: true),
        ),
      )(ctx);
      expect(code, ExitCode.success);

      final xcodeCmds = commands
          .where((c) => c.argv.first == 'xcodebuild')
          .map((c) => c.argv)
          .toList();
      expect(xcodeCmds, hasLength(2));
      expect(
        xcodeCmds[0],
        containsAllInOrder([
          'xcodebuild',
          '-workspace',
          'ios/MyApp.xcworkspace',
          '-scheme',
          'MyApp',
          '-configuration',
          'Release',
          '-destination',
          'generic/platform=iOS',
          'MARKETING_VERSION=1.0.0',
          'CURRENT_PROJECT_VERSION=7',
          'FLUTTER_BUILD_NAME=1.0.0',
          'FLUTTER_BUILD_NUMBER=7',
          'archive',
        ]),
      );
      expect(
        xcodeCmds[1],
        containsAllInOrder([
          'xcodebuild',
          '-exportArchive',
          '-allowProvisioningUpdates',
          '-authenticationKeyPath',
        ]),
      );
      expect(
        xcodeCmds[1],
        containsAllInOrder(['-authenticationKeyID', 'KEY1234567']),
      );
      expect(
        xcodeCmds[1],
        containsAllInOrder(['-authenticationKeyIssuerID', 'issuer-uuid-1']),
      );
      expect(
        autoExportPlist,
        contains('<key>destination</key>\n  <string>export</string>'),
      );
      expect(
        autoExportPlist,
        isNot(contains('<key>provisioningProfiles</key>')),
      );

      // Manual signing with xcodebuild must NOT force global
      // CODE_SIGN_STYLE=Manual over Pod/SPM targets during archive.
      final manualCmds = <_RecordedCmd>[];
      final manualCtx = makeContext(
        commands: manualCmds,
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          if (argv[0] == 'security' && argv[1] == 'cms') {
            return (exitCode: 0, stdout: _profilePlistXml(), stderr: '');
          }
          if (argv[0] == 'security' &&
              argv[1] == 'list-keychains' &&
              !argv.contains('-s')) {
            return (
              exitCode: 0,
              stdout: '    "/Users/ci/Library/Keychains/login.keychain-db"\n',
              stderr: '',
            );
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );
      const manualApp = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        signing: AppleSigningConfig(
          certificateP12: InlineSecret('p12'),
          certificatePassword: InlineSecret('secret-pw'),
          provisioningProfiles: [InlineSecret('profile')],
          signingIdentity: 'Apple Distribution',
        ),
      );
      expect(
        await shipVerb(
          'build',
          (c) => buildIosIpa(
            c,
            manualApp,
            buildMethod: const XcodebuildArchive(),
            host: ShipHost.fake(isMacOS: true),
            homeDirectory: fakeHome,
            now: () => DateTime.utc(2026, 12, 2),
          ),
        )(manualCtx),
        ExitCode.success,
      );
      final manualXcode = manualCmds
          .where((c) => c.argv.first == 'xcodebuild')
          .map((c) => c.argv)
          .toList();
      expect(manualXcode, hasLength(2));
      expect(manualXcode[0], isNot(contains('CODE_SIGN_STYLE=Manual')));
      expect(manualXcode[1], isNot(contains('-allowProvisioningUpdates')));

      // Manual signing with NO provisioning profiles fails pre-flight before
      // creating a keychain.
      final noProfileCmds = <_RecordedCmd>[];
      expect(
        await shipVerb(
          'build',
          (c) => buildIosIpa(
            c,
            const AppleApp(
              bundleId: 'com.example.app',
              teamId: 'TEAM123456',
              platform: ApplePlatform.ios,
              signing: AppleSigningConfig(
                certificateP12: InlineSecret('p12'),
                certificatePassword: InlineSecret('secret-pw'),
              ),
            ),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(makeContext(commands: noProfileCmds)),
        ExitCode.invalidFile,
      );
      expect(noProfileCmds, isEmpty);

      // Missing tool exit 3 preserved.
      final missingCtx = makeContext(
        onRun: (argv, {workingDirectory}) async => ExitCode.missingTool,
      );
      expect(
        await shipVerb(
          'build',
          (c) => buildIosIpa(
            c,
            app,
            host: ShipHost.fake(isMacOS: true),
          ),
        )(missingCtx),
        ExitCode.missingTool,
      );
    });

    test('rejects obfuscate without splitDebugInfo', () async {
      final ctx = makeContext();
      const app = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
      );
      expect(
        await shipVerb(
          'build',
          (c) => buildIosIpa(
            c,
            app,
            host: ShipHost.fake(isMacOS: true),
            options: const FlutterBuildOptions(
              obfuscate: true,
            ),
          ),
        )(ctx),
        ExitCode.invalidFile,
      );
    });
  });

  group('codesignInsideOut', () {
    test('signs deepest nested Mach-O binaries, framework Versions/A, and '
        'bundles inside-out before .app, preserves nested entitlements, and '
        'NEVER passes --deep', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'MyApp.app'));
      void writeMachO(String rel, [Uint8List? bytes]) {
        final f = File(p.join(appBundle.path, rel));
        f.parent.createSync(recursive: true);
        f.writeAsBytesSync(bytes ?? _machOBytes());
      }

      void writeText(String rel, String content) {
        final f = File(p.join(appBundle.path, rel));
        f.parent.createSync(recursive: true);
        f.writeAsStringSync(content);
      }

      // Build nested macOS .app structure
      writeText('Contents/Info.plist', _infoPlistXml(executable: 'MyApp'));
      writeMachO('Contents/MacOS/MyApp');
      writeMachO('Contents/MacOS/crashpad_handler', _fatMachOBytes());
      writeMachO('Contents/Helpers/cli-helper');
      writeMachO('Contents/Helpers/SubHelper.app/Contents/MacOS/SubHelper');
      writeMachO(
        'Contents/Frameworks/Outer.framework/Versions/A/Outer',
      );
      writeMachO(
        'Contents/Frameworks/Outer.framework/Versions/A/Frameworks/'
        'Inner.framework/Versions/A/Inner',
      );
      writeMachO(
        'Contents/Frameworks/Outer.framework/Versions/A/Frameworks/'
        'Inner.framework/Versions/A/Libraries/libdeep.dylib',
      );
      writeMachO('Contents/Frameworks/plugin.so', _machO32BeBytes());
      writeMachO(
        'Contents/PlugIns/Widget.appex/Contents/Frameworks/libwidget.dylib',
      );
      writeMachO('Contents/PlugIns/Widget.appex/Contents/MacOS/Widget');
      writeMachO('Contents/XPCServices/Worker.xpc/Contents/MacOS/Worker');

      // Add a macOS framework symlink (Versions/Current -> A) to verify
      // followLinks: false prevents duplicates/loops.
      final versionsDir = p.join(
        appBundle.path,
        'Contents',
        'Frameworks',
        'Outer.framework',
        'Versions',
      );
      Link(p.join(versionsDir, 'Current')).createSync('A');

      final entitlements = File(p.join(tempRoot.path, 'Release.entitlements'))
        ..writeAsStringSync('<plist/>');

      final commands = <_RecordedCmd>[];
      final ctx = makeContext(commands: commands);

      await codesignInsideOut(
        ctx,
        appBundle,
        identity: 'Developer ID Application: Example Inc (TEAM123456)',
        keychainPath: '/tmp/ephemeral.keychain-db',
        entitlementsPath: entitlements.path,
        host: ShipHost.fake(isMacOS: true),
      );

      final signCalls = commands
          .where((c) => c.argv.first == 'codesign')
          .map((c) => c.argv)
          .toList();
      expect(signCalls, isNotEmpty);

      // NEVER --deep!
      for (final argv in signCalls) {
        expect(argv, isNot(contains('--deep')));
        expect(argv, contains('--force'));
        expect(argv, contains('--timestamp'));
        expect(argv, containsAllInOrder(['--options', 'runtime']));
        expect(
          argv,
          containsAllInOrder(['--keychain', '/tmp/ephemeral.keychain-db']),
        );
      }

      final signedRelPaths = signCalls.map((argv) {
        final target = argv.last;
        return target == appBundle.path
            ? 'MyApp.app'
            : p.posix.joinAll(
                p.split(p.relative(target, from: appBundle.path)),
              );
      }).toList();

      // Main executables of outer and nested bundles and Info.plist are not
      // individually signed.
      expect(signedRelPaths, isNot(contains('Contents/Info.plist')));
      expect(signedRelPaths, isNot(contains('Contents/MacOS/MyApp')));
      expect(
        signedRelPaths,
        isNot(
          contains('Contents/Helpers/SubHelper.app/Contents/MacOS/SubHelper'),
        ),
      );
      expect(
        signedRelPaths,
        isNot(contains('Contents/PlugIns/Widget.appex/Contents/MacOS/Widget')),
      );
      expect(
        signedRelPaths,
        isNot(
          contains('Contents/XPCServices/Worker.xpc/Contents/MacOS/Worker'),
        ),
      );
      expect(
        signedRelPaths,
        isNot(contains('Contents/Frameworks/Outer.framework/Versions/A/Outer')),
      );

      // Strictly deepest-first inside-out ordering checks including Versions/A:
      final libDeepIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/Outer.framework/Versions/A/Frameworks/'
        'Inner.framework/Versions/A/Libraries/libdeep.dylib',
      );
      final innerVerAIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/Outer.framework/Versions/A/Frameworks/'
        'Inner.framework/Versions/A',
      );
      final innerFwIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/Outer.framework/Versions/A/Frameworks/'
        'Inner.framework',
      );
      final outerVerAIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/Outer.framework/Versions/A',
      );
      final outerFwIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/Outer.framework',
      );
      final libWidgetIdx = signedRelPaths.indexOf(
        'Contents/PlugIns/Widget.appex/Contents/Frameworks/libwidget.dylib',
      );
      final widgetAppexIdx = signedRelPaths.indexOf(
        'Contents/PlugIns/Widget.appex',
      );
      final xpcIdx = signedRelPaths.indexOf('Contents/XPCServices/Worker.xpc');
      final subHelperAppIdx = signedRelPaths.indexOf(
        'Contents/Helpers/SubHelper.app',
      );
      final cliHelperIdx = signedRelPaths.indexOf(
        'Contents/Helpers/cli-helper',
      );
      final crashpadIdx = signedRelPaths.indexOf(
        'Contents/MacOS/crashpad_handler',
      );
      final pluginSoIdx = signedRelPaths.indexOf(
        'Contents/Frameworks/plugin.so',
      );
      final appIdx = signedRelPaths.indexOf('MyApp.app');

      expect(libDeepIdx, greaterThanOrEqualTo(0));
      expect(innerVerAIdx, greaterThan(libDeepIdx));
      expect(innerFwIdx, greaterThan(innerVerAIdx));
      expect(outerVerAIdx, greaterThan(innerFwIdx));
      expect(outerFwIdx, greaterThan(outerVerAIdx));
      expect(libWidgetIdx, greaterThanOrEqualTo(0));
      expect(widgetAppexIdx, greaterThan(libWidgetIdx));
      expect(xpcIdx, greaterThanOrEqualTo(0));
      expect(subHelperAppIdx, greaterThanOrEqualTo(0));
      expect(cliHelperIdx, greaterThanOrEqualTo(0));
      expect(crashpadIdx, greaterThanOrEqualTo(0));
      expect(pluginSoIdx, greaterThanOrEqualTo(0));

      // Nested .appex/.xpc/.app preserve entitlements when no override given.
      expect(
        signCalls[widgetAppexIdx],
        contains('--preserve-metadata=entitlements'),
      );
      expect(signCalls[xpcIdx], contains('--preserve-metadata=entitlements'));
      expect(
        signCalls[subHelperAppIdx],
        contains('--preserve-metadata=entitlements'),
      );

      // Outer .app MUST be signed LAST, and ONLY it gets --entitlements!
      expect(appIdx, signedRelPaths.length - 1);
      for (var i = 0; i < signCalls.length - 1; i++) {
        expect(signCalls[i], isNot(contains('--entitlements')));
      }
      expect(
        signCalls.last,
        containsAllInOrder(['--entitlements', entitlements.path]),
      );
    });

    test('uses Mach-O magic, respects CFBundleExecutable, skips resource-only '
        '.bundle, and applies explicit nestedEntitlements overrides', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'DisplayName.app'));
      void writeBytes(String rel, List<int> bytes) {
        final f = File(p.join(appBundle.path, rel));
        f.parent.createSync(recursive: true);
        f.writeAsBytesSync(bytes);
      }

      // Main executable name differs from DisplayName.app!
      writeBytes(
        'Contents/Info.plist',
        utf8.encode(_infoPlistXml(executable: 'real_binary')),
      );
      writeBytes('Contents/MacOS/real_binary', _machOBytes());
      // Auxiliary Mach-O binary named DisplayName MUST be signed since it is
      // NOT CFBundleExecutable!
      writeBytes('Contents/MacOS/DisplayName', _machOBytes());
      // Non-Mach-O files that must NEVER be passed to codesign:
      writeBytes('Contents/MacOS/launcher.sh', utf8.encode('#!/bin/sh\n'));
      writeBytes('Contents/Helpers/notes.txt', utf8.encode('hello'));
      writeBytes('Contents/Resources/chrome.pak', utf8.encode('PAKDATA'));
      writeBytes('Contents/Resources/.DS_Store', const [
        0,
        0,
        0,
        1,
        0x42,
        0x75,
      ]);
      // Mach-O helpers in Resources, LaunchServices, and PrivilegedHelperTools:
      writeBytes('Contents/Resources/embedded-tool', _fatMachOBytes());
      writeBytes(
        'Contents/Library/LaunchServices/com.example.daemon',
        _machOBytes(),
      );
      writeBytes(
        'Contents/Library/PrivilegedHelperTools/com.example.priv',
        _machOBytes(),
      );
      // Resource-only *_Privacy.bundle (no CFBundleExecutable, no Mach-O):
      writeBytes(
        'Contents/Resources/FirebaseCore_Privacy.bundle/Contents/Info.plist',
        utf8.encode(_infoPlistXml()),
      );
      writeBytes(
        'Contents/Resources/FirebaseCore_Privacy.bundle/Contents/Resources/'
        'PrivacyInfo.xcprivacy',
        utf8.encode('<plist><dict/></plist>'),
      );
      // Code-bearing .bundle (has CFBundleExecutable + Mach-O):
      writeBytes(
        'Contents/PlugIns/Codec.bundle/Contents/Info.plist',
        utf8.encode(_infoPlistXml(executable: 'Codec')),
      );
      writeBytes(
        'Contents/PlugIns/Codec.bundle/Contents/MacOS/Codec',
        _machOBytes(),
      );
      // Nested bundles for nestedEntitlements override vs preserve test:
      writeBytes(
        'Contents/PlugIns/Widget.appex/Contents/MacOS/Widget',
        _machOBytes(),
      );
      writeBytes(
        'Contents/XPCServices/Worker.xpc/Contents/MacOS/Worker',
        _machOBytes(),
      );

      final widgetEnt = File(p.join(tempRoot.path, 'Widget.entitlements'))
        ..writeAsStringSync('<plist><dict/></plist>');

      final commands = <_RecordedCmd>[];
      await codesignInsideOut(
        makeContext(commands: commands),
        appBundle,
        identity: 'Developer ID Application: Example',
        nestedEntitlements: {
          'Contents/PlugIns/Widget.appex': widgetEnt.path,
        },
        host: ShipHost.fake(isMacOS: true),
      );

      final byTarget = <String, List<String>>{};
      for (final cmd in commands) {
        final target = cmd.argv.last;
        final rel = target == appBundle.path
            ? 'DisplayName.app'
            : p.posix.joinAll(
                p.split(p.relative(target, from: appBundle.path)),
              );
        byTarget[rel] = cmd.argv;
      }

      // Main CFBundleExecutable not signed separately; auxiliary DisplayName IS
      expect(byTarget.containsKey('Contents/MacOS/real_binary'), isFalse);
      expect(byTarget.containsKey('Contents/MacOS/DisplayName'), isTrue);

      // Scripts and resource files NEVER signed
      expect(byTarget.containsKey('Contents/MacOS/launcher.sh'), isFalse);
      expect(byTarget.containsKey('Contents/Helpers/notes.txt'), isFalse);
      expect(byTarget.containsKey('Contents/Resources/chrome.pak'), isFalse);
      expect(byTarget.containsKey('Contents/Resources/.DS_Store'), isFalse);

      // Mach-O helpers in Resources/LaunchServices/PrivilegedHelperTools ARE
      expect(byTarget.containsKey('Contents/Resources/embedded-tool'), isTrue);
      expect(
        byTarget.containsKey(
          'Contents/Library/LaunchServices/com.example.daemon',
        ),
        isTrue,
      );
      expect(
        byTarget.containsKey(
          'Contents/Library/PrivilegedHelperTools/com.example.priv',
        ),
        isTrue,
      );

      // Resource-only Privacy bundle skipped; code-bearing Codec.bundle signed
      expect(
        byTarget.containsKey('Contents/Resources/FirebaseCore_Privacy.bundle'),
        isFalse,
      );
      expect(byTarget.containsKey('Contents/PlugIns/Codec.bundle'), isTrue);
      expect(
        byTarget.containsKey(
          'Contents/PlugIns/Codec.bundle/Contents/MacOS/Codec',
        ),
        isFalse,
      );

      // Widget.appex uses explicit override (no --preserve-metadata),
      // Worker.xpc preserves entitlements automatically!
      expect(
        byTarget['Contents/PlugIns/Widget.appex'],
        containsAllInOrder(['--entitlements', widgetEnt.path]),
      );
      expect(
        byTarget['Contents/PlugIns/Widget.appex'],
        isNot(contains('--preserve-metadata=entitlements')),
      );
      expect(
        byTarget['Contents/XPCServices/Worker.xpc'],
        contains('--preserve-metadata=entitlements'),
      );
    });

    test('omits --options runtime when hardenedRuntime is false', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'Plain.app'))
        ..createSync();
      final commands = <_RecordedCmd>[];
      await codesignInsideOut(
        makeContext(commands: commands),
        appBundle,
        identity: 'Apple Development',
        hardenedRuntime: false,
        host: ShipHost.fake(isMacOS: true),
      );
      expect(commands, hasLength(1));
      expect(commands.single.argv, isNot(contains('--options')));
      expect(commands.single.argv, isNot(contains('runtime')));
      expect(commands.single.argv, isNot(contains('--deep')));
    });

    test('signs the outer .app with preserve-metadata when no entitlements '
        'file is given, and ignores Java .class files as fat Mach-O', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'Plain.app'));
      File(p.join(appBundle.path, 'Contents', 'MacOS', 'Plain'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(_machOBytes());
      File(p.join(appBundle.path, 'Contents', 'Resources', 'Foo.class'))
        ..createSync(recursive: true)
        // CAFEBABE, minor 0, major 52.
        ..writeAsBytesSync(const [0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 52]);
      final commands = <_RecordedCmd>[];
      await codesignInsideOut(
        makeContext(commands: commands),
        appBundle,
        identity: 'Dev ID',
        host: ShipHost.fake(isMacOS: true),
      );
      final signCalls = commands
          .where((c) => c.argv.first == 'codesign')
          .map((c) => c.argv)
          .toList();
      expect(signCalls.last, contains('--preserve-metadata=entitlements'));
      expect(signCalls.last, isNot(contains('--entitlements')));
      expect(
        signCalls.any((a) => a.last.endsWith('Foo.class')),
        isFalse,
      );
    });

    test('refuses off macOS and preserves ExitCode.missingTool', () async {
      final appBundle = Directory(p.join(tempRoot.path, 'MyApp.app'))
        ..createSync();
      await expectLater(
        codesignInsideOut(
          makeContext(),
          appBundle,
          identity: 'Dev ID',
          host: ShipHost.fake(isLinux: true),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      final missingCtx = makeContext(
        onCapture: (argv, {workingDirectory, timeout, stdin}) async =>
            (exitCode: ExitCode.missingTool, stdout: '', stderr: ''),
      );
      await expectLater(
        codesignInsideOut(
          missingCtx,
          appBundle,
          identity: 'Dev ID',
          host: ShipHost.fake(isMacOS: true),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.missingTool,
          ),
        ),
      );
    });
  });

  group('buildMacosMasPkg & buildMacosArchive', () {
    Directory createBuiltMacApp({String? flavor}) {
      final configDir = flavor == null ? 'Release' : 'Release-$flavor';
      final appDir = Directory(
        p.join(
          tempRoot.path,
          'build',
          'macos',
          'Build',
          'Products',
          configDir,
          'MyApp.app',
        ),
      );
      File(p.join(appDir.path, 'Contents', 'Frameworks', 'liba.dylib'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(_machOBytes());
      return appDir;
    }

    test('buildMacosMasPkg runs flutter build macos, codesignInsideOut, and '
        'productbuild', () async {
      final appBundle = createBuiltMacApp();
      final commands = <_RecordedCmd>[];
      final ctx = makeContext(commands: commands);

      const app = AppleApp(
        bundleId: 'com.example.mac',
        teamId: 'TEAM123456',
        platform: ApplePlatform.macos,
      );

      final code = await appleBuildMacosPkg(
        app,
        outputPkgPath: 'dist/MyApp.pkg',
        installerIdentity: '3rd Party Mac Developer Installer: Example',
        version: const AppVersion(versionName: '1.4.0', buildNumber: 12),
        host: ShipHost.fake(isMacOS: true),
        sign: const MacosSignOptions(
          signingIdentity: '3rd Party Mac Developer Application: Example',
        ),
      )(ctx);

      expect(code, ExitCode.success);
      expect(
        commands.any(
          (c) =>
              c.argv.first == 'flutter' &&
              c.argv.contains('macos') &&
              c.argv.contains('--build-name=1.4.0') &&
              c.argv.contains('--build-number=12'),
        ),
        isTrue,
      );
      expect(commands.any((c) => c.argv.first == 'codesign'), isTrue);
      final pkgCmd = commands.singleWhere(
        (c) => c.argv.first == 'productbuild',
      );
      expect(pkgCmd.argv, [
        'productbuild',
        '--component',
        appBundle.path,
        '/Applications',
        '--sign',
        '3rd Party Mac Developer Installer: Example',
        p.join(tempRoot.path, 'dist', 'MyApp.pkg'),
      ]);
    });

    test('buildMacosArchive creates signed .dmg or .zip via ditto', () async {
      final appBundle = createBuiltMacApp();
      const app = AppleApp(
        bundleId: 'com.example.mac',
        teamId: 'TEAM123456',
        platform: ApplePlatform.macos,
        exportMethod: AppleExportMethod.developerId,
      );

      // DMG flow
      final dmgCmds = <_RecordedCmd>[];
      final dmgCode = await appleBuildMacosArchive(
        app,
        outputPath: 'dist/MyApp.dmg',
        volumeName: 'MyApp Installer',
        host: ShipHost.fake(isMacOS: true),
        sign: const MacosSignOptions(
          skipBuild: true,
          signingIdentity: 'Developer ID Application: Example',
        ),
      )(makeContext(commands: dmgCmds));
      expect(dmgCode, ExitCode.success);
      final hdiutilCmd = dmgCmds.singleWhere((c) => c.argv.first == 'hdiutil');
      expect(
        hdiutilCmd.argv,
        containsAllInOrder([
          'hdiutil',
          'create',
          '-volname',
          'MyApp Installer',
          '-ov',
          '-format',
          'UDZO',
          p.join(tempRoot.path, 'dist', 'MyApp.dmg'),
        ]),
      );
      // Last command signs the .dmg itself
      expect(dmgCmds.last.argv.first, 'codesign');
      expect(
        dmgCmds.last.argv.last,
        p.join(tempRoot.path, 'dist', 'MyApp.dmg'),
      );

      // ZIP flow
      final zipCmds = <_RecordedCmd>[];
      final zipCode = await shipVerb(
        'build',
        (c) => buildMacosArchive(
          c,
          app,
          outputPath: 'dist/MyApp.zip',
          host: ShipHost.fake(isMacOS: true),
          sign: const MacosSignOptions(
            skipBuild: true,
            signingIdentity: 'Developer ID Application: Example',
          ),
        ),
      )(makeContext(commands: zipCmds));
      expect(zipCode, ExitCode.success);
      expect(zipCmds.where((c) => c.argv.first == 'hdiutil'), isEmpty);
      expect(zipCmds.last.argv, [
        'ditto',
        '-c',
        '-k',
        '--keepParent',
        appBundle.path,
        p.join(tempRoot.path, 'dist', 'MyApp.zip'),
      ]);
    });

    test('resolves flavored macOS output Release-<flavor> and rejects non-.dmg '
        'outputPath when format is dmg', () async {
      final prodAppBundle = createBuiltMacApp(flavor: 'prod');
      const flavoredApp = AppleApp(
        bundleId: 'com.example.mac',
        teamId: 'TEAM123456',
        platform: ApplePlatform.macos,
        flavor: 'prod',
      );

      final pkgCmds = <_RecordedCmd>[];
      expect(
        await shipVerb(
          'build',
          (c) => buildMacosMasPkg(
            c,
            flavoredApp,
            outputPkgPath: 'dist/MyApp-prod.pkg',
            installerIdentity: '3rd Party Mac Developer Installer: Example',
            host: ShipHost.fake(isMacOS: true),
            sign: const MacosSignOptions(
              skipBuild: true,
            ),
          ),
        )(makeContext(commands: pkgCmds)),
        ExitCode.success,
      );
      final pkgCmd = pkgCmds.singleWhere((c) => c.argv.first == 'productbuild');
      expect(pkgCmd.argv, contains(prodAppBundle.path));

      final dmgCmds = <_RecordedCmd>[];
      expect(
        await shipVerb(
          'build',
          (c) => buildMacosArchive(
            c,
            flavoredApp,
            outputPath: 'dist/MyApp-prod.dmg',
            host: ShipHost.fake(isMacOS: true),
            sign: const MacosSignOptions(
              skipBuild: true,
              signingIdentity: 'Developer ID Application: Example',
            ),
          ),
        )(makeContext(commands: dmgCmds)),
        ExitCode.success,
      );
      expect(
        dmgCmds.any(
          (c) => c.argv.first == 'ditto' && c.argv.contains(prodAppBundle.path),
        ),
        isTrue,
      );

      // Non-.dmg outputPath with format: dmg fails pre-flight.
      final badDmgCmds = <_RecordedCmd>[];
      expect(
        await shipVerb(
          'build',
          (c) => buildMacosArchive(
            c,
            flavoredApp,
            outputPath: 'dist/MyApp-prod.archive',
            format: MacosArchiveFormat.dmg,
            host: ShipHost.fake(isMacOS: true),
            sign: const MacosSignOptions(
              skipBuild: true,
              signingIdentity: 'Developer ID Application: Example',
            ),
          ),
        )(makeContext(commands: badDmgCmds)),
        ExitCode.invalidFile,
      );
      expect(badDmgCmds, isEmpty);
    });
  });

  group('the macOS packages, step by step', () {
    const app = AppleApp(
      bundleId: 'com.example.mac',
      teamId: 'TEAM123456',
      platform: ApplePlatform.macos,
    );
    const signedApp = AppleApp(
      bundleId: 'com.example.mac',
      teamId: 'TEAM123456',
      platform: ApplePlatform.macos,
      signing: AppleSigningConfig(
        certificateP12: InlineSecret('p12'),
        certificatePassword: InlineSecret('secret-pw'),
        signingIdentity: 'Developer ID Application: Configured',
        installerIdentity: 'Installer: Configured',
      ),
    );

    late String appPath;
    late String libPath;

    setUp(() {
      appPath = p.join(
        tempRoot.path,
        'build',
        'macos',
        'Build',
        'Products',
        'Release',
        'MyApp.app',
      );
      libPath = p.join(appPath, 'Contents', 'Frameworks', 'liba.dylib');
      File(libPath)
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(_machOBytes());
      File(p.join(tempRoot.path, 'app.entitlements')).writeAsStringSync('e');
    });

    /// Every program but the keychain's own, with what differs between runs
    /// named: the DMG staging directory and the session keychain.
    Future<List<List<String>>> steps(
      Future<int> Function(VerbContext context) run,
    ) async {
      final commands = <_RecordedCmd>[];
      expect(await run(makeContext(commands: commands)), ExitCode.success);
      return [
        for (final command in commands)
          if (!{'security', 'chmod'}.contains(command.argv.first))
            [
              for (var i = 0; i < command.argv.length; i++)
                if (i > 0 && command.argv[i - 1] == '--keychain')
                  '<keychain>'
                else
                  command.argv[i].replaceAll(
                    RegExp(r'^.*[/\\]dmg_stage'),
                    '<stage>',
                  ),
            ],
      ];
    }

    const flutter = [
      'flutter',
      'build',
      'macos',
      '--release',
      '--build-name=1.4.0',
      '--build-number=12',
      '--no-pub',
    ];

    List<String> signLib(String identity, {bool keychain = false}) => [
      'codesign',
      '--force',
      '--sign',
      identity,
      '--timestamp',
      '--options',
      'runtime',
      if (keychain) ...['--keychain', '<keychain>'],
      libPath,
    ];

    List<String> signApp(String identity, {bool keychain = false}) => [
      'codesign',
      '--force',
      '--sign',
      identity,
      '--timestamp',
      '--options',
      'runtime',

      '--entitlements',
      p.join(tempRoot.path, 'app.entitlements'),
      if (keychain) ...['--keychain', '<keychain>'],
      appPath,
    ];

    const version = AppVersion(versionName: '1.4.0', buildNumber: 12);
    final mac = ShipHost.fake(isMacOS: true);

    for (final signed in [false, true]) {
      final session = signed ? 'in a signing session' : 'without signing';
      final identity = signed
          ? 'Developer ID Application: Configured'
          : 'Developer ID Application: Given';

      test('pkg $session: build, sign inside out, productbuild', () async {
        final installer = signed ? 'Installer: Configured' : 'Installer: Given';
        expect(
          await steps(
            (context) => shipVerb(
              'build',
              (c) => buildMacosMasPkg(
                c,
                signed ? signedApp : app,
                outputPkgPath: 'dist/MyApp.pkg',
                version: version,
                options: const FlutterBuildOptions(extraArgs: ['--no-pub']),
                installerIdentity: signed ? null : installer,
                host: mac,
                homeDirectory: fakeHome,
                sign: MacosSignOptions(
                  signingIdentity: signed ? null : identity,
                  entitlementsPath: 'app.entitlements',
                ),
              ),
            )(context),
          ),
          [
            flutter,
            signLib(identity, keychain: signed),
            signApp(identity, keychain: signed),
            [
              'productbuild',
              '--component',
              appPath,
              '/Applications',
              '--sign',
              installer,
              if (signed) ...['--keychain', '<keychain>'],
              p.join(tempRoot.path, 'dist', 'MyApp.pkg'),
            ],
          ],
        );
      });

      for (final extension in ['dmg', 'zip']) {
        test('$extension $session: build, sign inside out, pack', () async {
          final output = p.join(tempRoot.path, 'dist', 'MyApp.$extension');
          expect(
            await steps(
              (context) => shipVerb(
                'build',
                (c) => buildMacosArchive(
                  c,
                  signed ? signedApp : app,
                  outputPath: 'dist/MyApp.$extension',
                  version: version,
                  options: const FlutterBuildOptions(extraArgs: ['--no-pub']),
                  host: mac,
                  homeDirectory: fakeHome,
                  sign: MacosSignOptions(
                    signingIdentity: signed ? null : identity,
                    entitlementsPath: 'app.entitlements',
                  ),
                ),
              )(context),
            ),
            [
              flutter,
              signLib(identity, keychain: signed),
              signApp(identity, keychain: signed),
              if (extension == 'zip')
                ['ditto', '-c', '-k', '--keepParent', appPath, output]
              else ...[
                ['ditto', appPath, p.join('<stage>', 'MyApp.app')],
                [
                  'hdiutil',
                  'create',
                  '-volname',
                  'MyApp',
                  '-srcfolder',
                  '<stage>',
                  '-ov',
                  '-format',
                  'UDZO',
                  output,
                ],
                [
                  'codesign',
                  '--force',
                  '--sign',
                  identity,
                  '--timestamp',
                  if (signed) ...['--keychain', '<keychain>'],
                  output,
                ],
              ],
            ],
          );
        });
      }
    }

    test('a failed build or package step ends the run with its exit', () async {
      for (final failing in ['flutter', 'productbuild', 'ditto', 'hdiutil']) {
        final commands = <_RecordedCmd>[];
        final context = makeContext(
          commands: commands,
          onRun: (argv, {workingDirectory}) async =>
              argv.first == failing ? 7 : ExitCode.success,
        );
        final code = failing == 'productbuild' || failing == 'flutter'
            ? await shipVerb(
                'build',
                (c) => buildMacosMasPkg(
                  c,
                  app,
                  outputPkgPath: 'dist/MyApp.pkg',
                  installerIdentity: 'Installer: Given',
                  host: mac,
                ),
              )(context)
            : await shipVerb(
                'build',
                (c) => buildMacosArchive(
                  c,
                  app,
                  outputPath: 'dist/MyApp.dmg',
                  host: mac,
                  sign: const MacosSignOptions(
                    signingIdentity: 'Developer ID Application: Given',
                  ),
                ),
              )(context);
        expect(code, ExitCode.taskFailed, reason: failing);
        expect(commands.last.argv.first, failing);
      }
    });

    test(
      'which refusal comes first: pkg asks for its installer identity '
      'before the entitlements, dmg for its signing identity after',
      () async {
        final logs = <String>[];
        await shipVerb(
          'build',
          (c) => buildMacosMasPkg(
            c,
            app,
            outputPkgPath: 'dist/MyApp.pkg',
            host: mac,
            sign: const MacosSignOptions(
              entitlementsPath: 'missing.entitlements',
            ),
          ),
        )(makeContext(logs: logs));
        expect(logs.single, contains('requires an installerIdentity'));
        logs.clear();
        await shipVerb(
          'build',
          (c) => buildMacosArchive(
            c,
            app,
            outputPath: 'dist/MyApp.dmg',
            host: mac,
            sign: const MacosSignOptions(
              entitlementsPath: 'missing.entitlements',
            ),
          ),
        )(makeContext(logs: logs));
        expect(logs.single, contains('entitlements file'));
      },
    );
  });

  group('the profiles of a Mac App Store package', () {
    const sandbox = 'com.apple.security.app-sandbox';
    const appIdKey = 'com.apple.application-identifier';
    const teamKey = 'com.apple.developer.team-identifier';
    const identifiers = {
      appIdKey: 'TEAM123456.com.example.mac',
      teamKey: 'TEAM123456',
    };

    /// What `security cms -D` answers for a macOS profile; a profile is that
    /// text here, so what is embedded can be told apart.
    String profile({
      String name = 'MAS',
      String uuid = 'AAAA-1111',
      String id = 'com.example.mac',
      String team = 'TEAM123456',
      String platform = 'OSX',
      String extra = '',
      String expires = '2029-01-01T00:00:00Z',
    }) =>
        '<?xml version="1.0" encoding="UTF-8"?> <plist version="1.0"><dict> '
        '<key>UUID</key><string>$uuid</string>'
        '<key>Name</key><string>$name</string>'
        '<key>Platform</key><array><string>$platform</string></array>'
        '<key>TeamIdentifier</key><array><string>$team</string></array>'
        '<key>ExpirationDate</key><date>$expires</date>$extra'
        '<key>Entitlements</key><dict>'
        '<key>$appIdKey</key><string>$team.$id</string>'
        '<key>$teamKey</key><string>$team</string>'
        '</dict></dict></plist>';

    AppleApp app([List<String> profiles = const []]) => AppleApp(
      bundleId: 'com.example.mac',
      teamId: 'TEAM123456',
      platform: ApplePlatform.macos,
      signing: AppleSigningConfig(
        certificateP12: const InlineSecret('p12'),
        certificatePassword: const InlineSecret('secret-pw'),
        provisioningProfiles: [for (final xml in profiles) InlineSecret(xml)],
        signingIdentity: 'Apple Distribution: Example',
        installerIdentity: 'Installer: Example',
      ),
    );

    late Directory bundle;

    setUp(() {
      bundle = Directory(
        p.join(
          tempRoot.path,
          'build',
          'macos',
          'Build',
          'Products',
          'Release',
          'MyApp.app',
        ),
      )..createSync(recursive: true);
    });

    String embeddedIn(String path) => p.join(
      path,
      'Contents',
      'embedded.provisionprofile',
    );

    Directory extension(String id) {
      final appex = Directory(
        p.join(bundle.path, 'Contents', 'PlugIns', 'Share.appex'),
      );
      File(p.join(appex.path, 'Contents', 'Info.plist'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(_infoPlistXml(bundleId: id));
      return appex;
    }

    /// Runs the pkg build. [signed] is what `codesign -d` answers for every
    /// bundle; [sealed] gets, per bundle name, the entitlements it was signed
    /// with, `null` for those it had.
    Future<int> build(
      AppleApp app, {
      Map<String, Object?> signed = const {sandbox: true},
      Map<String, Map<String, Object?>?>? sealed,
      Map<String, String>? entitlementsFiles,
      MacosSignOptions sign = const MacosSignOptions(),
      List<String>? logs,
      List<_RecordedCmd>? commands,
      bool dmg = false,
    }) {
      final context = makeContext(
        logs: logs,
        commands: commands,
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          var stdout = '';
          if (argv[0] == 'security' && argv[1] == 'cms') {
            stdout = File(argv.last).readAsStringSync();
          } else if (argv[0] == 'security' &&
              argv[1] == 'list-keychains' &&
              !argv.contains('-s')) {
            stdout = '    "/Users/ci/Library/Keychains/login.keychain-db"\n';
          } else if (argv[0] == 'codesign' && argv[1] == '-d') {
            stdout = encodePlistXml(signed);
          } else if (argv[0] == 'codesign') {
            final at = argv.indexOf('--entitlements');
            sealed?[p.basename(argv.last)] = at < 0
                ? null
                : parsePlistBytes(File(argv[at + 1]).readAsBytesSync())!
                      as Map<String, Object?>;
            entitlementsFiles?[p.basename(argv.last)] = at < 0
                ? ''
                : argv[at + 1];
          }
          return (exitCode: 0, stdout: stdout, stderr: '');
        },
      );
      return shipVerb(
        'build',
        (c) => dmg
            ? buildMacosArchive(
                c,
                app,
                outputPath: 'dist/MyApp.dmg',
                sign: sign,
                host: ShipHost.fake(isMacOS: true),
                homeDirectory: fakeHome,
              )
            : buildMacosMasPkg(
                c,
                app,
                outputPkgPath: 'dist/MyApp.pkg',
                sign: sign,
                host: ShipHost.fake(isMacOS: true),
                homeDirectory: fakeHome,
              ),
      )(context);
    }

    File writeEntitlements(Map<String, Object?> entitlements) => File(
      p.join(tempRoot.path, 'app.entitlements'),
    )..writeAsStringSync(encodePlistXml(entitlements));

    test('the fitting profile is in the app before it is signed, and its '
        'identifiers are added to what the app was built with', () async {
      final sealed = <String, Map<String, Object?>?>{};
      final logs = <String>[];
      final xml = profile();
      final code = await build(app([xml]), sealed: sealed, logs: logs);
      expect(code, ExitCode.success, reason: logs.join('\n'));
      expect(File(embeddedIn(bundle.path)).readAsStringSync(), xml);
      expect(sealed['MyApp.app'], {sandbox: true, ...identifiers});
      expect(logs.join('\n'), contains('$appIdKey=TEAM123456.com.example.mac'));
    });

    test('an entitlements file is added to in a copy, and left as it '
        'is', () async {
      final given = writeEntitlements({sandbox: true});
      final before = given.readAsStringSync();
      final sealed = <String, Map<String, Object?>?>{};
      final logs = <String>[];
      final code = await build(
        app([profile()]),
        sealed: sealed,
        logs: logs,
        sign: const MacosSignOptions(entitlementsPath: 'app.entitlements'),
      );
      expect(code, ExitCode.success, reason: logs.join('\n'));
      expect(sealed['MyApp.app'], {sandbox: true, ...identifiers});
      expect(given.readAsStringSync(), before);
      expect(logs.join('\n'), contains('left as it is'));
    });

    test('an entitlements file that has the identifiers is signed with as it '
        'is', () async {
      final given = writeEntitlements({sandbox: true, ...identifiers});
      final files = <String, String>{};
      final code = await build(
        app([profile()]),
        entitlementsFiles: files,
        sign: const MacosSignOptions(entitlementsPath: 'app.entitlements'),
      );
      expect(code, ExitCode.success);
      expect(files['MyApp.app'], given.path);
    });

    test('an entitlements file that names another app is refused before the '
        'build', () async {
      writeEntitlements({appIdKey: 'TEAM123456.com.example.other'});
      final logs = <String>[];
      final commands = <_RecordedCmd>[];
      final code = await build(
        app([profile()]),
        logs: logs,
        commands: commands,
        sign: const MacosSignOptions(entitlementsPath: 'app.entitlements'),
      );
      expect(code, ExitCode.invalidFile);
      expect(commands.where((c) => c.argv.first == 'flutter'), isEmpty);
      expect(logs.join('\n'), contains('com.example.other'));
    });

    for (final (what, xml, says) in [
      ('an iOS profile', profile(platform: 'iOS'), 'not a macOS profile'),
      (
        'a development profile',
        profile(extra: '<key>ProvisionedDevices</key><array/>'),
        'development',
      ),
      (
        'a Developer ID profile',
        profile(extra: '<key>ProvisionsAllDevices</key><true/>'),
        'Developer ID',
      ),
      ('another team', profile(team: 'OTHER12345'), 'OTHER12345'),
      ('another app', profile(id: 'com.example.other'), 'com.example.other'),
    ]) {
      test('$what given alone is refused with 2 before the build', () async {
        final logs = <String>[];
        final commands = <_RecordedCmd>[];
        final code = await build(app([xml]), logs: logs, commands: commands);
        expect(code, ExitCode.invalidFile, reason: logs.join('\n'));
        expect(commands.where((c) => c.argv.first == 'flutter'), isEmpty);
        expect(logs.join('\n'), allOf(contains('`MAS`'), contains(says)));
      });
    }

    test('an exact profile goes before a wildcard, which fits '
        'too', () async {
      final wildcard = profile(name: 'Any', uuid: 'BBBB-2222', id: '*');
      final exact = profile();
      expect(await build(app([wildcard, exact])), ExitCode.success);
      expect(File(embeddedIn(bundle.path)).readAsStringSync(), exact);
      expect(await build(app([wildcard])), ExitCode.success);
      expect(File(embeddedIn(bundle.path)).readAsStringSync(), wildcard);
    });

    test('an app extension gets the profile of its own identifier', () async {
      final appex = extension('com.example.mac.share');
      final own = profile(
        name: 'Share',
        uuid: 'CCCC-3333',
        id: 'com.example.mac.share',
      );
      final sealed = <String, Map<String, Object?>?>{};
      final logs = <String>[];
      final code = await build(
        app([profile(), own]),
        sealed: sealed,
        logs: logs,
      );
      expect(code, ExitCode.success, reason: logs.join('\n'));
      expect(File(embeddedIn(appex.path)).readAsStringSync(), own);
      expect(sealed['Share.appex'], {
        sandbox: true,
        appIdKey: 'TEAM123456.com.example.mac.share',
        teamKey: 'TEAM123456',
      });
    });

    test('an app extension no profile fits is signed as before, and the log '
        'says it has none', () async {
      final appex = extension('com.example.mac.share');
      final sealed = <String, Map<String, Object?>?>{};
      final logs = <String>[];
      final code = await build(app([profile()]), sealed: sealed, logs: logs);
      expect(code, ExitCode.success);
      expect(File(embeddedIn(appex.path)).existsSync(), isFalse);
      expect(sealed['Share.appex'], isNull);
      expect(
        logs.join('\n'),
        contains('`Share.appex` carries no provisioning profile'),
      );
    });

    test('with none given, what Xcode embedded stays and its identifiers are '
        'signed', () async {
      final xcodes = profile(name: 'Xcode');
      File(embeddedIn(bundle.path))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(xcodes);
      final sealed = <String, Map<String, Object?>?>{};
      expect(await build(app(), sealed: sealed), ExitCode.success);
      expect(File(embeddedIn(bundle.path)).readAsStringSync(), xcodes);
      expect(sealed['MyApp.app'], {sandbox: true, ...identifiers});
    });

    test('a development profile Xcode embedded stays, and the log says '
        'TestFlight does not take it', () async {
      File(embeddedIn(bundle.path))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          profile(extra: '<key>ProvisionedDevices</key><array/>'),
        );
      final sealed = <String, Map<String, Object?>?>{};
      final logs = <String>[];
      expect(
        await build(app(), sealed: sealed, logs: logs),
        ExitCode.success,
      );
      expect(sealed['MyApp.app'], isNull);
      expect(
        logs.join('\n'),
        allOf(contains('development'), contains('TestFlight')),
      );
    });

    test('with no profile anywhere, the log says the package is not one for '
        'TestFlight', () async {
      final sealed = <String, Map<String, Object?>?>{};
      final logs = <String>[];
      expect(
        await build(app(), sealed: sealed, logs: logs),
        ExitCode.success,
      );
      expect(sealed['MyApp.app'], isNull);
      expect(File(embeddedIn(bundle.path)).existsSync(), isFalse);
      expect(
        logs.join('\n'),
        allOf(
          contains('carries no provisioning profile'),
          contains('not for TestFlight'),
        ),
      );
    });

    test('a .dmg takes no profile and refuses none', () async {
      final sealed = <String, Map<String, Object?>?>{};
      final logs = <String>[];
      final code = await build(
        app([profile(platform: 'iOS')]),
        sealed: sealed,
        logs: logs,
        dmg: true,
      );
      expect(code, ExitCode.success, reason: logs.join('\n'));
      expect(File(embeddedIn(bundle.path)).existsSync(), isFalse);
      expect(sealed['MyApp.app'], isNull);
    });

    test('a plist that is written reads back as it was', () {
      final value = <String, Object?>{
        'a': 'x<&>y\r\n',
        'b': true,
        'c': 7,
        'd': 1.5,
        'e': [false, <String, Object?>{}],
        'f': Uint8List.fromList([1, 2, 3]),
        'g': DateTime.utc(2029, 3, 4, 5, 6, 7),
      };
      expect(parsePlistXml(encodePlistXml(value)), value);
    });
  });

  group('notarizeMacos & appleNotarize', () {
    const apiKey = AscApiKey(
      keyId: InlineSecret('KEY1234567'),
      issuerId: InlineSecret('issuer-uuid-abc'),
      privateKey: InlineSecret(
        '-----BEGIN PRIVATE KEY-----\nP8DATA\n-----END PRIVATE KEY-----',
      ),
    );

    test('Accepted flow submits with materialized .p8, staples, validates, '
        'and assesses via spctl', () async {
      final dmg = File(p.join(tempRoot.path, 'MyApp.dmg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final commands = <_RecordedCmd>[];
      String? p8PathDuringSubmit;
      var p8ExistedDuringSubmit = false;

      final ctx = makeContext(
        commands: commands,
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          if (argv[0] == 'xcrun' && argv[1] == 'notarytool') {
            final keyIdx = argv.indexOf('--key');
            p8PathDuringSubmit = argv[keyIdx + 1];
            p8ExistedDuringSubmit = File(p8PathDuringSubmit!).existsSync();
            return (
              exitCode: 0,
              stdout: jsonEncode({
                'id': 'sub-1111-2222',
                'status': 'Accepted',
                'message': 'Processing complete',
              }),
              stderr: '',
            );
          }
          return (exitCode: 0, stdout: 'accepted', stderr: '');
        },
      );

      final code = await appleNotarize(
        dmg.path,
        const NotarizationOptions(
          ascApiKey: apiKey,
          assess: true,
          timeout: Duration(minutes: 15),
        ),
        host: ShipHost.fake(isMacOS: true),
      )(ctx);

      expect(code, ExitCode.success);
      expect(p8ExistedDuringSubmit, isTrue);
      expect(File(p8PathDuringSubmit!).existsSync(), isFalse);
      expect(p.basename(p8PathDuringSubmit!), 'AuthKey_KEY1234567.p8');

      final submitCmd = commands.singleWhere(
        (c) => c.argv.length >= 3 && c.argv[1] == 'notarytool',
      );
      expect(submitCmd.timeout, const Duration(minutes: 20));
      expect(
        submitCmd.argv,
        containsAllInOrder([
          'xcrun',
          'notarytool',
          'submit',
          dmg.path,
          '--key',
          p8PathDuringSubmit,
          '--key-id',
          'KEY1234567',
          '--issuer',
          'issuer-uuid-abc',
          '--wait',
          '--timeout',
          '900s',
          '--output-format',
          'json',
        ]),
      );

      expect(
        commands.any(
          (c) =>
              c.argv.length == 4 &&
              c.argv[0] == 'xcrun' &&
              c.argv[1] == 'stapler' &&
              c.argv[2] == 'staple' &&
              c.argv[3] == dmg.path,
        ),
        isTrue,
      );
      expect(
        commands.any(
          (c) =>
              c.argv.length == 4 &&
              c.argv[0] == 'xcrun' &&
              c.argv[1] == 'stapler' &&
              c.argv[2] == 'validate' &&
              c.argv[3] == dmg.path,
        ),
        isTrue,
      );
      expect(
        commands.any(
          (c) =>
              c.argv.first == 'spctl' &&
              c.argv.contains('--assess') &&
              c.argv.contains('open'),
        ),
        isTrue,
      );
    });

    test('Invalid status fetches notarytool log diagnostic and returns '
        'ExitCode.taskFailed without stapling', () async {
      final dmg = File(p.join(tempRoot.path, 'MyApp.dmg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final logs = <String>[];
      final commands = <_RecordedCmd>[];

      final ctx = makeContext(
        logs: logs,
        commands: commands,
        onCapture: (argv, {workingDirectory, timeout, stdin}) async {
          if (argv[0] == 'xcrun' &&
              argv[1] == 'notarytool' &&
              argv[2] == 'submit') {
            return (
              exitCode: 0,
              stdout: jsonEncode({
                'id': 'bad-sub-999',
                'status': 'Invalid',
                'message': 'Processing complete',
              }),
              stderr: '',
            );
          }
          if (argv[0] == 'xcrun' &&
              argv[1] == 'notarytool' &&
              argv[2] == 'log') {
            return (
              exitCode: 0,
              // Shape per Apple "Customizing the notarization workflow":
              // `notarytool log` prints archiveFilename, issues[] (message,
              // path, severity), jobId, logFormatVersion, status,
              // statusSummary, ticketContents, uploadDate.
              stdout: jsonEncode({
                'archiveFilename': 'MyApp.dmg',
                'issues': [
                  {
                    'severity': 'error',
                    'path': 'MyApp.dmg/MyApp.app/Contents/MacOS/MyApp',
                    'message': 'The executable does not have hardened runtime.',
                  },
                ],
                'jobId': 'BAD-SUB-999',
                'logFormatVersion': 1,
                'status': 'Invalid',
                'statusSummary': 'Archive contains critical validation errors',
                'ticketContents': null,
                'uploadDate': '2021-04-19T16:56:17Z',
              }),
              stderr: '',
            );
          }
          return (exitCode: 0, stdout: '', stderr: '');
        },
      );

      final code = await shipVerb(
        'build',
        (c) => notarizeMacos(
          c,
          dmg.path,
          const NotarizationOptions(keychainProfile: 'AC_NOTARY_PROFILE'),
          host: ShipHost.fake(isMacOS: true),
        ),
      )(ctx);

      expect(code, ExitCode.taskFailed);
      expect(
        commands.any(
          (c) =>
              c.argv.length >= 4 &&
              c.argv[0] == 'xcrun' &&
              c.argv[1] == 'notarytool' &&
              c.argv[2] == 'log' &&
              c.argv[3] == 'bad-sub-999',
        ),
        isTrue,
      );
      expect(commands.where((c) => c.argv.contains('stapler')), isEmpty);
      expect(
        logs.join('\n'),
        contains('Archive contains critical validation errors'),
      );
      expect(
        logs.join('\n'),
        contains('The executable does not have hardened runtime.'),
      );
    });

    test('refuses pre-flight stapling or assessing a .zip without '
        'stapleTargetPath', () async {
      final zip = File(p.join(tempRoot.path, 'MyApp.zip'))
        ..writeAsBytesSync(const [1, 2, 3]);
      final appDir = Directory(p.join(tempRoot.path, 'MyApp.app'))
        ..createSync();

      // Default staple: true on .zip -> ExitCode.invalidFile before notarytool.
      final refusedCmds = <_RecordedCmd>[];
      expect(
        await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            zip.path,
            const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(makeContext(commands: refusedCmds)),
        ExitCode.invalidFile,
      );
      expect(refusedCmds, isEmpty);

      // staple: false, assess: true on .zip -> also refused pre-flight.
      expect(
        await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            zip.path,
            const NotarizationOptions(
              keychainProfile: 'AC_NOTARY',
              staple: false,
              assess: true,
            ),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(makeContext(commands: refusedCmds)),
        ExitCode.invalidFile,
      );
      expect(refusedCmds, isEmpty);

      // stapleTargetPath pointing to .app succeeds and staples .app.
      final appStapleCmds = <_RecordedCmd>[];
      expect(
        await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            zip.path,
            const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
            stapleTargetPath: appDir.path,
            host: ShipHost.fake(isMacOS: true),
          ),
        )(
          makeContext(
            commands: appStapleCmds,
            onCapture: (argv, {workingDirectory, timeout, stdin}) async => (
              exitCode: 0,
              stdout: jsonEncode({'id': 'zip-1', 'status': 'Accepted'}),
              stderr: '',
            ),
          ),
        ),
        ExitCode.success,
      );
      expect(
        appStapleCmds.any(
          (c) =>
              c.argv.length == 4 &&
              c.argv[1] == 'stapler' &&
              c.argv[2] == 'staple' &&
              c.argv[3] == appDir.path,
        ),
        isTrue,
      );

      // staple: false, assess: false on .zip succeeds without stapling.
      expect(
        await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            zip.path,
            const NotarizationOptions(
              keychainProfile: 'AC_NOTARY',
              staple: false,
            ),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(
          makeContext(
            onCapture: (argv, {workingDirectory, timeout, stdin}) async => (
              exitCode: 0,
              stdout: jsonEncode({'id': 'zip-2', 'status': 'Accepted'}),
              stderr: '',
            ),
          ),
        ),
        ExitCode.success,
      );
    });

    test('retries xcrun stapler staple on exit 65 and succeeds once ticket '
        'propagates', () async {
      final dmg = File(p.join(tempRoot.path, 'Retry.dmg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      var stapleAttempts = 0;
      final sleeps = <Duration>[];

      final ctx = makeContext(
        onCapture: (argv, {workingDirectory, timeout, stdin}) async => (
          exitCode: 0,
          stdout: jsonEncode({'id': 'acc-retry', 'status': 'Accepted'}),
          stderr: '',
        ),
        onRun: (argv, {workingDirectory}) async {
          if (argv[0] == 'xcrun' &&
              argv[1] == 'stapler' &&
              argv[2] == 'staple') {
            stapleAttempts++;
            return stapleAttempts < 3 ? 65 : ExitCode.success;
          }
          return ExitCode.success;
        },
      );

      final code = await shipVerb(
        'build',
        (c) => notarizeMacos(
          c,
          dmg.path,
          const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
          sleep: (delay) async => sleeps.add(delay),
          host: ShipHost.fake(isMacOS: true),
        ),
      )(ctx);
      expect(code, ExitCode.success);
      expect(stapleAttempts, 3);
      expect(sleeps, hasLength(2));
    });

    test(
      'returns ExitCode.continuationFailed (4) when Accepted and stapler '
      'exhausts exit-65 retries, spctl fails, or post-Accepted step throws',
      () async {
        final dmg = File(p.join(tempRoot.path, 'MyApp.dmg'))
          ..writeAsBytesSync(const [1, 2, 3]);
        var stapleCalls = 0;
        final ctx = makeContext(
          onCapture: (argv, {workingDirectory, timeout, stdin}) async => (
            exitCode: 0,
            stdout: jsonEncode({'id': 'acc-123', 'status': 'Accepted'}),
            stderr: '',
          ),
          onRun: (argv, {workingDirectory}) async {
            if (argv[0] == 'xcrun' && argv[1] == 'stapler') {
              stapleCalls++;
              return 65; // stapler ticket never propagates
            }
            return ExitCode.success;
          },
        );

        final code = await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            dmg.path,
            const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
            sleep: (_) async {},
            host: ShipHost.fake(isMacOS: true),
          ),
        )(ctx);
        expect(code, ExitCode.continuationFailed);
        expect(stapleCalls, 4);

        // Also verify spctl --assess failure after Accepted + staple returns 4.
        final assessFailCtx = makeContext(
          onCapture: (argv, {workingDirectory, timeout, stdin}) async {
            if (argv.first == 'xcrun') {
              return (
                exitCode: 0,
                stdout: jsonEncode({'id': 'acc-456', 'status': 'Accepted'}),
                stderr: '',
              );
            }
            if (argv.first == 'spctl') {
              return (exitCode: 3, stdout: '', stderr: 'rejected');
            }
            return (exitCode: 0, stdout: '', stderr: '');
          },
        );
        expect(
          await shipVerb(
            'build',
            (c) => notarizeMacos(
              c,
              dmg.path,
              const NotarizationOptions(
                keychainProfile: 'AC_NOTARY',
                assess: true,
              ),
              sleep: (_) async {},
              host: ShipHost.fake(isMacOS: true),
            ),
          )(assessFailCtx),
          ExitCode.continuationFailed,
        );

        // Thrown exception (e.g. RunFailure when spctl is missing) inside the
        // post-Accepted block MUST also return ExitCode.continuationFailed (4).
        final spctlThrowsCtx = makeContext(
          onCapture: (argv, {workingDirectory, timeout, stdin}) async {
            if (argv.first == 'xcrun') {
              return (
                exitCode: 0,
                stdout: jsonEncode({'id': 'acc-789', 'status': 'Accepted'}),
                stderr: '',
              );
            }
            throw StateError('spctl binary not found (RunFailure simulation)');
          },
        );
        expect(
          await shipVerb(
            'build',
            (c) => notarizeMacos(
              c,
              dmg.path,
              const NotarizationOptions(
                keychainProfile: 'AC_NOTARY',
                staple: false,
                assess: true,
              ),
              host: ShipHost.fake(isMacOS: true),
            ),
          )(spctlThrowsCtx),
          ExitCode.continuationFailed,
        );
      },
    );

    test('rounds positive sub-second timeout up to at least 1s', () async {
      final dmg = File(p.join(tempRoot.path, 'SubSec.dmg'))
        ..writeAsBytesSync(const [1, 2, 3]);
      for (final timeout in const [
        Duration(microseconds: 1),
        Duration(milliseconds: 500),
      ]) {
        final commands = <_RecordedCmd>[];
        final ctx = makeContext(
          commands: commands,
          onCapture: (argv, {workingDirectory, timeout, stdin}) async => (
            exitCode: 0,
            stdout: jsonEncode({'id': 'sub-fast', 'status': 'Accepted'}),
            stderr: '',
          ),
        );
        expect(
          await shipVerb(
            'build',
            (c) => notarizeMacos(
              c,
              dmg.path,
              NotarizationOptions(
                keychainProfile: 'AC_NOTARY',
                staple: false,
                timeout: timeout,
              ),
              host: ShipHost.fake(isMacOS: true),
            ),
          )(ctx),
          ExitCode.success,
        );
        final submitCmd = commands.singleWhere(
          (c) => c.argv.length >= 3 && c.argv[1] == 'notarytool',
        );
        expect(submitCmd.argv, containsAllInOrder(['--timeout', '1s']));
      }
    });

    test('refuses a .app directory before invoking notarytool', () async {
      final app = Directory(p.join(tempRoot.path, 'MyApp.app'))..createSync();
      final commands = <_RecordedCmd>[];
      final ctx = makeContext(commands: commands);
      expect(
        await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            app.path,
            const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(ctx),
        ExitCode.invalidFile,
      );
      expect(commands, isEmpty);
    });

    test('refuses off macOS and preserves ExitCode.missingTool', () async {
      final dmg = File(p.join(tempRoot.path, 'MyApp.dmg'))
        ..writeAsBytesSync(const [1]);
      expect(
        await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            dmg.path,
            const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
            host: ShipHost.fake(isLinux: true),
          ),
        )(makeContext()),
        ExitCode.invalidFile,
      );

      final missingCtx = makeContext(
        onCapture: (argv, {workingDirectory, timeout, stdin}) async =>
            (exitCode: ExitCode.missingTool, stdout: '', stderr: ''),
      );
      expect(
        await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            dmg.path,
            const NotarizationOptions(keychainProfile: 'AC_NOTARY'),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(missingCtx),
        ExitCode.missingTool,
      );
    });
  });

  group('verifyAppleArtifact', () {
    test(
      'verifies valid .ipa with XML Info.plist and embedded.mobileprovision',
      () async {
        final ipa = File(p.join(tempRoot.path, 'app.ipa'));
        _writeFakeIpa(
          ipa,
          infoPlistBytes: Uint8List.fromList(
            utf8.encode(
              _infoPlistXml(shortVersion: '2.1.0', bundleVersion: '55'),
            ),
          ),
        );

        final result = await verifyAppleArtifact(
          makeContext(),
          ipa.path,
          expectedBundleId: 'com.example.app',
          expectedVersion: const AppVersion(
            versionName: '2.1.0',
            buildNumber: 55,
          ),
          host: ShipHost.fake(isLinux: true),
        );

        expect(result.appBundleName, 'Runner.app');
        expect(result.bundleId, 'com.example.app');
        expect(result.shortVersion, '2.1.0');
        expect(result.bundleVersion, '55');
        expect(result.hasEmbeddedProvisioningProfile, isTrue);
        expect(result.codesignVerified, isFalse);
      },
    );

    test('reports ITSAppUsesNonExemptEncryption from the .ipa Info.plist, '
        'null when absent', () async {
      Future<bool?> read(String extra) async {
        final ipa = File(p.join(tempRoot.path, 'enc-${extra.length}.ipa'));
        _writeFakeIpa(
          ipa,
          infoPlistBytes: Uint8List.fromList(
            utf8.encode(
              _infoPlistXml(
                shortVersion: '1.0.0',
                bundleVersion: '1',
              ).replaceFirst('</dict>', '$extra</dict>'),
            ),
          ),
        );
        final result = await verifyAppleArtifact(
          makeContext(),
          ipa.path,
          host: ShipHost.fake(isLinux: true),
        );
        return result.usesNonExemptEncryption;
      }

      expect(await read(''), isNull);
      expect(
        await read('<key>ITSAppUsesNonExemptEncryption</key><false/>'),
        isFalse,
      );
      expect(
        await read('<key>ITSAppUsesNonExemptEncryption</key><true/>'),
        isTrue,
      );
    });

    test('parses binary bplist00 Info.plist in .ipa and strictly enforces '
        'expected bundleId/version', () async {
      final ipa = File(p.join(tempRoot.path, 'binary.ipa'));
      _writeFakeIpa(
        ipa,
        infoPlistBytes: _buildBinaryPlistDict(const {
          'CFBundleIdentifier': 'com.example.app',
          'CFBundleShortVersionString': '3.4.5',
          'CFBundleVersion': '120',
        }),
      );
      final result = await verifyAppleArtifact(
        makeContext(),
        ipa.path,
        expectedBundleId: 'com.example.app',
        expectedVersion: const AppVersion(
          versionName: '3.4.5',
          buildNumber: 120,
        ),
        host: ShipHost.fake(isLinux: true),
      );
      expect(result.hasEmbeddedProvisioningProfile, isTrue);
      expect(result.bundleId, 'com.example.app');
      expect(result.shortVersion, '3.4.5');
      expect(result.bundleVersion, '120');

      // Mismatched expected bundle ID on binary bplist00 fails with
      // invalidFile.
      await expectLater(
        verifyAppleArtifact(
          makeContext(),
          ipa.path,
          expectedBundleId: 'com.wrong.app',
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Missing CFBundleIdentifier / version keys fail strictly when expected.
      final sparseIpa = File(p.join(tempRoot.path, 'sparse.ipa'));
      _writeFakeIpa(
        sparseIpa,
        infoPlistBytes: _buildBinaryPlistDict(const {
          'CFBundleName': 'SparseApp',
        }),
      );
      await expectLater(
        verifyAppleArtifact(
          makeContext(),
          sparseIpa.path,
          expectedBundleId: 'com.example.app',
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
      await expectLater(
        verifyAppleArtifact(
          makeContext(),
          sparseIpa.path,
          expectedVersion: const AppVersion(
            versionName: '1.0.0',
            buildNumber: 1,
          ),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
    });

    test('rejects missing Info.plist, missing embedded.mobileprovision, and '
        'mismatched bundleId/version', () async {
      final missingProfile = File(p.join(tempRoot.path, 'no_profile.ipa'));
      _writeFakeIpa(missingProfile, includeProfile: false);
      await expectLater(
        verifyAppleArtifact(makeContext(), missingProfile.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      final missingInfo = File(p.join(tempRoot.path, 'no_info.ipa'));
      _writeFakeIpa(missingInfo, includeInfoPlist: false);
      await expectLater(
        verifyAppleArtifact(makeContext(), missingInfo.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      final wrongBundle = File(p.join(tempRoot.path, 'wrong_bundle.ipa'));
      _writeFakeIpa(wrongBundle);
      await expectLater(
        verifyAppleArtifact(
          makeContext(),
          wrongBundle.path,
          expectedBundleId: 'com.other.app',
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
      await expectLater(
        verifyAppleArtifact(
          makeContext(),
          wrongBundle.path,
          expectedVersion: const AppVersion(
            versionName: '9.9.9',
            buildNumber: 42,
          ),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
    });

    test(
      'checkCodesign invokes pkgutil for .pkg, codesign --deep for '
      '.app/.ipa/.zip, and codesign (without --deep) for .dmg on macOS',
      () async {
        final pkg = File(p.join(tempRoot.path, 'app.pkg'))
          ..writeAsBytesSync(const [1, 2, 3]);
        final commands = <_RecordedCmd>[];
        final res = await verifyAppleArtifact(
          makeContext(commands: commands),
          pkg.path,
          checkCodesign: true,
          host: ShipHost.fake(isMacOS: true),
        );
        expect(res.codesignVerified, isTrue);
        expect(commands.single.argv, [
          'pkgutil',
          '--check-signature',
          pkg.path,
        ]);

        // .ipa extracts via ditto -x -k then runs codesign --verify --deep
        // --strict
        final ipa = File(p.join(tempRoot.path, 'signed.ipa'));
        _writeFakeIpa(ipa);
        final ipaCmds = <_RecordedCmd>[];
        final ipaRes = await verifyAppleArtifact(
          makeContext(commands: ipaCmds),
          ipa.path,
          checkCodesign: true,
          host: ShipHost.fake(isMacOS: true),
        );
        expect(ipaRes.codesignVerified, isTrue);
        expect(ipaCmds, hasLength(2));
        expect(ipaCmds[0].argv.take(4), ['ditto', '-x', '-k', ipa.path]);
        expect(ipaCmds[1].argv.take(5), [
          'codesign',
          '--verify',
          '--deep',
          '--strict',
          '--verbose=2',
        ]);
        expect(ipaCmds[1].argv.last, endsWith(p.join('Payload', 'Runner.app')));

        // .app runs codesign --verify --deep --strict --verbose=2
        final appBundle = Directory(p.join(tempRoot.path, 'Signed.app'));
        File(p.join(appBundle.path, 'Contents', 'Info.plist'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(_infoPlistXml());
        final appCmds = <_RecordedCmd>[];
        final appRes = await verifyAppleArtifact(
          makeContext(commands: appCmds),
          appBundle.path,
          checkCodesign: true,
          host: ShipHost.fake(isMacOS: true),
        );
        expect(appRes.codesignVerified, isTrue);
        expect(appCmds.single.argv, [
          'codesign',
          '--verify',
          '--deep',
          '--strict',
          '--verbose=2',
          appBundle.path,
        ]);

        // .zip extracts via ditto -x -k and verifies contained .app with --deep
        final zipFile = File(p.join(tempRoot.path, 'MyApp.zip'));
        writeZipFile(zipFile, [
          ZipEntry(
            name: 'MyApp.app/Contents/Info.plist',
            bytes: Uint8List.fromList(utf8.encode(_infoPlistXml())),
          ),
        ]);
        final zipCmds = <_RecordedCmd>[];
        final zipRes = await verifyAppleArtifact(
          makeContext(commands: zipCmds, onCapture: _extractLikeDitto),
          zipFile.path,
          checkCodesign: true,
          host: ShipHost.fake(isMacOS: true),
        );
        expect(zipRes.codesignVerified, isTrue);
        expect(zipRes.appBundleName, 'MyApp.app');
        expect(zipCmds, hasLength(2));
        expect(zipCmds[0].argv.take(4), ['ditto', '-x', '-k', zipFile.path]);
        expect(zipCmds[1].argv.take(5), [
          'codesign',
          '--verify',
          '--deep',
          '--strict',
          '--verbose=2',
        ]);
        expect(zipCmds[1].argv.last, endsWith('MyApp.app'));

        // .dmg runs codesign --verify --strict --verbose=2 (without --deep)
        final dmg = File(p.join(tempRoot.path, 'Signed.dmg'))
          ..writeAsBytesSync(const [1, 2, 3]);
        final dmgCmds = <_RecordedCmd>[];
        final dmgRes = await verifyAppleArtifact(
          makeContext(commands: dmgCmds),
          dmg.path,
          checkCodesign: true,
          host: ShipHost.fake(isMacOS: true),
        );
        expect(dmgRes.codesignVerified, isTrue);
        expect(dmgCmds.single.argv, [
          'codesign',
          '--verify',
          '--strict',
          '--verbose=2',
          dmg.path,
        ]);
      },
    );

    test('wraps corrupt Info.plist CRC mismatch and invalid expectedVersion '
        'as ShipException(ExitCode.invalidFile)', () async {
      // Build an uncompressed IPA and corrupt a byte in Info.plist so
      // ZipReader.fromFile succeeds while reader.readEntry fails CRC-32.
      final corruptIpa = File(p.join(tempRoot.path, 'corrupt_crc.ipa'));
      final rawBytes = Uint8List.fromList(
        writeZipBytes([
          ZipEntry(
            name: 'Payload/Runner.app/Info.plist',
            bytes: Uint8List.fromList(utf8.encode(_infoPlistXml())),
            compressionMethod: ZipCompressionMethod.store,
          ),
          ZipEntry(
            name: 'Payload/Runner.app/embedded.mobileprovision',
            bytes: Uint8List.fromList(utf8.encode('FAKE-PROFILE')),
            compressionMethod: ZipCompressionMethod.store,
          ),
        ]),
      );
      final marker = utf8.encode('com.example.app');
      var offset = -1;
      for (var i = 0; i <= rawBytes.length - marker.length; i++) {
        var matched = true;
        for (var j = 0; j < marker.length; j++) {
          if (rawBytes[i + j] != marker[j]) {
            matched = false;
            break;
          }
        }
        if (matched) {
          offset = i;
          break;
        }
      }
      expect(offset, greaterThanOrEqualTo(0));
      rawBytes[offset] ^= 0xff;
      corruptIpa.writeAsBytesSync(rawBytes, flush: true);

      await expectLater(
        verifyAppleArtifact(makeContext(), corruptIpa.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      // Invalid expectedVersion (buildNumber == 0 or non-semver versionName)
      final validIpa = File(p.join(tempRoot.path, 'valid_for_ver.ipa'));
      _writeFakeIpa(validIpa);
      for (final badVersion in const [
        AppVersion(versionName: '1.2.3', buildNumber: 0),
        AppVersion(versionName: 'not-a-semver', buildNumber: 1),
      ]) {
        await expectLater(
          verifyAppleArtifact(
            makeContext(),
            validIpa.path,
            expectedVersion: badVersion,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
      }
    });
  });

  group('verifyAppleArtifact, format by format', () {
    final plist = Uint8List.fromList(utf8.encode(_infoPlistXml()));
    final encrypting = Uint8List.fromList(
      utf8.encode(
        _infoPlistXml().replaceFirst(
          '</dict>',
          '<key>ITSAppUsesNonExemptEncryption</key><true/></dict>',
        ),
      ),
    );
    final notAPlist = Uint8List.fromList(utf8.encode('not a plist'));

    String write(String name, List<int> bytes) {
      File(p.join(tempRoot.path, name)).writeAsBytesSync(bytes);
      return name;
    }

    String zipOf(String name, Map<String, Uint8List> entries) => write(
      name,
      writeZipBytes([
        for (final MapEntry(:key, :value) in entries.entries)
          ZipEntry(
            name: key,
            bytes: value,
            compressionMethod: ZipCompressionMethod.store,
          ),
      ]),
    );

    /// Flips a byte of the stored [content], so that entry fails its CRC-32.
    void corrupt(String name, String content) {
      final file = File(p.join(tempRoot.path, name));
      final bytes = file.readAsBytesSync();
      bytes[latin1.decode(bytes).indexOf(content)] ^= 0xff;
      file.writeAsBytesSync(bytes);
    }

    String appOf(String name, Map<String, Uint8List> files) {
      Directory(p.join(tempRoot.path, name)).createSync();
      for (final MapEntry(:key, :value) in files.entries) {
        File(p.join(tempRoot.path, name, key))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(value);
      }
      return name;
    }

    Future<void> refuses(
      String artifact,
      Object message, {
      String? expectedBundleId,
      AppVersion? expectedVersion,
    }) => expectLater(
      verifyAppleArtifact(
        makeContext(),
        artifact,
        expectedBundleId: expectedBundleId,
        expectedVersion: expectedVersion,
      ),
      throwsA(
        isA<ShipException>()
            .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
            .having((e) => e.message, 'message', message),
      ),
    );

    test('a file that is missing its content', () async {
      await refuses(
        write('a.ipa', const []),
        'IPA artifact `a.ipa` is missing or empty',
      );
      await refuses(
        write('a.zip', const []),
        'ZIP artifact `a.zip` is missing or empty',
      );
      for (final name in ['a.pkg', 'a.dmg']) {
        await refuses(
          write(name, const []),
          'Apple artifact `$name` is missing or empty',
        );
      }
      appOf('dir.ipa', const {});
      await refuses('dir.ipa', 'IPA artifact `dir.ipa` is missing or empty');
      await refuses(
        write('file.app', const [1]),
        'app bundle `file.app` does not exist',
      );
    });

    test('a file that is no archive, or cannot be read', () async {
      for (final (name, kind) in [('a.ipa', 'IPA'), ('a.zip', 'ZIP')]) {
        await refuses(
          write(name, const [1, 2, 3]),
          startsWith('invalid $kind archive `$name`: '),
        );
      }
    });

    test('a file the user may not read', () async {
      for (final (name, kind) in [('b.ipa', 'IPA'), ('b.zip', 'ZIP')]) {
        write(name, const [1, 2, 3]);
        Process.runSync('chmod', ['000', p.join(tempRoot.path, name)]);
        await refuses(name, startsWith('cannot read $kind archive `$name`: '));
      }
    }, testOn: '!windows');

    test('where each format keeps its Info.plist', () async {
      await refuses(
        zipOf('none.ipa', {'Payload/readme': plist}),
        'IPA archive `none.ipa` is missing Payload/*.app/Info.plist',
      );
      await refuses(
        zipOf('two.ipa', {
          'Payload/A.app/Info.plist': plist,
          'Payload/B.app/Info.plist': plist,
        }),
        'IPA archive `two.ipa` contains multiple `.app` bundles '
        '(A.app, B.app)',
      );
      await refuses(
        zipOf('none.zip', {'__MACOSX/A.app/Contents/Info.plist': plist}),
        'ZIP archive `none.zip` is missing *.app/Info.plist',
        expectedBundleId: 'com.example.app',
      );
      await refuses(
        zipOf('two.zip', {
          'x/A.app/Contents/Info.plist': plist,
          'y/B.app/Info.plist': plist,
        }),
        'ZIP archive `two.zip` contains multiple `.app` bundles '
        '(A.app, B.app)',
        expectedBundleId: 'com.example.app',
      );
      appOf('None.app', const {});
      await refuses('None.app', 'app bundle `None.app` is missing Info.plist');

      appOf('Both.app', {
        'Contents/Info.plist': plist,
        'Info.plist': notAPlist,
      });
      appOf('Flat.app', {'Info.plist': plist});
      for (final name in ['Both.app', 'Flat.app']) {
        final result = await verifyAppleArtifact(makeContext(), name);
        expect(result.appBundleName, name);
        expect(result.bundleId, 'com.example.app');
      }
    });

    test('the .ipa profile is asked for and read before the Info.plist is '
        'parsed', () async {
      await refuses(
        zipOf('bare.ipa', {'Payload/A.app/Info.plist': notAPlist}),
        'IPA archive `bare.ipa` is missing '
        'Payload/A.app/embedded.mobileprovision',
      );
      for (final (name, content) in [
        ('profile.ipa', 'FAKE-PROFILE'),
        ('plist.ipa', 'com.example.app'),
      ]) {
        zipOf(name, {
          'Payload/A.app/Info.plist': plist,
          'Payload/A.app/embedded.mobileprovision': Uint8List.fromList(
            utf8.encode('FAKE-PROFILE'),
          ),
        });
        corrupt(name, content);
        await refuses(name, startsWith('invalid IPA archive `$name`: '));
      }
      zipOf('plist.zip', {'A.app/Contents/Info.plist': plist});
      corrupt('plist.zip', 'com.example.app');
      await refuses(
        'plist.zip',
        startsWith('invalid ZIP archive `plist.zip`: '),
        expectedBundleId: 'com.example.app',
      );
    });

    test('an Info.plist that does not read, in every format', () async {
      final array = Uint8List.fromList(
        utf8.encode(
          '<?xml version="1.0"?><plist version="1.0"><array/></plist>',
        ),
      );
      for (final (bytes, message) in [
        (
          notAPlist,
          (String name) => startsWith('invalid Info.plist in `$name`: '),
        ),
        (
          array,
          (String name) =>
              equals('Info.plist in `$name` must decode to a dictionary'),
        ),
      ]) {
        final tag = bytes.length;
        final ipa = zipOf('$tag.ipa', {
          'Payload/A.app/Info.plist': bytes,
          'Payload/A.app/embedded.mobileprovision': plist,
        });
        await refuses(ipa, message(ipa));
        final app = appOf('$tag.app', {'Info.plist': bytes});
        await refuses(app, message(app));
        final zip = zipOf('$tag.zip', {'A.app/Contents/Info.plist': bytes});
        await refuses(zip, message(zip), expectedBundleId: 'com.example.app');
      }
    });

    test('the identifier is compared first, then the version, then the build, '
        'in every format', () async {
      const other = AppVersion(versionName: '9.9.9', buildNumber: 7);
      final artifacts = [
        zipOf('v.ipa', {
          'Payload/A.app/Info.plist': plist,
          'Payload/A.app/embedded.mobileprovision': plist,
        }),
        appOf('V.app', {'Info.plist': plist}),
        zipOf('v.zip', {'A.app/Contents/Info.plist': plist}),
      ];
      for (final name in artifacts) {
        await refuses(
          name,
          'artifact `$name` has CFBundleIdentifier `com.example.app`, '
          'expected `com.other`',
          expectedBundleId: 'com.other',
          expectedVersion: other,
        );
        await refuses(
          name,
          'artifact `$name` has CFBundleShortVersionString `1.2.3`, '
          'expected `9.9.9`',
          expectedVersion: other,
        );
        await refuses(
          name,
          'artifact `$name` has CFBundleVersion `42`, expected `7`',
          expectedVersion: const AppVersion(
            versionName: '1.2.3',
            buildNumber: 7,
          ),
        );
      }
    });

    test('only the .ipa reports the encryption key and an embedded profile; a '
        '.zip with nothing expected is not read', () async {
      final ipa = await verifyAppleArtifact(
        makeContext(),
        zipOf('e.ipa', {
          'Payload/A.app/Info.plist': encrypting,
          'Payload/A.app/embedded.mobileprovision': plist,
        }),
      );
      expect(ipa.usesNonExemptEncryption, isTrue);
      expect(ipa.hasEmbeddedProvisioningProfile, isTrue);

      final app = await verifyAppleArtifact(
        makeContext(),
        appOf('E.app', {'Info.plist': encrypting}),
      );
      final zip = await verifyAppleArtifact(
        makeContext(),
        zipOf('e.zip', {'A.app/Contents/Info.plist': encrypting}),
        expectedBundleId: 'com.example.app',
      );
      for (final result in [app, zip]) {
        expect(result.bundleId, 'com.example.app');
        expect(result.usesNonExemptEncryption, isNull);
        expect(result.hasEmbeddedProvisioningProfile, isFalse);
      }
      expect(zip.appBundleName, 'A.app');

      final unread = await verifyAppleArtifact(
        makeContext(),
        zipOf('u.zip', {'A.app/Contents/Info.plist': notAPlist}),
      );
      expect(unread.appBundleName, isNull);
      expect(unread.bundleId, isNull);
    });
  });

  group('audit regressions', () {
    test('buildIosIpa rejects path-traversal and flag-like flavor, scheme, '
        'and workspace', () async {
      for (final bad in ['../evil', '-scheme', 'a/b']) {
        expect(
          await shipVerb(
            'build',
            (c) => buildIosIpa(
              c,
              AppleApp(
                bundleId: 'com.example.app',
                teamId: 'TEAM123456',
                platform: ApplePlatform.ios,
                projectDir: tempRoot.path,
                flavor: bad,
              ),
              host: ShipHost.fake(isMacOS: true),
            ),
          )(makeContext()),
          ExitCode.invalidFile,
        );
      }
      expect(
        await shipVerb(
          'build',
          (c) => buildIosIpa(
            c,
            AppleApp(
              bundleId: 'com.example.app',
              teamId: 'TEAM123456',
              platform: ApplePlatform.ios,
              projectDir: tempRoot.path,
              scheme: '../escape',
            ),
            buildMethod: const XcodebuildArchive(),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(makeContext()),
        ExitCode.invalidFile,
      );
      expect(
        await shipVerb(
          'build',
          (c) => buildIosIpa(
            c,
            AppleApp(
              bundleId: 'com.example.app',
              teamId: 'TEAM123456',
              platform: ApplePlatform.ios,
              projectDir: tempRoot.path,
              workspace: '-workspace.xcworkspace',
            ),
            buildMethod: const XcodebuildArchive(),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(makeContext()),
        ExitCode.invalidFile,
      );
    });

    group('XcodebuildArchive configures the project before archiving', () {
      const app = AppleApp(
        bundleId: 'com.example.app',
        teamId: 'TEAM123456',
        platform: ApplePlatform.ios,
        flavor: 'prod',
      );

      test('hands flutter every option the archive is built from', () async {
        final commands = <_RecordedCmd>[];
        final code = await shipVerb(
          'build',
          (c) => buildIosIpa(
            c,
            app,
            buildMethod: const XcodebuildArchive(extraArgs: ['FOO=bar']),
            version: const AppVersion(versionName: '2.0.0', buildNumber: 9),
            host: ShipHost.fake(isMacOS: true),
            options: const FlutterBuildOptions(
              obfuscate: true,
              splitDebugInfo: 'build/symbols',
              dartDefines: {'API': 'live'},
              dartDefineFromFile: ['defines.json'],
              extraArgs: ['--no-pub'],
            ),
          ),
        )(makeContext(commands: commands));
        expect(code, ExitCode.success);
        expect(commands.map((c) => c.argv.first), [
          'flutter',
          'xcodebuild',
          'xcodebuild',
        ]);
        expect(commands.first.argv, [
          'flutter',
          'build',
          'ios',
          '--config-only',
          '--release',
          '--no-codesign',
          '--build-name=2.0.0',
          '--build-number=9',
          '--flavor',
          'prod',
          '--obfuscate',
          '--split-debug-info=build/symbols',
          '--dart-define=API=live',
          '--dart-define-from-file=defines.json',
          '--no-pub',
        ]);
        expect(commands.first.workingDirectory, commands[1].workingDirectory);
        expect(commands[1].argv, contains('FOO=bar'));
        expect(commands[1].argv, isNot(contains('--no-pub')));
      });

      test('configures for the mode the Xcode configuration names', () async {
        for (final (configuration, mode) in [
          ('Release-prod', '--release'),
          ('Profile-prod', '--profile'),
          ('Debug-prod', '--debug'),
        ]) {
          final commands = <_RecordedCmd>[];
          await shipVerb(
            'build',
            (c) => buildIosIpa(
              c,
              app,
              buildMethod: XcodebuildArchive(configuration: configuration),
              host: ShipHost.fake(isMacOS: true),
            ),
          )(makeContext(commands: commands));
          expect(commands.first.argv, contains(mode), reason: configuration);
        }
      });

      test('archives nothing when flutter cannot configure', () async {
        final commands = <_RecordedCmd>[];
        final code =
            await shipVerb(
              'build',
              (c) => buildIosIpa(
                c,
                app,
                buildMethod: const XcodebuildArchive(),
                host: ShipHost.fake(isMacOS: true),
              ),
            )(
              makeContext(
                commands: commands,
                onRun: (argv, {workingDirectory}) async => 65,
              ),
            );
        expect(code, ExitCode.taskFailed);
        expect(commands.map((c) => c.argv.first), ['flutter']);
      });
    });

    group('the App Store Connect key in a signed iOS build', () {
      const signing = AppleSigningConfig(
        certificateP12: InlineSecret('p12'),
        certificatePassword: InlineSecret('secret-pw'),
        provisioningProfiles: [InlineSecret('profile')],
      );

      Future<Captured> security(
        List<String> argv, {
        String? workingDirectory,
        Duration? timeout,
        String? stdin,
      }) async => (
        exitCode: 0,
        stdout: argv.contains('cms') ? _profilePlistXml() : '',
        stderr: '',
      );

      Future<int> build(VerbContext context, {bool automatic = false}) =>
          shipVerb(
            'build',
            (c) => buildIosIpa(
              c,
              const AppleApp(
                bundleId: 'com.example.app',
                teamId: 'TEAM123456',
                platform: ApplePlatform.ios,
                ascApiKey: AscApiKey.env(),
                signing: signing,
              ),
              buildMethod: automatic
                  ? const XcodebuildArchive()
                  : const FlutterIpaBuild(),
              export: IosExportOptions(
                signingStyle: automatic ? AppleSigningStyle.automatic : null,
              ),
              host: ShipHost.fake(isMacOS: true),
              homeDirectory: fakeHome,
              now: () => DateTime.utc(2026, 12, 2),
            ),
          )(context);

      test('is not asked for when nothing uses it', () async {
        final logs = <String>[];
        final code = await build(
          makeContext(logs: logs, onCapture: security),
        );
        expect(code, ExitCode.success, reason: logs.join('\n'));
      });

      test('reaches xcodebuild when the signing is automatic', () async {
        final commands = <_RecordedCmd>[];
        final code = await build(
          makeContext(
            commands: commands,
            onCapture: security,
            env: const {
              'ASC_KEY_ID': 'KEY1234567',
              'ASC_ISSUER_ID': 'issuer-uuid-1',
              'ASC_KEY_P8_BASE64':
                  'LS0tLS1CRUdJTiBQUklWQVRFIEtFWS0tLS0tClRFU1QKLS0tLS1FTkQgUF'
                  'JJVkFURSBLRVktLS0tLQ==',
            },
          ),
          automatic: true,
        );
        expect(code, ExitCode.success);
        final xcode = commands.where((c) => c.argv.first == 'xcodebuild');
        expect(xcode, hasLength(2));
        for (final command in xcode) {
          expect(
            command.argv,
            containsAllInOrder(['-authenticationKeyID', 'KEY1234567']),
          );
        }
      });
    });

    test('verifyAppleArtifact rejects multiple .app bundles in .ipa/.zip and '
        'validates .zip structure before ditto', () async {
      const plistXml =
          '<?xml version="1.0" encoding="UTF-8"?> '
          '<plist version="1.0"><dict> '
          '<key>CFBundleIdentifier</key><string>com.example.app</string>'
          '<key>CFBundleShortVersionString</key><string>1.0.0</string>'
          '<key>CFBundleVersion</key><string>1</string>'
          '</dict></plist>';
      final plistBytes = Uint8List.fromList(utf8.encode(plistXml));
      final multiIpa = File(p.join(tempRoot.path, 'multi.ipa'))
        ..writeAsBytesSync(
          writeZipBytes([
            ZipEntry(name: 'Payload/A.app/Info.plist', bytes: plistBytes),
            ZipEntry(name: 'Payload/B.app/Info.plist', bytes: plistBytes),
          ]),
        );
      await expectLater(
        verifyAppleArtifact(makeContext(), multiIpa.path),
        throwsA(
          isA<ShipException>().having(
            (e) => e.message,
            'message',
            contains('multiple `.app` bundles'),
          ),
        ),
      );

      // Nested helper .app must be ignored in favor of outer .app.
      final nestedZip = File(p.join(tempRoot.path, 'nested.zip'))
        ..writeAsBytesSync(
          writeZipBytes([
            ZipEntry(
              name: 'Outer.app/Contents/Helpers/Helper.app/Contents/Info.plist',
              bytes: Uint8List.fromList(
                utf8.encode(
                  plistXml.replaceAll('com.example.app', 'com.example.helper'),
                ),
              ),
            ),
            ZipEntry(
              name: 'Outer.app/Contents/Info.plist',
              bytes: plistBytes,
            ),
          ]),
        );
      final info = await verifyAppleArtifact(
        makeContext(),
        nestedZip.path,
        expectedBundleId: 'com.example.app',
      );
      expect(info.bundleId, 'com.example.app');

      // Corrupt .zip must fail via ZipReader even without expectedBundleId.
      final corruptZip = File(p.join(tempRoot.path, 'corrupt.zip'))
        ..writeAsBytesSync([0, 1, 2, 3, 4]);
      var dittoCalled = false;
      final ctx = makeContext(
        onCapture: (argv, {workingDirectory, timeout, stdin}) {
          if (argv.first == 'ditto') {
            dittoCalled = true;
          }
          return Future.value((exitCode: 0, stdout: '', stderr: ''));
        },
      );
      await expectLater(
        verifyAppleArtifact(
          ctx,
          corruptZip.path,
          checkCodesign: true,
          host: ShipHost.fake(isMacOS: true),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );
      expect(dittoCalled, isFalse);
    });

    test('verifyAppleArtifact rejects .ipa/.zip names that ditto would write '
        'to one file on a case-insensitive disk', () async {
      for (final (file, plist) in [
        ('clash.ipa', 'Payload/A.app/Info.plist'),
        ('clash.zip', 'A.app/Contents/Info.plist'),
      ]) {
        final bytes = writeZipBytes([
          ZipEntry(name: plist, bytes: Uint8List.fromList([1])),
          ZipEntry(name: 'res/aB', bytes: Uint8List.fromList([2])),
          ZipEntry(name: 'res/zz', bytes: Uint8List.fromList([3])),
        ]);
        final artifact = File(p.join(tempRoot.path, file))
          ..writeAsBytesSync(
            latin1.encode(latin1.decode(bytes).replaceAll('res/zz', 'res/ab')),
          );

        await expectLater(
          verifyAppleArtifact(makeContext(), artifact.path),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having(
                  (e) => e.message,
                  'message',
                  contains('differ only in letter case'),
                ),
          ),
        );
      }
    });

    test(
      'notarizeMacos returns exit 4 when interrupted right after Accepted',
      () async {
        final dmg = File(p.join(tempRoot.path, 'app.dmg'))
          ..writeAsBytesSync([1, 2, 3]);
        var interrupted = false;
        final ctx = makeContext(
          isInterrupted: () => interrupted,
          onCapture: (argv, {workingDirectory, timeout, stdin}) {
            interrupted = true;
            return Future.value((
              exitCode: ExitCode.success,
              stdout: jsonEncode({'id': 'sub-1', 'status': 'Accepted'}),
              stderr: '',
            ));
          },
        );
        final code = await shipVerb(
          'build',
          (c) => notarizeMacos(
            c,
            dmg.path,
            const NotarizationOptions(keychainProfile: 'AC_PROFILE'),
            host: ShipHost.fake(isMacOS: true),
          ),
        )(ctx);
        expect(code, ExitCode.continuationFailed);
      },
    );
  });
}

/// Stands in for `ditto -x -k <zip> <dir>`: unpacks the archive the way the
/// real tool would, so the code under test finds the `.app` on disk.
Future<Captured> _extractLikeDitto(
  List<String> argv, {
  String? workingDirectory,
  Duration? timeout,
  String? stdin,
}) async {
  if (argv.length >= 5 && argv[0] == 'ditto' && argv[1] == '-x') {
    for (final entry in ZipReader.fromFile(
      File(argv[3]),
    ).findEntries((_) => true)) {
      File(p.join(argv[4], p.joinAll(entry.name.split('/'))))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(entry.bytes);
    }
  }
  return (exitCode: ExitCode.success, stdout: '', stderr: '');
}
