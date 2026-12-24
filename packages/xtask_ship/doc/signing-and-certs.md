# Signing, secrets and the certificate vault

Every verb in this package that signs something needs a secret: a `.p12` and
its password, a keystore, an API key. This page is about how those reach the
verb, what is done with them, and how the certificates themselves can be kept
in a git repository instead of on one person's machine.

## Before the first run

The certificate verbs, `certsSync`, `certsCheck` and `appleDevicesRegister`,
run on any machine. They need:

- **For the vault** (`certsSync`, `certsCheck`): `git`, an empty private
  repository, and a passphrase, long and random, stored as the CI secret
  `VAULT_PASSPHRASE`. Without it nothing in the vault can be read, so keep a
  copy of your own. Access of the CI to the repository is below.
- **An App Store Connect API key** for `appleDevicesRegister`, for
  `certsSync` with `readonly: false`, and optionally for `certsCheck`: see
  [apple.md](apple.md#an-app-store-connect-api-key).
- **`openssl`** where `certsSync` creates certificates.

A new vault is empty: run `certsSync` with `readonly: false` once, as
`certs-fill` in the [example](#example) does. A readonly run fails on a vault
with nothing in it.

### Access of a CI to the vault

A `GitVaultConfig` reaches a private repository with a token over HTTPS, or
with a key over SSH:

```dart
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
```

**HTTPS.** On GitHub, make a
[fine-grained personal access token](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens)
for the vault repository only, with **Contents** read-only, or read and write
for the job that fills the vault, and store it as `VAULT_GIT_TOKEN`. The
`GITHUB_TOKEN` of a workflow
[cannot reach another repository](https://docs.github.com/en/actions/concepts/security/github_token).
`git` gets the token from a helper through the environment, never in the
address or on a command line, and the machine's credential helpers are turned
off for the run. With a token an `http://` address is refused with `2`, and
`git` may not use `http` at all, so neither a redirect of the server nor a
`url.<base>.insteadOf` of the machine sends the token unencrypted. The token
is given to the server `repositoryUrl` names and to no other: a proxy that asks
for a password, or an `insteadOf` or redirect to another server, fails the run
with a message. A server that wants a user name other than `x-access-token`
gets it from `gitUsername`.

**SSH.** Make a key without a passphrase (`ssh-keygen -t ed25519 -N '' -f
vault_key`), add the public half to the vault repository as a
[deploy key](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys),
with write access only for the job that fills the vault, and store the private
half base64-encoded as `VAULT_SSH_KEY_BASE64`. It is written to the scratch
directory for the run.

`sshKnownHostsPath` names a `known_hosts` file with the server's host keys;
with it `ssh` connects only to a server whose key is known. A relative path is
read from the repository root, `~/` from the home directory the task has, and an
empty value or a file that is not there is refused with `2`. Without the setting
`ssh` uses the `known_hosts` files and settings of the machine: it cannot ask,
so a server they do not list fails the clone, and a machine set to accept any
key accepts an impostor's. For GitHub, put the line from
[its published host keys](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints)
into `ci/known_hosts` and commit it:

```shell
mkdir -p ci
echo 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' \
  > ci/known_hosts
```

A deploy key opens one repository and does not expire: remove it when it is no
longer used. A token limited to one repository opens no more, and expires,
which the CI has to be ready for.

## Secrets

A verb never takes a secret as a string. It takes a `SecretSource`, which
says where the secret is read from when the verb runs:

| Source | Read from |
| --- | --- |
| `EnvSecret('NAME')` | The task's environment: what the CI sets, and `env:` in `xtask.yaml`. Binary files (a `.p12`, a keystore, a `.p8`) are stored base64-encoded and read with `encoding: SecretEncoding.base64`. On Windows the name matches case-insensitively, as the environment does. |
| `FileSecret('path')` | A file. Refused with `2` when git tracks it, so a keystore committed by accident is caught before it is used rather than after it is leaked; `refuseGitTracked: false` turns the check off. |
| `InlineSecret('value')` | The value itself, for tests and for values a project derives in code. Its `toString()` never shows the value. |

With `encoding: SecretEncoding.rawFilePath` the value of an `EnvSecret` or an
`InlineSecret` is the path of the file to read. It is checked against git as a
`FileSecret` is, and takes the same `refuseGitTracked: false`.

A secret that is missing or malformed refuses the verb with `2`, naming the
variable or file and never the value.

List every secret variable under `secret-env:` in `xtask.yaml`: `xtask` then
prints its value as `***` in every line, and asks GitHub Actions to mask it.
Values the verbs make themselves — the password of a temporary keychain, a
decrypted `.p12` password — are masked on GitHub Actions as they are created.

When a tool can only read a secret from a file, the verb writes it into the
task's scratch directory, permission `0600` before the first byte is written,
and the file goes when the scratch directory does: at the end of the verb, on
failure, or on Ctrl-C.

### What still reaches a command line

Where a tool can read a password from its environment, it does: `keytool
-storepass:env`, the PowerShell script that imports a `.pfx`, `openssl`. The
macOS `security` tool cannot. The password of the temporary keychain and the
`.p12` password are passed as arguments to `security create-keychain`,
`unlock-keychain`, `import` and `set-key-partition-list`, and any process on
the same machine can read them while those commands run. The keychain password
is random and lives for one run; the `.p12` password does not. On a runner
shared with code you do not trust, that is the exposure to weigh.

`PfxSigner(ephemeralCertStore: false)` also passes the `.pfx` password to
`signtool` with `/p`; the default imports the certificate instead and signs by
thumbprint.

## Signing sessions

The build verbs open a signing session around the build and close it after,
whatever happened in between. A project composing its own verb can open one
itself.

- **`withAppleSigning`** creates a keychain for this run, imports the
  certificate (and the installer certificate, for a Mac App Store `.pkg`),
  allows `codesign` and `productbuild` to use the key without a prompt, puts
  the keychain first in the user's search list, and installs the provisioning
  profiles into both the Xcode 16 and the older profile directories. A profile
  that has expired refuses the build with `2`. Afterwards it restores the
  search list it found, deletes the keychain, and removes only the profiles it
  installed — after Ctrl-C too, so a shared Mac is left as it was. If the
  search list cannot be restored or the keychain cannot be deleted, a warning
  gives the `security` command to run by hand; the build's result stands.
- **`withAndroidSigning`** writes the keystore into the scratch directory,
  checks with `keytool` that the alias and passwords open it, and hands the
  build the environment variables your Gradle file reads (see
  [android.md](android.md)).
- **`withWindowsSigning`** signs with one of four signers: a `.pfx`
  (`PfxSigner`, imported into the current user's certificate store for the
  run and removed afterwards, unless it was there already), Azure Trusted
  Signing (`AzureTrustedSigner`), a certificate already installed
  (`StoreThumbprintSigner`), or a command of your own for a hardware or cloud
  key (`CustomSignCommand`). Every signature is timestamped; a timestamp
  server that fails is retried twice before the signing fails.

## The certificate vault

`CertVault` keeps certificates, private keys, provisioning profiles,
keystores and `.pfx` files encrypted in a git repository, so that every
machine that builds gets the same ones and nobody's laptop is the only copy.

Beside each entry the vault keeps a small metadata file — what the entry is,
which bundle identifier it belongs to, when it expires — which is what lets
`certsCheck` report expiries. It is encrypted like every other file, so
`certsCheck` needs the passphrase.

### How the files are encrypted

The vault has one header, `xtask_vault.header`, written by the first write into
an empty vault:

```text
'XSHH'(4) || format version 2(1) || iterations(4, big-endian) || salt(32) || HMAC-SHA256(32)
```

PBKDF2-HMAC-SHA256 of the passphrase with that salt and count (210,000 for a
new vault) gives the master key. It is derived once for a vault in a run,
however many files are read. HKDF-SHA256 (RFC 5869) makes from it the key of
the header's HMAC, which covers everything before it.

Every other file, metadata included, is:

```text
'XSHP'(4) || format version 2(1) || 0(1) || salt(32) || ciphertext || tag(16)
```

The salt is 32 new random bytes at every write. HKDF makes the file's
AES-256-GCM key and nonce from the master key and that salt, so a key and a
nonce encrypt one message only. The additional authenticated data is the first
38 bytes of the file followed by its path in the vault, UTF-8, with `/` between
segments on every platform; a path with `\` in it is refused, not converted.
The zero byte keeps git from taking a file for text and changing its line
endings.

Somebody who can write to the vault repository but does not know the passphrase
cannot make the tool accept:

- a file moved or copied to another path, or one changed in any byte;
- a header with another salt, iteration count or format version. A count below
  210,000 or above 10,000,000 is refused before any key is derived, and a
  `VaultFormat` given fewer `iterations` accepts those;
- a new header beside the old files: with the header gone and encrypted files
  left, nothing is read or written.

They can still delete entries, and put back what the vault held earlier: an
older version of a file at the same path, or the whole vault as it was. So can
they copy the header and files of another vault that has the same passphrase,
another branch included. Protect the branch against that.

A wrong passphrase is reported as such, before App Store Connect is changed. It
cannot be told apart from a header whose salt or count was altered, and the
message says so. Once the header is accepted, a file that does not decrypt is
reported as altered, damaged or moved.

A vault of format 1, which kept a salt in every file and no header, is refused
and left as it is. Decrypt it with the `xtask_ship` revision that wrote it and
write the files into an empty branch, or point the vault at an empty branch and
let `certsSync` with `readonly: false` create new certificates and profiles.

When two machines create a vault at the same time, the second push is refused
as a concurrent one. Run it again: it reads the header that was pushed first.

A `CertVault` keeps what it has decrypted or written in memory for as long as
the object lives, and nowhere else.

## `certsSync`

`certsSync` takes a `CertSyncConfig`: the vault, its passphrase, and one
`AppleCertSyncTarget` per certificate and profile the app needs, as under
[Sync, then build](#sync-then-build), and one `AppleCertOnlySyncTarget` for a
certificate that has [no profile](#a-mac-app-store-pkg).

By default (`readonly: true`) it only reads: it clones the vault, checks that
every target has a certificate and, unless it is an `AppleCertOnlySyncTarget`,
a profile, that neither has expired, and that the profile names the
certificate, and can export the decrypted files to
`exportDirectory` for the build to use ([under names known in
advance](#exported-files)). This is the mode for CI.

Targets are checked before anything is read. Two of one profile type with
one bundle identifier would be saved to one vault path, and two of one profile
type with one `profileName` would delete each other's profile: both are
refused with `2`, as is `exportDirectory` with no `appleTargets`, which would
export nothing. A saved profile whose name is not the target's `profileName`
is not taken as the target's.

With `readonly: false` and an `ascApiKey`, it also repairs: a missing or
expired certificate is created in App Store Connect (the key and signing
request are made with `openssl`), and a missing or stale profile is created
for it. Each change is pushed to the vault as soon as it is made, because
until then the new private key exists only on this machine:

- If storing or pushing a new certificate fails, the certificate is revoked
  again. When that works the run failed with nothing left behind (`1`); when
  it does not, the run answers `4` and names the certificate, so a person can
  revoke it.
- A profile is replaced by creating the new one and pushing it first, and
  deleting the old one only then, so a failure in between never leaves the
  app without a profile. A new profile that could not be pushed is deleted again; when that
  fails too, the run answers `4` and names it.
- Once App Store Connect was changed or the vault pushed, any later failure
  answers `4`.
- A push that fails may still have arrived, so the vault is asked: when the
  branch holds the commit, even under somebody else's, the run goes on. When
  the question gets no answer, or Ctrl-C stopped the push before it said how
  it ended, neither the new certificate nor the new profile is taken back,
  since it may be in the vault. The run answers `4` and names the file to look
  for.

### Exported files

The names come from what a target says, never from an id App Store Connect
gives, so they are known before the first sync and stay the same when a
certificate or profile is renewed:

| File | Name |
| --- | --- |
| Certificate | `<certificate type>-<teamId>.cer` |
| Certificate with its private key | `<certificate type>-<teamId>.p12` |
| Its password | `<certificate type>-<teamId>.p12.pass` |
| Provisioning profile | `<profile type>_<bundleId>.mobileprovision`, or `.provisionprofile` on macOS |

The types are Apple's names in lower case, as in
`distribution-ABCDE12345.p12` and
`ios_app_store_com.example.myapp.mobileprovision`; a target without a
`teamId` leaves out `-<teamId>`. Do not spell them out:
`exportedFiles(directory)` of a target gives the paths, four of an
`AppleCertSyncTarget` and the three certificate files of an
`AppleCertOnlySyncTarget`, as in the examples below. Targets of one certificate type and team share the certificate
files. A `teamId` other than letters and digits, or one team written in two
letter cases, is refused with `2`.

`.p12.pass` is written for the password `certsSync` generated. With
`p12ExportPassword` set the vault keeps none, so give the build that same
`SecretSource` as `certificatePassword`.

A sync writes over the files it wrote before, and removes a `.p12` or
`.p12.pass` that the certificate it now exports has none of. It deletes
nothing else: the files of a target you took out of the configuration stay
until you delete them. The directory holds a private key and its password, so
keep it out of git, as `build/` usually is; `FileSecret` refuses a tracked
file. Two configurations that export into one directory write over each
other's files of the same name.

### Sync, then build

The sync and the build take the names from the same target and directory:

```dart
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
```

```yaml
version: 1

secret-env:
  - VAULT_PASSPHRASE
  - ASC_KEY_P8_BASE64

tasks:
  certs-sync:
    desc: fetch the signing certificate and profile into build/signing
    do: certs-sync

  build-ipa:
    desc: build a signed .ipa
    needs: [certs-sync]
    do: build-ipa
```

### A Mac App Store `.pkg`

A `.pkg` for the Mac App Store takes two certificates: the one that signs the
app, with its `MAC_APP_STORE` profile, and the Mac Installer Distribution
certificate, which signs the package and has no profile. The second is an
`AppleCertOnlySyncTarget`. It is synced, shared between targets of one team,
exported and checked as any certificate is, and no profile is asked for.

```dart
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
```

```yaml
version: 1

secret-env:
  - VAULT_PASSPHRASE
  - ASC_KEY_P8_BASE64

tasks:
  certs-sync:
    desc: fetch the signing certificates and profile into build/signing
    do: certs-sync

  build-pkg:
    desc: build a signed .pkg for the Mac App Store
    needs: [certs-sync]
    do: build-pkg
```

`AppleCertOnlySyncTarget` takes `macInstallerDistribution` only, and refuses
any other type with `2`. A Developer ID certificate has no profile either when
the app needs none, but only the Account Holder can create one and no App
Store Connect API key can act as one: create it in Xcode or the developer
portal and give its `.p12` to `AppleSigningConfig.certificateP12` from a
secret of your own. An `AppleCertSyncTarget` of an installer certificate is
refused with `2`.

### One vault, several Apple teams

A sync never reuses, replaces or deletes a certificate or private key of
another team. The team of a saved certificate is the one its subject names,
or else the `teamId` saved beside it; the team of the run is the targets'
`teamId`, or else the one the certificates of the API key name. When either
is unknown, an entry counts as this team's only if App Store Connect lists its
certificate under the key in use. Everything else stays where it is, with a
line in the log saying why.

An `ascApiKey` is of one team, so a sync with `readonly: false` takes targets
of one team, and refuses with `2` a `teamId` that is not the key's. A readonly
sync takes the certificate of the target's team; when it cannot tell which
that is, it fails and names the candidates.

Profiles are saved by profile type and bundle identifier alone. If that path
holds another team's profile, the sync refuses with `2` rather than write over
it: keep such teams in separate vaults or branches.

## `certsCheck`

Reports every vault entry that has expired, is invalid, or expires within
`warnBeforeExpiry` (30 days by default), and answers `1` when there is one —
so a scheduled CI job turns red a month before a release would. With an
`ascApiKey` it also checks the certificates and profiles App Store Connect
holds for the configured `appleTargets`; `auditWholeTeam: true` checks every
one in the team instead, including the ones Xcode manages.

`appleTargets` are checked as `certsSync` checks them, with `2` for two that
would share a vault path or a profile name. Where the vault holds certificates
of a target's type, `certsCheck` picks one by team as a readonly sync does,
and answers `1` when none is the target's or it cannot tell which is.

## `appleDevicesRegister`

Registers test devices in App Store Connect from a file — fastlane's
tab-separated `devices.txt` or a `udid,name` CSV — or from a list in code.
Every UDID is checked before App Store Connect is called; a device already
registered is skipped, and one registered but disabled is reported. If some
devices were registered and a later one failed, it answers `4`.

## Example

Filling the vault, checking it and registering test devices. Building from it
is under [Sync, then build](#sync-then-build). `devices.txt` is in the
repository root, one device per line, a UDID and a name separated by a comma or
a tab.

```dart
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
```

`xtask.yaml`:

```yaml
version: 1

secret-env:
  - VAULT_PASSPHRASE
  - ASC_KEY_P8_BASE64

tasks:
  certs-fill:
    desc: create missing or expired certificates and profiles in the vault
    do: certs-fill

  certs-check:
    desc: report signing certificates and profiles that expire within 30 days
    do: certs-check

  devices-register:
    desc: register the test devices in devices.txt with Apple
    do: devices-register
```

With one of the two vaults of [access of a CI](#access-of-a-ci-to-the-vault),
add `VAULT_GIT_TOKEN` or `VAULT_SSH_KEY_BASE64` to `secret-env:`.

## Settings

### `GitVaultConfig`

| Setting | What it does | Default |
| --- | --- | --- |
| `repositoryUrl` | The vault repository: HTTPS without credentials, SSH, or a local path, a relative one read from the repository root. | required |
| `branch` | The branch the vault is on. | `main` |
| `gitToken` | The HTTPS access token. | none |
| `gitUsername` | The user name sent with the token. | `x-access-token` |
| `sshPrivateKey` | The SSH private key. | none |
| `sshKnownHostsPath` | The `known_hosts` file that decides which server is trusted. | the machine's |
| `authorName`, `authorEmail` | The author of the vault's commits. | `xtask-ship`, `xtask-ship@users.noreply.github.com` |
| `shallowClone` | Clones the last commit only. | `true` |

### `CertSyncConfig` and `CertCheckConfig`

| Setting | Of | What it does | Default |
| --- | --- | --- | --- |
| `gitVault` | both | The repository, with `.git(...)`. | required |
| `passphrase` | both | The passphrase of the vault. | required |
| `appleTargets` | both | The certificates and profiles the app needs. | none |
| `ascApiKey` | both | The API key to repair with, or to check Apple's side too. | none |
| `warnBeforeExpiry` | both | How early an expiry is reported; `certsSync` only logs it. | 30 days |
| `readonly` | sync | Changes nothing at Apple or in the vault. | `true` |
| `exportDirectory` | sync | Where the decrypted files go: inside the repository, the system temporary directory or `RUNNER_TEMP`. | nothing is exported |
| `p12ExportPassword` | sync | The password of a new `.p12`. | generated, kept in the vault |
| `commitMessage` | sync | The message of the vault commits. | `chore(certs): sync Apple certificates and provisioning profiles` |
| `auditWholeTeam` | check | Checks everything the team has at Apple. | `false` |
| `platform` | check | Only entries of `apple`, `android` or `windows`. | all |

| `AppleCertSyncTarget` | What it does | Default |
| --- | --- | --- |
| `bundleId` | The bundle identifier of the profile. | required |
| `certificateType` | The kind of certificate. | required |
| `profileType` | The kind of profile. | required |
| `profileName` | The name of the profile at Apple. | required |
| `teamId` | The team the certificate has to be of. | not checked against one |
| `commonName`, `email` | The name and e-mail in the request for a new certificate. | `xtask_ship` and the certificate type, no e-mail |

`AppleCertOnlySyncTarget` takes the same settings without `profileType` and
`profileName`; its `bundleId` is the app the certificate signs, and its
`certificateType` is `macInstallerDistribution`.

### `AppleDevicesRegisterConfig`

| Setting | What it does | Default |
| --- | --- | --- |
| `ascApiKey` | The API key. | required |
| `devicesFile` | The file of devices, in the repository or the temporary directory; without it, the verb's one command-line argument. | none |
| `devices` | Devices listed in code, as `AppleDeviceEntry`. | none |
| `defaultPlatform` | The platform of a line that names none. | `AppleDevicePlatform.ios` |

## Exit codes

| Code | Here | What to do |
| --- | --- | --- |
| `0` | The vault has what is asked, nothing expires soon, or the devices are registered. | |
| `1` | `certsCheck`: something expired, expires soon or is missing. `certsSync` readonly: something is missing or expired. Or `git` or Apple failed with nothing changed. | For what the vault lacks, run `certsSync` with `readonly: false`. Otherwise fix the cause and run again. |
| `2` | Refused: a setting, a secret, a wrong passphrase, a file that does not decrypt. | Fix what the message names. |
| `3` | `git` or `openssl` is not found. | Install it and run again. |
| `4` | `certsSync`: App Store Connect or the vault was changed, and a later step failed. | Read the message. Where it names a certificate or profile to remove by hand, do that, after looking in the vault where it says to. Then run again. |
| `4` | `appleDevicesRegister`: some devices were registered, and a later one failed. | Run again: registered devices are skipped. |

`certsCheck` never answers `4`.
