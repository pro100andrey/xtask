// The example in `doc/signing-and-certs.md` under "Example".
// `packages/xtask/test/docs_test.dart` holds the page to the lines below the
// marker.
// --- example
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const vault = GitVaultConfig(
  repositoryUrl: 'git@github.com:example/signing-vault.git',
);
const passphrase = EnvSecret('VAULT_PASSPHRASE');
const apiKey = AscApiKey.env();

const appStore = AppleCertSyncTarget(
  bundleId: 'com.example.myapp',
  certificateType: AppleCertificateType.distribution,
  profileType: AppleProfileType.iosAppStore,
  profileName: 'com.example.myapp AppStore',
  teamId: 'ABCDE12345',
);

/// Creates what is missing or expired. Run it by hand, not on every build.
final certFill = CertSyncConfig.git(
  gitVault: vault,
  passphrase: passphrase,
  readonly: false,
  ascApiKey: apiKey,
  appleTargets: [appStore],
);

final certCheck = CertCheckConfig.git(
  gitVault: vault,
  passphrase: passphrase,
  ascApiKey: apiKey,
  appleTargets: [appStore],
);

const testDevices = AppleDevicesRegisterConfig(
  ascApiKey: apiKey,
  devicesFile: 'devices.txt',
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'certs-fill': certsSync(certFill),
      'certs-check': certsCheck(certCheck),
      'devices-register': appleDevicesRegister(testDevices),
    },
  );
}
