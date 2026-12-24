# Signing, secrets and the certificate vault

Every verb in this package that signs something needs a secret: a `.p12` and
its password, a keystore, an API key. This page is about how those reach the
verb, what is done with them, and how the certificates themselves can be kept
in a git repository instead of on one person's machine.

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
`certsCheck` report expiries.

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

### fastlane match

`CertVault.readFastlaneMatchEntry` decrypts a single file written by fastlane
`match`, in either of its formats (`match_encrypted_v2__`, and the older
OpenSSL `Salted__`). The vault's own layout is not a `match` repository's,
though: `certsSync` and `certsCheck` do not read a `match` repository as
their vault. Moving from `match` means reading each file with
`readFastlaneMatchEntry` and writing it into a `CertVault`.

## `certsSync`

```dart
final certSync = CertSyncConfig.git(
  gitVault: const GitVaultConfig(
    repositoryUrl: 'git@github.com:example/signing-vault.git',
    branch: 'main',
  ),
  passphrase: const EnvSecret('MATCH_PASSWORD'),
  readonly: true,
  appleTargets: const [
    AppleCertSyncTarget(
      bundleId: 'com.example.myapp',
      certificateType: AppleCertificateType.distribution,
      profileType: AppleProfileType.iosAppStore,
      profileName: 'com.example.myapp AppStore',
      teamId: 'ABCDE12345',
    ),
  ],
);
```

By default (`readonly: true`) it only reads: it clones the vault, checks that
every target has a certificate and a profile, that neither has expired, and
that the profile names the certificate, and can export the decrypted files to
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
`AppleCertSyncTarget.exportedFiles(directory)` gives the four paths, as in the
example below. Targets of one certificate type and team share the certificate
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
  passphrase: const EnvSecret('MATCH_PASSWORD'),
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
  - MATCH_PASSWORD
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

```yaml
version: 1

secret-env:
  - MATCH_PASSWORD
  - ASC_KEY_P8_BASE64

tasks:
  certs-check:
    desc: report signing certificates and profiles that expire within 30 days
    do: certs-check

  certs-sync:
    desc: fetch the signing certificates and profiles a build needs
    do: certs-sync

  devices-register:
    desc: register the test devices in devices.txt with Apple
    do: devices-register
```
