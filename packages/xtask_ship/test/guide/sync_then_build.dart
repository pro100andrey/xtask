// The example in `doc/signing-and-certs.md` under "Sync, then build".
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

const appStore = AppleCertSyncTarget(
  bundleId: 'com.example.myapp',
  certificateType: AppleCertificateType.distribution,
  profileType: AppleProfileType.iosAppStore,
  profileName: 'com.example.myapp AppStore',
  teamId: teamId,
);

final certSync = CertSyncConfig.git(
  gitVault: const GitVaultConfig(
    repositoryUrl: 'git@github.com:example/signing-vault.git',
  ),
  passphrase: const EnvSecret('VAULT_PASSPHRASE'),
  appleTargets: [appStore],
  exportDirectory: signingDirectory,
);

final AppleExportedFiles signingFiles = appStore.exportedFiles(
  signingDirectory,
);

final iosApp = AppleApp(
  bundleId: appStore.bundleId,
  teamId: teamId,
  platform: ApplePlatform.ios,
  ascApiKey: const AscApiKey.env(),
  signing: AppleSigningConfig(
    certificateP12: FileSecret(signingFiles.certificateP12),
    certificatePassword: FileSecret(signingFiles.certificateP12Password),
    provisioningProfiles: [FileSecret(signingFiles.provisioningProfile)],
  ),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'certs-sync': certsSync(certSync),
      'build-ipa': appleBuildIpa(iosApp),
    },
  );
}
