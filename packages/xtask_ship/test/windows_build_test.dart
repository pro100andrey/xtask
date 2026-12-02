import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/platform.dart';
import 'package:xtask_ship/src/secret.dart';
import 'package:xtask_ship/src/version.dart';
import 'package:xtask_ship/src/windows_build.dart';
import 'package:xtask_ship/src/windows_config.dart';
import 'package:xtask_ship/src/zip.dart';

typedef _CapturedCall = ({
  List<String> argv,
  String? workingDirectory,
  Map<String, String>? env,
});

void main() {
  late Directory root;
  late Directory kitsRoot;
  late List<String> logs;

  final winHost = ShipHost.fake(isWindows: true);
  final linuxHost = ShipHost.fake(isLinux: true);
  const sampleThumbprint = 'ABCDEF0123456789ABCDEF0123456789ABCDEF01';

  const baseStoreConfig = MsixConfig(
    identityName: 'Acme.MyApp',
    publisher: 'CN=Acme & Co, O="Acme <Dev>"',
    displayName: 'My App & Friends',
    publisherDisplayName: "Acme's Studio",
    executable: 'my_app.exe',
    description: 'Fast <reliable> & secure',
    capabilities: ['runFullTrust', 'internetClient', 'documentsLibrary'],
  );

  setUp(() {
    root = Directory.systemTemp.createTempSync('xtask_ship_win_build_root_');
    kitsRoot = Directory.systemTemp.createTempSync(
      'xtask_ship_win_build_kits_',
    );
    logs = <String>[];
  });

  tearDown(() {
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
    if (kitsRoot.existsSync()) {
      kitsRoot.deleteSync(recursive: true);
    }
  });

  VerbContext makeContext({
    Map<String, String> env = const {},
    Map<String, String?> tools = const {},
    Future<int> Function(List<String> argv, String? workingDirectory)? onRun,
    Future<Captured> Function(_CapturedCall call)? onCapture,
  }) => VerbContext(
    args: const [],
    env: env,
    root: root.path,
    workingDirectory: root.path,
    log: logs.add,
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
          if (onRun != null) {
            return onRun(List<String>.from(argv), workingDirectory);
          }
          return ExitCode.success;
        },
    locateWith:
        (
          name, {
          workingDirectory,
          env,
          unsetEnv,
          includeParentEnvironment = true,
        }) => tools[name],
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
          final call = (
            argv: List<String>.from(argv),
            workingDirectory: workingDirectory,
            env: env == null ? null : Map<String, String>.from(env),
          );
          if (onCapture != null) {
            return onCapture(call);
          }
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
  );

  File writeFakeMsix(
    String relativePath,
    String manifestXml, {
    String manifestEntryName = 'AppxManifest.xml',
  }) {
    final file = File(p.join(root.path, relativePath));
    ZipWriter.writeFile(file, [
      ZipEntry(
        name: manifestEntryName,
        bytes: Uint8List.fromList(utf8.encode(manifestXml)),
      ),
      ZipEntry(
        name: 'my_app.exe',
        bytes: Uint8List.fromList([0x4d, 0x5a, 0x90, 0x00]),
      ),
    ]);
    return file;
  }

  group('generateAppxManifestXml', () {
    test('uses 4-part X.Y.Z.0 for Store and X.Y.Z.Build for sideload', () {
      const version = AppVersion(versionName: '2.4.7', buildNumber: 89);

      final storeXml = generateAppxManifestXml(baseStoreConfig, version);
      expect(storeXml, contains('Version="2.4.7.0"'));
      expect(
        storeXml,
        contains(
          'Publisher="CN=Acme &amp; Co, O=&quot;Acme &lt;Dev&gt;&quot;"',
        ),
      );
      expect(
        storeXml,
        contains('<DisplayName>My App &amp; Friends</DisplayName>'),
      );
      expect(
        storeXml,
        contains(
          '<PublisherDisplayName>Acme&apos;s Studio</PublisherDisplayName>',
        ),
      );
      expect(
        storeXml,
        contains('Description="Fast &lt;reliable&gt; &amp; secure"'),
      );
      expect(storeXml, contains('<rescap:Capability Name="runFullTrust" />'));
      expect(storeXml, contains('<Capability Name="internetClient" />'));
      expect(storeXml, contains('<uap:Capability Name="documentsLibrary" />'));

      const sideloadConfig = MsixConfig(
        identityName: 'Acme.MyApp',
        publisher: 'CN=Acme',
        displayName: 'My App',
        publisherDisplayName: 'Acme',
        executable: 'my_app.exe',
        forMicrosoftStore: false,
      );
      final sideloadXml = generateAppxManifestXml(sideloadConfig, version);
      expect(sideloadXml, contains('Version="2.4.7.89"'));
    });

    test('rejects invalid MsixConfig or out-of-range version', () {
      const badConfig = MsixConfig(
        identityName: '',
        publisher: 'CN=Acme',
        displayName: 'App',
        publisherDisplayName: 'Acme',
        executable: 'app.exe',
      );
      expect(
        () => generateAppxManifestXml(
          badConfig,
          const AppVersion(versionName: '1.0.0', buildNumber: 1),
        ),
        throwsA(
          isA<ShipException>().having(
            (e) => e.exitCode,
            'exitCode',
            ExitCode.invalidFile,
          ),
        ),
      );

      expect(
        () => generateAppxManifestXml(
          const MsixConfig(
            identityName: 'Acme.App',
            publisher: 'CN=Acme',
            displayName: 'App',
            publisherDisplayName: 'Acme',
            executable: 'app.exe',
            forMicrosoftStore: false,
          ),
          const AppVersion(versionName: '1.0.0', buildNumber: 70000),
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
  });

  group('verifyWindowsArtifact', () {
    test(
      'reads AppxManifest.xml via ZipReader, unescapes XML entities, and '
      'validates Store 4th component == 0',
      () async {
        const version = AppVersion(versionName: '1.2.3', buildNumber: 45);
        final xml = generateAppxManifestXml(baseStoreConfig, version);
        final msix = writeFakeMsix('dist/store.msix', xml);

        final ctx = makeContext();
        final info = await verifyWindowsArtifact(
          ctx,
          msix.path,
          expectedMsix: baseStoreConfig,
          expectedVersion: version,
        );
        expect(info.identityName, baseStoreConfig.identityName);
        expect(info.publisher, baseStoreConfig.publisher);
        expect(info.version, '1.2.3.0');
        expect(info.processorArchitecture, 'x64');

        // Sideload version (non-zero 4th component) MUST fail for Store config.
        final badStoreXml = xml.replaceAll(
          'Version="1.2.3.0"',
          'Version="1.2.3.45"',
        );
        final badMsix = writeFakeMsix('dist/bad_store.msix', badStoreXml);
        await expectLater(
          verifyWindowsArtifact(
            ctx,
            badMsix.path,
            expectedMsix: baseStoreConfig,
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having(
                  (e) => e.message,
                  '4th component message',
                  contains('4th version component'),
                ),
          ),
        );
      },
    );

    test(
      'supports .msixbundle and detects publisher/name mismatches',
      () async {
        const bundleConfig = MsixConfig(
          identityName: 'Acme.Bundle',
          publisher: 'CN=Acme',
          displayName: 'Bundle App',
          publisherDisplayName: 'Acme',
          executable: 'app.exe',
        );
        final xml = generateAppxManifestXml(
          bundleConfig,
          const AppVersion(versionName: '3.0.0', buildNumber: 1),
        );
        final bundle = writeFakeMsix(
          'dist/app.msixbundle',
          xml,
          manifestEntryName: 'AppxMetadata/AppxBundleManifest.xml',
        );

        final ctx = makeContext();
        final info = await verifyWindowsArtifact(
          ctx,
          bundle.path,
          expectedMsix: bundleConfig,
        );
        expect(info.identityName, 'Acme.Bundle');
        expect(info.version, '3.0.0.0');

        const wrongPublisher = MsixConfig(
          identityName: 'Acme.Bundle',
          publisher: 'CN=DifferentPublisher',
          displayName: 'Bundle App',
          publisherDisplayName: 'Acme',
          executable: 'app.exe',
        );
        await expectLater(
          verifyWindowsArtifact(
            ctx,
            bundle.path,
            expectedMsix: wrongPublisher,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );
      },
    );

    test(
      'handles buildNumber > 65535 when expectedMsix is omitted and wraps '
      'version FormatExceptions as ShipException(invalidFile)',
      () async {
        const ciStoreVersion = AppVersion(
          versionName: '1.2.3',
          buildNumber: 70000,
        );
        final xml = generateAppxManifestXml(baseStoreConfig, ciStoreVersion);
        final msix = writeFakeMsix('dist/ci_store.msix', xml);
        final ctx = makeContext();

        // With expectedMsix omitted, buildNumber > 65535 still matches 1.2.3.0.
        final info = await verifyWindowsArtifact(
          ctx,
          msix.path,
          expectedVersion: ciStoreVersion,
        );
        expect(info.version, '1.2.3.0');

        // Mismatched version with buildNumber > 65535 throws ShipException(2).
        await expectLater(
          verifyWindowsArtifact(
            ctx,
            msix.path,
            expectedVersion: const AppVersion(
              versionName: '1.2.4',
              buildNumber: 70000,
            ),
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having((e) => e.message, 'expected', contains('`1.2.4.0`')),
          ),
        );

        // Sideload expectedMsix with buildNumber > 65535 throws
        // ShipException(2) rather than uncaught FormatException.
        const sideloadConfig = MsixConfig(
          identityName: 'Acme.MyApp',
          publisher: 'CN=Acme & Co, O="Acme <Dev>"',
          displayName: 'My App',
          publisherDisplayName: 'Acme',
          executable: 'my_app.exe',
          forMicrosoftStore: false,
        );
        await expectLater(
          verifyWindowsArtifact(
            ctx,
            msix.path,
            expectedMsix: sideloadConfig,
            expectedVersion: ciStoreVersion,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );

        // Out-of-range major version with expectedMsix omitted throws
        // ShipException(2) rather than raw FormatException.
        await expectLater(
          verifyWindowsArtifact(
            ctx,
            msix.path,
            expectedVersion: const AppVersion(
              versionName: '70000.0.0',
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
      },
    );
  });

  group('buildWindowsMsix & windowsBuildMsix', () {
    test(
      'Store build skips signing even if signer provided, stages manifest, '
      'invokes MakeAppx.exe, and verifies output',
      () async {
        final bundleDir = Directory(p.join(root.path, 'prebuilt'))
          ..createSync();
        File(
          p.join(bundleDir.path, 'my_app.exe'),
        ).writeAsBytesSync([0x4d, 0x5a]);

        final calls = <_CapturedCall>[];
        final ctx = makeContext(
          tools: {
            'MakeAppx.exe': r'C:\Kits\MakeAppx.exe',
            'signtool.exe': r'C:\Kits\signtool.exe',
          },
          onCapture: (call) async {
            calls.add(call);
            if (call.argv.first == r'C:\Kits\MakeAppx.exe') {
              final dIdx = call.argv.indexOf('/d');
              final pIdx = call.argv.indexOf('/p');
              final stagingDir = Directory(call.argv[dIdx + 1]);
              final outFile = File(call.argv[pIdx + 1]);
              expect(
                File(p.join(stagingDir.path, 'AppxManifest.xml')).existsSync(),
                isTrue,
              );
              expect(
                File(p.join(stagingDir.path, 'my_app.exe')).existsSync(),
                isTrue,
              );
              ZipWriter.zipDirectory(stagingDir, outFile);
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        final outPath = p.join(root.path, 'out', 'store_app.msix');
        final verb = windowsBuildMsix(
          config: baseStoreConfig,
          outputPath: outPath,
          version: const AppVersion(versionName: '1.5.0', buildNumber: 12),
          bundleDir: bundleDir.path,
          signer: const StoreThumbprintSigner(thumbprint: sampleThumbprint),
          host: winHost,
          kitsRoot: kitsRoot,
        );

        expect(await verb(ctx), ExitCode.success);
        expect(File(outPath).existsSync(), isTrue);
        // Only MakeAppx ran — signtool sign/verify were skipped for Store!
        expect(calls, hasLength(1));
        expect(calls.single.argv[0], r'C:\Kits\MakeAppx.exe');
        expect(calls.single.argv[1], 'pack');
        expect(calls.single.argv.last, '/o');
        expect(
          logs.any((l) => l.contains('skipping Authenticode signing')),
          isTrue,
        );
      },
    );

    test(
      'Sideload build runs flutter build windows, signs .msix, and verifies '
      'signature + manifest',
      () async {
        const sideloadConfig = MsixConfig(
          identityName: 'Acme.Sideload',
          publisher: 'CN=Acme',
          displayName: 'Sideload App',
          publisherDisplayName: 'Acme',
          executable: 'my_app.exe',
          forMicrosoftStore: false,
        );
        final ran = <List<String>>[];
        final calls = <_CapturedCall>[];

        final ctx = makeContext(
          tools: {
            'flutter': r'C:\flutter\bin\flutter.bat',
            'MakeAppx.exe': r'C:\Kits\MakeAppx.exe',
            'signtool.exe': r'C:\Kits\signtool.exe',
          },
          onRun: (argv, cwd) async {
            ran.add(argv);
            // Simulate flutter build windows creating Release directory.
            final releaseDir = Directory(
              p.join(root.path, 'build', 'windows', 'x64', 'runner', 'Release'),
            )..createSync(recursive: true);
            File(
              p.join(releaseDir.path, 'my_app.exe'),
            ).writeAsBytesSync([0x4d, 0x5a]);
            return ExitCode.success;
          },
          onCapture: (call) async {
            calls.add(call);
            if (call.argv.first == r'C:\Kits\MakeAppx.exe') {
              final staging = Directory(call.argv[call.argv.indexOf('/d') + 1]);
              final out = File(call.argv[call.argv.indexOf('/p') + 1]);
              ZipWriter.zipDirectory(staging, out);
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        final outPath = p.join(root.path, 'out', 'sideload.msix');
        final file = await buildWindowsMsix(
          ctx,
          config: sideloadConfig,
          outputPath: outPath,
          version: const AppVersion(versionName: '1.5.0', buildNumber: 12),
          signer: const StoreThumbprintSigner(thumbprint: sampleThumbprint),
          dartDefines: const ['ENV=prod'],
          host: winHost,
          kitsRoot: kitsRoot,
        );

        expect(file.path, outPath);
        expect(ran, hasLength(1));
        expect(ran.single, [
          r'C:\flutter\bin\flutter.bat',
          'build',
          'windows',
          '--release',
          '--build-name=1.5.0',
          '--build-number=12',
          '--dart-define=ENV=prod',
        ]);
        // MakeAppx pack -> signtool sign -> signtool verify /pa /v
        expect(calls.map((c) => c.argv.take(2).toList()).toList(), [
          [r'C:\Kits\MakeAppx.exe', 'pack'],
          [r'C:\Kits\signtool.exe', 'sign'],
          [r'C:\Kits\signtool.exe', 'verify'],
        ]);
      },
    );

    test('returns ExitCode.missingTool when MakeAppx.exe is missing', () async {
      final ctx = makeContext();
      final verb = windowsBuildMsix(
        config: baseStoreConfig,
        outputPath: p.join(root.path, 'out.msix'),
        version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
        bundleDir: root.path,
        host: winHost,
        kitsRoot: kitsRoot,
      );
      expect(await verb(ctx), ExitCode.missingTool);
    });

    test('refuses non-Windows host with ExitCode.taskFailed', () async {
      final ctx = makeContext();
      final verb = windowsBuildMsix(
        config: baseStoreConfig,
        outputPath: p.join(root.path, 'out.msix'),
        version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
        bundleDir: root.path,
        host: linuxHost,
      );
      expect(await verb(ctx), ExitCode.taskFailed);
    });

    test(
      'MsixPackagingTool.dartMsix invokes dart run msix:create with --store',
      () async {
        final ran = <List<String>>[];
        final outPath = p.join(root.path, 'dist', 'app_store.msix');
        final xml = generateAppxManifestXml(
          baseStoreConfig,
          const AppVersion(versionName: '2.1.0', buildNumber: 9),
        );

        final ctx = makeContext(
          tools: {'dart': r'C:\dart\bin\dart.exe'},
          onRun: (argv, cwd) async {
            ran.add(argv);
            writeFakeMsix('dist/app_store.msix', xml);
            return ExitCode.success;
          },
        );

        final file = await buildWindowsMsix(
          ctx,
          config: baseStoreConfig,
          outputPath: outPath,
          version: const AppVersion(versionName: '2.1.0', buildNumber: 9),
          runFlutterBuild: false,
          packagingTool: MsixPackagingTool.dartMsix,
          host: winHost,
        );

        expect(file.path, outPath);
        expect(ran.single, [
          r'C:\dart\bin\dart.exe',
          'run',
          'msix:create',
          '--output-path',
          p.join(root.path, 'dist'),
          '--output-name',
          'app_store',
          '--msix-version',
          '2.1.0.0',
          '--identity-name',
          baseStoreConfig.identityName,
          '--publisher',
          baseStoreConfig.publisher,
          '--display-name',
          baseStoreConfig.displayName,
          '--publisher-display-name',
          baseStoreConfig.publisherDisplayName,
          '--architecture',
          'x64',
          '--store',
        ]);
      },
    );
  });

  group('buildWindowsInstaller & windowsBuildInstaller', () {
    test(
      'Inno Setup signs binaries before build, compiles with ISCC.exe, signs '
      'output .exe, and verifies signature in one ephemeral cert session',
      () async {
        final appBin = File(p.join(root.path, 'build', 'app.exe'))
          ..createSync(recursive: true)
          ..writeAsBytesSync([0x4d, 0x5a]);
        final issScript = File(p.join(root.path, 'installer.iss'))
          ..writeAsStringSync('[Setup]\nAppName=MyApp\n');
        final outExe = p.join(root.path, 'dist', 'MyAppSetup.exe');

        final calls = <_CapturedCall>[];
        final ctx = makeContext(
          tools: {
            'ISCC.exe': r'C:\Inno\ISCC.exe',
            'signtool.exe': r'C:\Kits\signtool.exe',
            'powershell': r'C:\Windows\powershell.exe',
          },
          onCapture: (call) async {
            calls.add(call);
            if (call.env?.containsKey('XTASK_WIN_PFX_PASSWORD') ?? false) {
              return (
                exitCode: ExitCode.success,
                stdout: '$sampleThumbprint\n',
                stderr: '',
              );
            }
            if (call.argv.first == r'C:\Inno\ISCC.exe') {
              File(outExe)
                ..createSync(recursive: true)
                ..writeAsBytesSync([0x4d, 0x5a, 0x01]);
            }
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        final verb = windowsBuildInstaller(
          installer: InnoSetupConfig(
            scriptPath: issScript.path,
            outputPath: outExe,
            defines: const {'MyAppVersion': '1.2.3'},
            outputDir: p.join(root.path, 'dist'),
          ),
          signer: const PfxSigner(
            pfx: InlineSecret('fake-pfx'),
            password: InlineSecret('installer-pass'),
          ),
          binariesToSign: [appBin.path],
          host: winHost,
          kitsRoot: kitsRoot,
        );

        expect(await verb(ctx), ExitCode.success);

        // Order: PS import -> sign app.exe -> ISCC.exe -> sign MyAppSetup.exe
        // -> PS remove -> signtool verify
        expect(calls, hasLength(6));
        expect(calls[0].env?['XTASK_WIN_PFX_PASSWORD'], 'installer-pass');
        expect(calls[1].argv.first, r'C:\Kits\signtool.exe');
        expect(calls[1].argv.last, appBin.path);
        expect(calls[2].argv, [
          r'C:\Inno\ISCC.exe',
          '/DMyAppVersion=1.2.3',
          '/O${p.join(root.path, 'dist')}',
          issScript.path,
        ]);
        expect(calls[3].argv.first, r'C:\Kits\signtool.exe');
        expect(calls[3].argv.last, outExe);
        expect(calls[4].env?['XTASK_WIN_CERT_THUMBPRINT'], sampleThumbprint);
        expect(calls[5].argv, [
          r'C:\Kits\signtool.exe',
          'verify',
          '/pa',
          '/v',
          outExe,
        ]);
      },
    );

    test('WiX build passes -arch, -d, -ext, -o and signs .msi', () async {
      final wxs = File(p.join(root.path, 'product.wxs'))
        ..writeAsStringSync('<Wix />');
      final outMsi = p.join(root.path, 'dist', 'MyApp.msi');
      final calls = <_CapturedCall>[];

      final ctx = makeContext(
        tools: {
          'wix': r'C:\WiX\wix.exe',
          'signtool.exe': r'C:\Kits\signtool.exe',
        },
        onCapture: (call) async {
          calls.add(call);
          if (call.argv.first == r'C:\WiX\wix.exe') {
            File(outMsi)
              ..createSync(recursive: true)
              ..writeAsBytesSync([0xd0, 0xcf, 0x11, 0xe0]);
          }
          return (exitCode: ExitCode.success, stdout: '', stderr: '');
        },
      );

      final result = await buildWindowsInstaller(
        ctx,
        installer: WixInstallerConfig(
          sourcePaths: [wxs.path],
          outputPath: outMsi,
          defines: const {'Version': '2.0.0'},
          extensions: const ['WixToolset.UI.wixext'],
        ),
        signer: const StoreThumbprintSigner(thumbprint: sampleThumbprint),
        host: winHost,
        kitsRoot: kitsRoot,
      );

      expect(result.path, outMsi);
      expect(calls[0].argv, [
        r'C:\WiX\wix.exe',
        'build',
        '-arch',
        'x64',
        '-d',
        'Version=2.0.0',
        '-ext',
        'WixToolset.UI.wixext',
        '-o',
        outMsi,
        wxs.path,
      ]);
      expect(calls[1].argv.take(2).toList(), [r'C:\Kits\signtool.exe', 'sign']);
      expect(calls[2].argv.take(2).toList(), [
        r'C:\Kits\signtool.exe',
        'verify',
      ]);
    });

    test('returns ExitCode.missingTool when ISCC.exe is absent', () async {
      final iss = File(p.join(root.path, 'setup.iss'))..writeAsStringSync('');
      final ctx = makeContext();
      final verb = windowsBuildInstaller(
        installer: InnoSetupConfig(
          scriptPath: iss.path,
          outputPath: p.join(root.path, 'out.exe'),
        ),
        host: winHost,
      );
      expect(await verb(ctx), ExitCode.missingTool);
    });
  });
}
