// The example in `doc/signing-and-certs.md` under "Access of a CI to the
// vault". `packages/xtask/test/docs_test.dart` holds the page to the lines
// below the marker.
// --- example
import 'package:xtask_ship/xtask_ship.dart';

/// Over HTTPS, with an access token.
const httpsVault = GitVaultConfig(
  repositoryUrl: 'https://github.com/example/signing-vault.git',
  gitToken: EnvSecret('VAULT_GIT_TOKEN'),
);

/// Over SSH, with a private key and the host keys of the server.
const sshVault = GitVaultConfig(
  repositoryUrl: 'git@github.com:example/signing-vault.git',
  sshPrivateKey: EnvSecret(
    'VAULT_SSH_KEY_BASE64',
    encoding: SecretEncoding.base64,
  ),
  // A file of the repository: the server's host keys are no secret.
  sshKnownHostsPath: 'ci/known_hosts',
);
