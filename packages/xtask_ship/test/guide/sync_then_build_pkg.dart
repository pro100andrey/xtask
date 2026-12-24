// The example in `doc/signing-and-certs.md` under "A Mac App Store `.pkg`".
// `packages/xtask/test/docs_test.dart` holds the page to the lines below the
// marker; this package's `test/docs_test.dart` runs the sync against what they
// configure.
// --- example
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const teamId = 'ABCDE12345';

/// Where the sync writes and the build reads.
const signingDirectory = 'build/signing';

/// Signs the app.
const macStore = AppleCertSyncTarget(
  bundleId: 'com.example.myapp',
  certificateType: AppleCertificateType.distribution,
  profileType: AppleProfileType.macAppStore,
  profileName: 'com.example.myapp Mac App Store',
  teamId: teamId,
);

/// Signs the `.pkg`. Apple has no profile for this certificate.
const installer = AppleCertOnlySyncTarget(
  bundleId: 'com.example.myapp',
  certificateType: AppleCertificateType.macInstallerDistribution,
  teamId: teamId,
);

final certSync = CertSyncConfig.git(
  gitVault: const GitVaultConfig(
    repositoryUrl: 'git@github.com:example/signing-vault.git',
  ),
  passphrase: const EnvSecret('VAULT_PASSPHRASE'),
  appleTargets: [macStore, installer],
  exportDirectory: signingDirectory,
);

final AppleExportedFiles appFiles = macStore.exportedFiles(signingDirectory);
final AppleCertificateFiles installerFiles = installer.exportedFiles(
  signingDirectory,
);

final macApp = AppleApp(
  bundleId: macStore.bundleId,
  teamId: teamId,
  platform: ApplePlatform.macos,
  ascApiKey: const AscApiKey.env(),
  signing: AppleSigningConfig(
    certificateP12: FileSecret(appFiles.certificateP12),
    certificatePassword: FileSecret(appFiles.certificateP12Password),
    provisioningProfiles: [FileSecret(appFiles.provisioningProfile)],
    signingIdentity: 'Apple Distribution: Example Inc (ABCDE12345)',
    installerCertificateP12: FileSecret(installerFiles.certificateP12),
    installerCertificatePassword: FileSecret(
      installerFiles.certificateP12Password,
    ),
    installerIdentity:
        '3rd Party Mac Developer Installer: Example Inc (ABCDE12345)',
  ),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'certs-sync': certsSync(certSync),
      'build-pkg': appleBuildMacosPkg(macApp, outputPkgPath: 'build/MyApp.pkg'),
    },
  );
}
