// The example in `doc/signing-and-certs.md` under "Access of a CI to the vault`. `docs_test.dart` holds the page to the lines
// below the marker.
// --- example
import 'dart:io';

import 'package:xtask_ship/xtask_ship.dart';

/// Over HTTPS, with an access token.
const httpsVault = GitVaultConfig(
  repositoryUrl: 'https://github.com/example/signing-vault.git',
  gitToken: EnvSecret('VAULT_GIT_TOKEN'),
);

/// Over SSH, with a private key and the host keys of the server.
final sshVault = GitVaultConfig(
  repositoryUrl: 'git@github.com:example/signing-vault.git',
  sshPrivateKey: const EnvSecret(
    'VAULT_SSH_KEY_BASE64',
    encoding: SecretEncoding.base64,
  ),
  // An absolute path: `ssh` does not run in the repository.
  sshKnownHostsPath: Platform.environment['VAULT_KNOWN_HOSTS'],
);
