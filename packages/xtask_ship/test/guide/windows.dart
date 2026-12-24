// The example in `doc/windows.md`. `packages/xtask/test/docs_test.dart` holds
// the page to the lines below the marker.
// --- example
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const pfxSigner = PfxSigner(
  pfx: EnvSecret('WINDOWS_PFX_BASE64', encoding: SecretEncoding.base64),
  password: EnvSecret('WINDOWS_PFX_PASSWORD'),
);

const azureSigner = AzureTrustedSigner(
  endpoint: 'https://weu.codesigning.azure.net',
  codeSigningAccountName: 'example-signing',
  certificateProfileName: 'example-public',
  dlibPath: r'C:\signing\bin\x64\Azure.CodeSigning.Dlib.dll',
);

const msixConfig = MsixConfig(
  identityName: 'Example.MyApp',
  publisher: 'CN=00000000-0000-0000-0000-000000000000',
  displayName: 'My App',
  publisherDisplayName: 'Example',
  executable: 'myapp.exe',
  logoPath: r'Assets\StoreLogo.png',
);

const innoSetup = InnoSetupConfig(
  scriptPath: 'installer/myapp.iss',
  outputPath: 'dist/MyApp-setup.exe',
  defines: {'AppVersion': '2.3.4'},
);

const wixInstaller = WixInstallerConfig(
  sourcePaths: ['installer/myapp.wxs'],
  outputPath: 'dist/MyApp.msi',
);

const storeTarget = MicrosoftStoreTarget(
  applicationId: '9NBLGGH4R315',
  releaseNotes: ChangelogReleaseNotes(),
);

const githubRelease = DirectReleaseConfig(
  tag: 'v2.3.4',
  assets: ['dist/MyApp-setup.exe', 'dist/MyApp.msi'],
  releaseNotes: ChangelogReleaseNotes(),
);

/// What the installers carry, built by `flutter build windows` before them.
const appExe = 'build/windows/x64/runner/Release/myapp.exe';

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'build-msix': windowsBuildMsix(
        config: msixConfig,
        outputPath: 'build/MyApp.msix',
        buildNumber: const EnvBuildNumber('GITHUB_RUN_NUMBER'),
      ),
      'build-setup': windowsBuildInstaller(
        installer: innoSetup,
        signer: pfxSigner,
        binariesToSign: [appExe],
      ),
      'build-msi': windowsBuildInstaller(
        installer: wixInstaller,
        signer: azureSigner,
        binariesToSign: [appExe],
      ),
      'ship-store': microsoftStoreUpload(
        target: storeTarget,
        packagePath: 'build/MyApp.msix',
      ),
      'ship-store-cli': microsoftStoreCliUpload(
        inputPath: 'build/MyApp.msix',
        appId: '9NBLGGH4R315',
      ),
      'release-github': directReleaseUpload(githubRelease),
    },
  );
}
