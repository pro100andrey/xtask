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

Each file is encrypted with AES-256-GCM under a key derived from one
passphrase (PBKDF2-HMAC-SHA256, 210,000 iterations). Beside each file the vault
keeps a small metadata file — what the entry is, which bundle identifier it
belongs to, when it expires — which is what lets `certsCheck` report
expiries without decrypting anything.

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
`exportDirectory` for the build to use. This is the mode for CI.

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
