import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/common/errors.dart';
import 'package:xtask_ship/src/common/flutter_build.dart';
import 'package:xtask_ship/src/common/platform.dart';
import 'package:xtask_ship/src/common/secret.dart';
import 'package:xtask_ship/src/common/version.dart';
import 'package:xtask_ship/src/windows/artifact.dart';
import 'package:xtask_ship/src/windows/config.dart';
import 'package:xtask_ship/src/windows/installer.dart';
import 'package:xtask_ship/src/windows/msix.dart';
import 'package:xtask_ship/src/windows/msix_manifest.dart';
import 'package:xtask_ship/src/zip/model.dart';

import 'support/verb_context.dart';
import 'support/zip_writer.dart';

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

  // The same app as [baseStoreConfig], limited to what `msix:create` can take.
  const dartMsixConfig = MsixConfig(
    identityName: 'Acme.MyApp',
    publisher: 'CN=Acme & Co, O="Acme <Dev>"',
    displayName: 'My App & Friends',
    publisherDisplayName: "Acme's Studio",
    executable: 'my_app.exe',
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
  }) => testContext(
    root: root.path,
    env: env,
    logs: logs,
    which: (name) => tools[name],
    script: (call) async {
      if (call.kind == VerbCallKind.run) {
        final code = await onRun?.call(
          List<String>.from(call.argv),
          call.workingDirectory,
        );
        return answer(exitCode: code ?? ExitCode.success);
      }
      final captured = (
        argv: List<String>.from(call.argv),
        workingDirectory: call.workingDirectory,
        env: call.env.isEmpty ? null : Map<String, String>.from(call.env),
      );
      return await onCapture?.call(captured) ?? answer();
    },
  );

  /// A file that does exist, beside the repository, and the relative path
  /// that climbs to it: nothing but the containment check can refuse it.
  ({File file, String path}) outsideRoot(String name) {
    final outside = Directory.systemTemp.createTempSync(
      'xtask_ship_win_build_out_',
    );
    addTearDown(() => outside.deleteSync(recursive: true));
    final file = File(p.join(outside.path, name))..writeAsBytesSync([1]);
    return (file: file, path: p.relative(file.path, from: root.path));
  }

  Matcher refusedAsOutside(String label) => throwsA(
    isA<ShipException>()
        .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
        .having(
          (e) => e.message,
          'message',
          allOf(
            startsWith('invalid $label '),
            contains('outside the repository'),
          ),
        ),
  );

  File writeFakeMsix(
    String relativePath,
    String manifestXml, {
    String manifestEntryName = 'AppxManifest.xml',
  }) {
    final file = File(p.join(root.path, relativePath));
    writeZipFile(file, [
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

  void writeBinaryName(String name) {
    File(p.join(root.path, 'windows', 'CMakeLists.txt'))
      ..createSync(recursive: true)
      ..writeAsStringSync('set(BINARY_NAME "$name")\n');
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
      expect(
        storeXml,
        contains(
          '  <Capabilities>\n'
          '    <Capability Name="internetClient" />\n'
          '    <uap:Capability Name="documentsLibrary" />\n'
          '    <rescap:Capability Name="runFullTrust" />\n'
          '  </Capabilities>',
        ),
      );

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

    test(
      'sorts and deduplicates all 4 XSD capability tiers and rejects empty '
      'prefixed names',
      () {
        const version = AppVersion(versionName: '1.0.0', buildNumber: 1);
        const capConfig = MsixConfig(
          identityName: 'Acme.CapApp',
          publisher: 'CN=Acme',
          displayName: 'Cap App',
          publisherDisplayName: 'Acme',
          executable: 'bin/cap_app.exe',
          architecture: 'ARM64',
          logoPath: 'Assets/CustomLogo.png',
          capabilities: [
            'device:microphone',
            'runFullTrust',
            'webcam',
            'documentsLibrary',
            'internetClient',
            'rescap:runFullTrust',
            'device:webcam',
            'uap:picturesLibrary',
            'privateNetworkClientServer',
          ],
        );

        final xml = generateAppxManifestXml(capConfig, version);
        expect(xml, contains('ProcessorArchitecture="arm64"'));
        expect(xml, contains(r'Executable="bin\cap_app.exe"'));
        expect(xml, contains(r'<Logo>Assets\CustomLogo.png</Logo>'));
        expect(
          xml,
          contains(
            '  <Capabilities>\n'
            '    <Capability Name="internetClient" />\n'
            '    <Capability Name="privateNetworkClientServer" />\n'
            '    <uap:Capability Name="documentsLibrary" />\n'
            '    <uap:Capability Name="picturesLibrary" />\n'
            '    <rescap:Capability Name="runFullTrust" />\n'
            '    <DeviceCapability Name="microphone" />\n'
            '    <DeviceCapability Name="webcam" />\n'
            '  </Capabilities>',
          ),
        );

        for (final badCap in const [
          'rescap:',
          'rescap:   ',
          'uap:',
          'device:',
        ]) {
          expect(
            () => generateAppxManifestXml(
              MsixConfig(
                identityName: 'Acme.App',
                publisher: 'CN=Acme',
                displayName: 'App',
                publisherDisplayName: 'Acme',
                executable: 'app.exe',
                capabilities: [badCap],
              ),
              version,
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
      },
    );

    test(
      'declares graphicsCapture as uap6:Capability and the borderless and '
      'programmatic variants as uap11:Capability, with their namespaces',
      () {
        // Source: learn.microsoft.com "App capability declarations" (the
        // graphicsCapture row names uap6:Capability; the
        // graphicsCaptureWithoutBorder and graphicsCaptureProgrammatic rows
        // name uap11:Capability) and the uap6 / uap11 Capability element
        // pages. None of them is a DeviceCapability.
        const version = AppVersion(versionName: '1.0.0', buildNumber: 1);
        const config = MsixConfig(
          identityName: 'Acme.Cap',
          publisher: 'CN=Acme',
          displayName: 'Cap',
          publisherDisplayName: 'Acme',
          executable: 'cap.exe',
          capabilities: [
            'humanPresence',
            'graphicsCapture',
            'graphicsCaptureProgrammatic',
            'graphicsCaptureWithoutBorder',
            'runFullTrust',
          ],
        );
        final xml = generateAppxManifestXml(config, version);
        expect(
          xml,
          contains(
            '    <uap6:Capability Name="graphicsCapture" />\n'
            '    <uap11:Capability Name="graphicsCaptureProgrammatic" />\n'
            '    <uap11:Capability Name="graphicsCaptureWithoutBorder" />\n'
            '    <rescap:Capability Name="runFullTrust" />\n'
            '    <DeviceCapability Name="humanPresence" />\n',
          ),
        );
        expect(
          xml,
          contains(
            'xmlns:uap6="http://schemas.microsoft.com/appx/manifest/uap/'
            'windows10/6"',
          ),
        );
        expect(
          xml,
          contains(
            'xmlns:uap11="http://schemas.microsoft.com/appx/manifest/uap/'
            'windows10/11"',
          ),
        );
        expect(xml, contains('IgnorableNamespaces="uap rescap uap6 uap11"'));

        // Without them the namespaces are not declared at all.
        final plain = generateAppxManifestXml(baseStoreConfig, version);
        expect(plain, isNot(contains('uap6')));
        expect(plain, contains('IgnorableNamespaces="uap rescap"'));
      },
    );

    test(
      'rejects illegal XML 1.0 control chars and unsafe executable/logoPath',
      () {
        const version = AppVersion(versionName: '1.0.0', buildNumber: 1);

        // Illegal XML 1.0 control character (U+0007 BELL).
        expect(
          () => generateAppxManifestXml(
            const MsixConfig(
              identityName: 'Acme.App',
              publisher: 'CN=Acme',
              displayName: 'Bad\x07Name',
              publisherDisplayName: 'Acme',
              executable: 'app.exe',
            ),
            version,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );

        // Unsafe executable / logoPath (absolute paths and .. traversal).
        for (final badPath in const [
          '/abs/app.exe',
          r'C:\Windows\app.exe',
          '../escape.exe',
          'bin/../app.exe',
          'bin/',
        ]) {
          expect(
            () => generateAppxManifestXml(
              MsixConfig(
                identityName: 'Acme.App',
                publisher: 'CN=Acme',
                displayName: 'App',
                publisherDisplayName: 'Acme',
                executable: badPath,
              ),
              version,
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
              MsixConfig(
                identityName: 'Acme.App',
                publisher: 'CN=Acme',
                displayName: 'App',
                publisherDisplayName: 'Acme',
                executable: 'app.exe',
                logoPath: badPath,
              ),
              version,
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
      },
    );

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

    test('names the archive whose manifest cannot be unpacked', () async {
      final msix = File(p.join(root.path, 'dist', 'corrupt.msix'))
        ..createSync(recursive: true);
      final bytes = writeZipBytes([
        ZipEntry(
          name: 'AppxManifest.xml',
          bytes: Uint8List.fromList(utf8.encode('<Package/>')),
          compressionMethod: ZipCompressionMethod.store,
        ),
      ]);
      // The first byte of the stored manifest, past the header and its name.
      bytes[30 + 'AppxManifest.xml'.length] ^= 0xff;
      msix.writeAsBytesSync(bytes);

      await expectLater(
        verifyWindowsArtifact(makeContext(), msix.path),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having((e) => e.message, 'message', contains(msix.path)),
        ),
      );
    });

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

    test(
      'handles > inside quoted Identity attributes, ignores <Identity-Foo>, '
      'and defaults omitted ProcessorArchitecture on .msix to neutral',
      () async {
        const quotedXml =
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<Package>\n'
            '  <Identity-Foo Name="Wrong.App" Publisher="CN=Wrong" '
            'Version="9.9.9.0" />\n'
            '  <Identity Name="Acme.Quoted" Publisher="CN=Acme > Corp" '
            'Version="1.2.3.0" />\n'
            '</Package>\n';
        final msix = writeFakeMsix('dist/quoted.msix', quotedXml);
        final ctx = makeContext();

        final info = await verifyWindowsArtifact(ctx, msix.path);
        expect(info.identityName, 'Acme.Quoted');
        expect(info.publisher, 'CN=Acme > Corp');
        expect(info.version, '1.2.3.0');
        expect(info.processorArchitecture, 'neutral');

        // Matches expectedMsix with architecture: 'neutral'.
        const neutralConfig = MsixConfig(
          identityName: 'Acme.Quoted',
          publisher: 'CN=Acme > Corp',
          displayName: 'Quoted',
          publisherDisplayName: 'Acme',
          executable: 'app.exe',
          architecture: 'neutral',
        );
        final verifiedNeutral = await verifyWindowsArtifact(
          ctx,
          msix.path,
          expectedMsix: neutralConfig,
        );
        expect(verifiedNeutral.processorArchitecture, 'neutral');

        // Fails when expectedMsix requires x64.
        const x64Config = MsixConfig(
          identityName: 'Acme.Quoted',
          publisher: 'CN=Acme > Corp',
          displayName: 'Quoted',
          publisherDisplayName: 'Acme',
          executable: 'app.exe',
        );
        await expectLater(
          verifyWindowsArtifact(ctx, msix.path, expectedMsix: x64Config),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having(
                  (e) => e.message,
                  'mismatch',
                  contains('ProcessorArchitecture'),
                ),
          ),
        );
      },
    );

    test('refuses a manifest without an `Identity` element', () async {
      writeFakeMsix('bare.msix', '<Package />');

      await expectLater(
        verifyWindowsArtifact(makeContext(), 'bare.msix'),
        throwsA(
          isA<ShipException>()
              .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
              .having(
                (e) => e.message,
                'message',
                contains('contains no `<Identity>` element'),
              ),
        ),
      );
    });

    test('takes an `Identity` that carries a namespace prefix', () async {
      writeFakeMsix(
        'prefixed.msix',
        '<Package><f:Identity Name="Acme.MyApp" Publisher="CN=Acme" '
            'Version="1.2.3.0" /></Package>',
      );

      final info = await verifyWindowsArtifact(makeContext(), 'prefixed.msix');

      expect(info.identityName, 'Acme.MyApp');
      expect(info.version, '1.2.3.0');
    });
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
        // Default StoreLogo.png in projectDir must be staged automatically even
        // when config.logoPath is null.
        File(p.join(root.path, 'Assets', 'StoreLogo.png'))
          ..createSync(recursive: true)
          ..writeAsBytesSync([0x89, 0x50, 0x4e, 0x47]);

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
              expect(
                File(
                  p.join(stagingDir.path, 'Assets', 'StoreLogo.png'),
                ).existsSync(),
                isTrue,
              );
              zipDirectory(stagingDir, outFile);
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
            File(p.join(releaseDir.path, 'Assets', 'StoreLogo.png'))
              ..parent.createSync(recursive: true)
              ..writeAsBytesSync([1]);
            return ExitCode.success;
          },
          onCapture: (call) async {
            calls.add(call);
            if (call.argv.first == r'C:\Kits\MakeAppx.exe') {
              final staging = Directory(call.argv[call.argv.indexOf('/d') + 1]);
              final out = File(call.argv[call.argv.indexOf('/p') + 1]);
              zipDirectory(staging, out);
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
          host: winHost,
          kitsRoot: kitsRoot,
          options: const FlutterBuildOptions(
            dartDefines: {'ENV': 'prod', 'API_TIER': 'release'},
            dartDefineFromFile: ['config/prod.json'],
          ),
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
          '--dart-define=API_TIER=release',
          '--dart-define=ENV=prod',
          '--dart-define-from-file=config/prod.json',
        ]);
        // MakeAppx pack -> signtool sign -> signtool verify /pa /v
        expect(calls.map((c) => c.argv.take(2).toList()).toList(), [
          [r'C:\Kits\MakeAppx.exe', 'pack'],
          [r'C:\Kits\signtool.exe', 'sign'],
          [r'C:\Kits\signtool.exe', 'verify'],
        ]);
      },
    );

    test(
      'rejects control chars or = in dartDefines and dartDefineFromFile',
      () async {
        final ctx = makeContext();
        for (final badDefines in const <Map<String, String>>[
          {'BAD=KEY': '1'},
          {'BAD\nKEY': '1'},
          {'KEY': 'bad\rvalue'},
          {'KEY': 'bad\x00value'},
        ]) {
          await expectLater(
            buildWindowsMsix(
              ctx,
              config: baseStoreConfig,
              outputPath: p.join(root.path, 'out.msix'),
              version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
              host: winHost,
              options: FlutterBuildOptions(
                dartDefines: badDefines,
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
        }

        await expectLater(
          buildWindowsMsix(
            ctx,
            config: baseStoreConfig,
            outputPath: p.join(root.path, 'out.msix'),
            version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
            host: winHost,
            options: const FlutterBuildOptions(
              dartDefineFromFile: ['bad\npath.json'],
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

    for (final (tool, packagingTool) in const [
      ('dart', MsixPackagingTool.dartMsix),
      ('flutter', MsixPackagingTool.makeAppx),
    ]) {
      test('a `$tool` that is not on PATH is ExitCode.missingTool', () async {
        writeBinaryName('my_app');
        final ctx = makeContext(
          tools: {'MakeAppx.exe': r'C:\Kits\MakeAppx.exe'},
        );

        await expectLater(
          buildWindowsMsix(
            ctx,
            config: dartMsixConfig,
            outputPath: p.join(root.path, 'out.msix'),
            version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
            runFlutterBuild: true,
            packagingTool: packagingTool,
            host: winHost,
            kitsRoot: kitsRoot,
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.missingTool)
                .having(
                  (e) => e.message,
                  'message',
                  allOf(contains('`$tool`'), contains('not found on PATH')),
                ),
          ),
        );
      });
    }

    test(
      'refuses before MakeAppx when the manifest logo is not staged, naming '
      'the file and config field',
      () async {
        final bundle = Directory(p.join(root.path, 'bundle'))..createSync();
        File(p.join(bundle.path, 'my_app.exe')).writeAsBytesSync([0x4d]);
        var packed = false;
        final ctx = makeContext(
          tools: {'MakeAppx.exe': r'C:\Kits\MakeAppx.exe'},
          onCapture: (call) async {
            packed = true;
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );
        await expectLater(
          buildWindowsMsix(
            ctx,
            config: baseStoreConfig,
            outputPath: p.join(root.path, 'out.msix'),
            version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
            bundleDir: bundle.path,
            runFlutterBuild: false,
            host: winHost,
            kitsRoot: kitsRoot,
          ),
          throwsA(
            isA<ShipException>()
                .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains(r'Assets\StoreLogo.png'),
                    contains('MsixConfig.logoPath'),
                  ),
                ),
          ),
        );
        expect(packed, isFalse);
      },
    );

    test('refuses non-Windows host with ExitCode.invalidFile', () async {
      final ctx = makeContext();
      final verb = windowsBuildMsix(
        config: baseStoreConfig,
        outputPath: p.join(root.path, 'out.msix'),
        version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
        bundleDir: root.path,
        host: linuxHost,
      );
      expect(await verb(ctx), ExitCode.invalidFile);
    });

    test(
      'MsixPackagingTool.dartMsix invokes dart run msix:create with --store',
      () async {
        writeBinaryName('my_app');
        final ran = <List<String>>[];
        final outPath = p.join(root.path, 'dist', 'app_store.msix');
        final xml = generateAppxManifestXml(
          dartMsixConfig,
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
          config: dartMsixConfig,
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
          '--build-windows',
          'false',
          '--output-path',
          p.join(root.path, 'dist'),
          '--output-name',
          'app_store',
          '--version',
          '2.1.0.0',
          '--identity-name',
          dartMsixConfig.identityName,
          '--publisher',
          dartMsixConfig.publisher,
          '--display-name',
          dartMsixConfig.displayName,
          '--publisher-display-name',
          dartMsixConfig.publisherDisplayName,
          '--architecture',
          'x64',
          '--store',
        ]);
      },
    );

    test(
      'MsixPackagingTool.dartMsix sideload with signer disables msix signing '
      'and certificate installation',
      () async {
        const sideloadConfig = MsixConfig(
          identityName: 'Acme.Sideload',
          publisher: 'CN=Acme',
          displayName: 'Sideload App',
          publisherDisplayName: 'Acme',
          executable: 'my_app.exe',
          architecture: 'X64',
          forMicrosoftStore: false,
        );
        writeBinaryName('my_app');
        final ran = <List<String>>[];
        final calls = <_CapturedCall>[];
        final outPath = p.join(root.path, 'dist', 'app_sideload.msix');
        final xml = generateAppxManifestXml(
          sideloadConfig,
          const AppVersion(versionName: '2.1.0', buildNumber: 9),
        );

        final ctx = makeContext(
          tools: {
            'dart': r'C:\dart\bin\dart.exe',
            'signtool.exe': r'C:\Kits\signtool.exe',
          },
          onRun: (argv, cwd) async {
            ran.add(argv);
            writeFakeMsix('dist/app_sideload.msix', xml);
            return ExitCode.success;
          },
          onCapture: (call) async {
            calls.add(call);
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        await buildWindowsMsix(
          ctx,
          config: sideloadConfig,
          outputPath: outPath,
          version: const AppVersion(versionName: '2.1.0', buildNumber: 9),
          runFlutterBuild: false,
          packagingTool: MsixPackagingTool.dartMsix,
          signer: const StoreThumbprintSigner(thumbprint: sampleThumbprint),
          host: winHost,
        );

        expect(ran.single, [
          r'C:\dart\bin\dart.exe',
          'run',
          'msix:create',
          '--build-windows',
          'false',
          '--output-path',
          p.join(root.path, 'dist'),
          '--output-name',
          'app_sideload',
          '--version',
          '2.1.0.9',
          '--identity-name',
          sideloadConfig.identityName,
          '--publisher',
          sideloadConfig.publisher,
          '--display-name',
          sideloadConfig.displayName,
          '--publisher-display-name',
          sideloadConfig.publisherDisplayName,
          '--architecture',
          'x64',
          '--sign-msix',
          'false',
          '--install-certificate',
          'false',
        ]);
        expect(calls.map((c) => c.argv.take(2).toList()).toList(), [
          [r'C:\Kits\signtool.exe', 'sign'],
          [r'C:\Kits\signtool.exe', 'verify'],
        ]);
      },
    );

    test(
      'MsixPackagingTool.dartMsix passes the capabilities, logo and minimum '
      'OS version the config sets',
      () async {
        const config = MsixConfig(
          identityName: 'Acme.MyApp',
          publisher: 'CN=Acme',
          displayName: 'My App',
          publisherDisplayName: 'Acme',
          executable: 'My_App.exe',
          logoPath: 'assets/logo.png',
          capabilities: [
            'runFullTrust',
            ' internetClient ',
            'rescap:broadFileSystemAccess',
            'uap:documentsLibrary',
            'device:microphone',
          ],
          minOsVersion: '10.0.19041.0',
        );
        writeBinaryName('my_app');
        File(p.join(root.path, 'assets', 'logo.png'))
          ..createSync(recursive: true)
          ..writeAsBytesSync([1]);
        final ran = <List<String>>[];
        final ctx = makeContext(
          tools: {'dart': 'dart.exe'},
          onRun: (argv, cwd) async {
            ran.add(argv);
            writeFakeMsix(
              'app.msix',
              generateAppxManifestXml(
                config,
                const AppVersion(versionName: '1.0.0', buildNumber: 1),
              ),
            );
            return ExitCode.success;
          },
        );

        await buildWindowsMsix(
          ctx,
          config: config,
          outputPath: 'app.msix',
          version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
          runFlutterBuild: false,
          packagingTool: MsixPackagingTool.dartMsix,
          host: winHost,
        );

        String valueOf(String option) =>
            ran.single[ran.single.indexOf(option) + 1];
        expect(
          valueOf('--capabilities'),
          'runFullTrust,internetClient,broadFileSystemAccess,'
          'documentsLibrary,microphone',
        );
        expect(valueOf('--logo-path'), r'assets\logo.png');
        expect(valueOf('--os-min-version'), '10.0.19041.0');
      },
    );

    MsixConfig withField({
      String executable = 'my_app.exe',
      String architecture = 'x64',
      String? logoPath,
      String? description,
      List<String> capabilities = const ['runFullTrust'],
      String maxOsVersionTested = '10.0.22621.0',
    }) => MsixConfig(
      identityName: 'Acme.MyApp',
      publisher: 'CN=Acme',
      displayName: 'My App',
      publisherDisplayName: 'Acme',
      executable: executable,
      architecture: architecture,
      logoPath: logoPath,
      description: description,
      capabilities: capabilities,
      maxOsVersionTested: maxOsVersionTested,
    );

    for (final (name, field, config, bundle, binaryName) in [
      (
        'description',
        'MsixConfig.description',
        withField(description: 'Fast'),
        null,
        'my_app',
      ),
      (
        'maxOsVersionTested',
        'MsixConfig.maxOsVersionTested',
        withField(maxOsVersionTested: '10.0.26100.0'),
        null,
        'my_app',
      ),
      (
        'x86',
        'MsixConfig.architecture',
        withField(architecture: 'x86'),
        null,
        'my_app',
      ),
      (
        'an unknown capability',
        'MsixConfig.capabilities',
        withField(capabilities: ['runFullTrust', 'internetclient']),
        null,
        'my_app',
      ),
      (
        'a capability under another namespace',
        'MsixConfig.capabilities',
        withField(capabilities: ['rescap:internetClient']),
        null,
        'my_app',
      ),
      (
        'a logo that is not in the project',
        'MsixConfig.logoPath',
        withField(logoPath: 'assets/missing.png'),
        null,
        'my_app',
      ),
      (
        'another executable',
        'MsixConfig.executable',
        withField(executable: 'bin/other.exe'),
        null,
        'my_app',
      ),
      (
        'a project without BINARY_NAME',
        'MsixConfig.executable',
        withField(),
        null,
        null,
      ),
      ('bundleDir', 'bundleDir', withField(), 'bundle', 'my_app'),
    ]) {
      test(
        'MsixPackagingTool.dartMsix refuses $name before anything is built',
        () async {
          if (binaryName != null) {
            writeBinaryName(binaryName);
          }
          final ran = <List<String>>[];
          final ctx = makeContext(
            tools: {'dart': 'dart.exe', 'flutter': 'flutter.bat'},
            onRun: (argv, cwd) async {
              ran.add(argv);
              return ExitCode.success;
            },
          );

          await expectLater(
            buildWindowsMsix(
              ctx,
              config: config,
              outputPath: 'app.msix',
              version: const AppVersion(versionName: '1.0.0', buildNumber: 1),
              bundleDir: bundle,
              runFlutterBuild: true,
              packagingTool: MsixPackagingTool.dartMsix,
              host: winHost,
            ),
            throwsA(
              isA<ShipException>()
                  .having((e) => e.exitCode, 'exitCode', ExitCode.invalidFile)
                  .having(
                    (e) => e.message,
                    'message',
                    allOf(contains(field), contains('makeAppx')),
                  ),
            ),
          );
          expect(ran, isEmpty);
        },
      );
    }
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
                stdout: 'IMPORTED:$sampleThumbprint\n',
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
          // ISCC has no way to name the output except /F (overrides
          // OutputBaseFilename); without it the file lands where the script
          // says, not at InnoSetupConfig.outputPath. Source: jrsoftware.org
          // ishelp "Compiler Command-Line Parameters".
          '/FMyAppSetup',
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

    test(
      'Inno Setup derives /O and /F from outputPath so the file lands there, '
      'and refuses an outputDir or extension that cannot produce it',
      () async {
        final issScript = File(p.join(root.path, 'installer.iss'))
          ..writeAsStringSync('[Setup]\nAppName=MyApp\n');
        final outExe = p.join(root.path, 'dist', 'Custom Name.exe');
        final calls = <_CapturedCall>[];
        final ctx = makeContext(
          tools: {'ISCC.exe': r'C:\Inno\ISCC.exe'},
          onCapture: (call) async {
            calls.add(call);
            File(outExe)
              ..createSync(recursive: true)
              ..writeAsBytesSync([0x4d, 0x5a]);
            return (exitCode: ExitCode.success, stdout: '', stderr: '');
          },
        );

        await buildWindowsInstaller(
          ctx,
          installer: InnoSetupConfig(
            scriptPath: issScript.path,
            outputPath: outExe,
          ),
          host: winHost,
          kitsRoot: kitsRoot,
        );
        expect(calls.single.argv, [
          r'C:\Inno\ISCC.exe',
          '/O${p.join(root.path, 'dist')}',
          '/FCustom Name',
          issScript.path,
        ]);

        for (final bad in [
          InnoSetupConfig(
            scriptPath: issScript.path,
            outputPath: outExe,
            outputDir: p.join(root.path, 'elsewhere'),
          ),
          InnoSetupConfig(
            scriptPath: issScript.path,
            outputPath: p.join(root.path, 'dist', 'Setup.msi'),
          ),
        ]) {
          await expectLater(
            buildWindowsInstaller(
              ctx,
              installer: bad,
              host: winHost,
              kitsRoot: kitsRoot,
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
        expect(calls, hasLength(1));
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

    test('WiX build rejects neutral and arm architectures', () async {
      final wxs = File(p.join(root.path, 'product.wxs'))
        ..writeAsStringSync('<Wix />');
      final ctx = makeContext(tools: {'wix': r'C:\WiX\wix.exe'});

      for (final badArch in const ['neutral', 'arm', 'mips']) {
        await expectLater(
          buildWindowsInstaller(
            ctx,
            installer: WixInstallerConfig(
              sourcePaths: [wxs.path],
              outputPath: p.join(root.path, 'out.msi'),
              architecture: badArch,
            ),
            host: winHost,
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

  group('a path that leaves the repository is refused', () {
    const version = AppVersion(versionName: '1.5.0', buildNumber: 12);

    VerbContext toolsContext(List<_CapturedCall> calls) => makeContext(
      tools: {
        'MakeAppx.exe': r'C:\Kits\MakeAppx.exe',
        'ISCC.exe': r'C:\Inno\ISCC.exe',
        'wix': r'C:\WiX\wix.exe',
      },
      onCapture: (call) async {
        calls.add(call);
        return (exitCode: ExitCode.success, stdout: '', stderr: '');
      },
    );

    // Everything else the package needs, so that only the path is at fault.
    Directory bundleWithExecutable(String parent) {
      File(p.join(root.path, 'Assets', 'StoreLogo.png'))
        ..createSync(recursive: true)
        ..writeAsBytesSync([0x89, 0x50, 0x4e, 0x47]);
      final bundle = Directory(p.join(parent, 'prebuilt'))..createSync();
      File(p.join(bundle.path, 'my_app.exe')).writeAsBytesSync([0x4d, 0x5a]);
      return bundle;
    }

    test('artifact to verify', () async {
      final outside = outsideRoot('app.msix');
      writeFakeMsix(
        outside.file.path,
        generateAppxManifestXml(baseStoreConfig, version),
      );

      await expectLater(
        verifyWindowsArtifact(makeContext(), outside.path, host: winHost),
        refusedAsOutside('Windows artifact'),
      );
    });

    test('MSIX outputPath', () async {
      final outside = outsideRoot('app.msix');
      final bundle = bundleWithExecutable(root.path);
      final calls = <_CapturedCall>[];

      await expectLater(
        buildWindowsMsix(
          toolsContext(calls),
          config: baseStoreConfig,
          outputPath: outside.path,
          version: version,
          bundleDir: bundle.path,
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        refusedAsOutside('MSIX outputPath'),
      );
      expect(calls, isEmpty);
    });

    test('MSIX bundleDir', () async {
      final outside = outsideRoot('marker');
      final bundle = bundleWithExecutable(outside.file.parent.path);
      final calls = <_CapturedCall>[];

      await expectLater(
        buildWindowsMsix(
          toolsContext(calls),
          config: baseStoreConfig,
          outputPath: p.join(root.path, 'app.msix'),
          version: version,
          bundleDir: p.relative(bundle.path, from: root.path),
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        refusedAsOutside('MSIX bundleDir'),
      );
      expect(calls, isEmpty);
    });

    for (final (name, label, installer) in [
      (
        'installer outputPath',
        'installer outputPath',
        (String inside, String outside) =>
            InnoSetupConfig(scriptPath: inside, outputPath: outside),
      ),
      (
        'Inno Setup scriptPath',
        'Inno Setup scriptPath',
        (String inside, String outside) =>
            InnoSetupConfig(scriptPath: outside, outputPath: 'out.exe'),
      ),
      (
        'Inno Setup outputDir',
        'Inno Setup outputDir',
        (String inside, String outside) => InnoSetupConfig(
          scriptPath: inside,
          outputPath: 'out.exe',
          outputDir: p.dirname(outside),
        ),
      ),
      (
        'WiX source file',
        'WiX source file',
        (String inside, String outside) => WixInstallerConfig(
          sourcePaths: [outside],
          outputPath: 'out.msi',
        ),
      ),
    ]) {
      test(name, () async {
        final inside = File(p.join(root.path, 'setup.iss'))
          ..writeAsStringSync('');
        final outside = outsideRoot('outside.exe');
        final calls = <_CapturedCall>[];

        await expectLater(
          buildWindowsInstaller(
            toolsContext(calls),
            installer: installer(inside.path, outside.path),
            host: winHost,
            kitsRoot: kitsRoot,
          ),
          refusedAsOutside(label),
        );
        expect(calls, isEmpty);
      });
    }

    test('binary to sign before packaging', () async {
      final inside = File(p.join(root.path, 'setup.iss'))
        ..writeAsStringSync('');
      final outside = outsideRoot('app.exe');
      final calls = <_CapturedCall>[];

      await expectLater(
        buildWindowsInstaller(
          toolsContext(calls),
          installer: InnoSetupConfig(
            scriptPath: inside.path,
            outputPath: 'out.exe',
          ),
          binariesToSign: [outside.path],
          host: winHost,
          kitsRoot: kitsRoot,
        ),
        refusedAsOutside('binary to sign'),
      );
      expect(calls, isEmpty);
    });
  });

  group('audit regressions', () {
    test(
      'rejects leading-dash WiX -ext and newline in Inno/WiX defines',
      () async {
        final iss = File(p.join(root.path, 'setup.iss'))..writeAsStringSync('');
        await expectLater(
          buildWindowsInstaller(
            makeContext(tools: {'ISCC.exe': r'C:\Inno\ISCC.exe'}),
            installer: InnoSetupConfig(
              scriptPath: iss.path,
              outputPath: p.join(root.path, 'out.exe'),
              defines: const {'FOO': 'bar\nbaz'},
            ),
            host: winHost,
          ),
          throwsA(
            isA<ShipException>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.invalidFile,
            ),
          ),
        );

        final wxs = File(p.join(root.path, 'product.wxs'))
          ..writeAsStringSync('<Wix />');
        await expectLater(
          buildWindowsInstaller(
            makeContext(tools: {'wix': r'C:\WiX\wix.exe'}),
            installer: WixInstallerConfig(
              sourcePaths: [wxs.path],
              outputPath: p.join(root.path, 'out.msi'),
              extensions: const ['-evil'],
            ),
            host: winHost,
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
}
