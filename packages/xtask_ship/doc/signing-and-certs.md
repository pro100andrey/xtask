# Signing, Secrets, and Certificate Vault

`xtask_ship` keeps signing credentials out of git and out of process command
lines. Every secret is declared via `SecretSource`, resolved at runtime inside a
scoped `VerbContext.withScratchDir` session, and cleaned up in `finally` blocks
even on failure or `SIGINT`/`SIGTERM`.

## Secret Sources

| Source | Behavior |
| --- | --- |
| `EnvSecret(envVar, {encoding})` | Reads from `VerbContext.env` (case-insensitive on Windows). `encoding` supports `SecretEncoding.utf8`, `SecretEncoding.base64` (whitespace/newlines stripped), and `SecretEncoding.rawFilePath`. |
| `FileSecret(path, {refuseGitTracked: true})` | Reads raw bytes from a repository-relative or absolute path. By default runs `git ls-files --error-unmatch` (including symlink targets) and refuses any git-tracked secret file with `ExitCode.invalidFile` (`2`). |
| `InlineSecret(value, {encoding})` | In-memory value for tests or programmatically derived secrets; `toString()` always redacts the payload. |

Helpers:

- `resolveSecretBytes(context, source)` / `resolveSecretString(context, source)`
  throw `SecretException` (`ExitCode.invalidFile`) with actionable messages
  naming the missing environment variable, never leaking secret bytes.
- `materializeSecretFile(context, source, scratchDir, fileName)` validates that
  `fileName` is flat (no `/`, `\`, `:`, `..`, or NUL), creates the file, runs
  `chmod 0600` via `VerbContext.run` on POSIX hosts **before** writing bytes,
  and deletes the file on failure or interruption.
- `emitCiMask(context, secret)` emits GitHub Actions `::add-mask::` lines for
  runtime-generated or decrypted secrets (length >= 4, escaping `%`, `\r`, and
  `\n` in order) that were not present in startup `secret-env:`.

## Scoped Signing Sessions

- **Apple (`withAppleSigning`):** Creates an ephemeral macOS keychain with a
  `generateSecurePassword()` password masked via `emitCiMask`, imports `.p12`
  and optional WWDR certificates, configures key partition lists, prepends the
  keychain to the user's search list, validates that provisioning profiles are
  not expired, installs profiles into both Xcode 16+
  (`~/Library/Developer/Xcode/UserData/Provisioning Profiles`) and legacy
  (`~/Library/MobileDevice/Provisioning Profiles`) directories, and restores
  the original search list + deletes only newly installed profiles and the
  keychain in `finally`.
- **Android (`withAndroidSigning`):** Materializes the keystore to mode `0600`
  in scratch, optionally verifies it with `keytool -list -storepass:env` (no
  passwords in argv), exposes per-call signing environment variables
  (`session.env`), and optionally writes an escaped `0600` scratch
  `key.properties` without mutating the repository tree.
- **Windows (`withWindowsSigning`):** Supports `PfxSigner` (importing into
  `CurrentUser\My` via PowerShell with the password passed strictly through
  the environment and deleting the certificate by thumbprint in `finally`),
  `AzureTrustedSigner` (generating `metadata.json` for
  `Azure.CodeSigning.Dlib.dll`), `StoreThumbprintSigner`, and
  `CustomSignCommand`.

## Encrypted Certificate Vault (`CertVault`)

`CertVault` stores signing certificates, keys, provisioning profiles, Android
keystores, and Windows `.pfx` files encrypted at rest over any `VaultBackend`
(`GitVaultBackend` via `withGitVault` for private git repositories, or
`MemoryVaultBackend` for tests).

- **Native encryption (`Aes256GcmCipher`):** Versioned `XSHP` v1 envelope using
  PBKDF2-HMAC-SHA256 (210,000 iterations by default), random 16-byte salt and
  12-byte nonce, 37-byte header authenticated as AAD, and constant-time tag
  verification.
- **Fastlane `match` compatibility (`FastlaneMatchCipher`):** Reads and writes
  OpenSSL `Salted__` AES-256-CBC blobs (PBKDF2-SHA256 and legacy EVP_BytesToKey
  MD5/SHA-256, raw or base64-armored), so existing `fastlane match` repositories
  work without re-encrypting first.

## Certificate Verbs

- `certsSync(CertSyncConfig)` (`syncCertificates`): Defaults to `readonly: true`
  for safe CI runs — clones the vault, verifies required entries exist and are
  valid, and optionally exports decrypted material into a scratch directory.
  With `readonly: false` and an `AscApiKey`, creates or repairs missing/expired
  Apple certificates (via `generateRsaCsr` + `buildPkcs12`) and provisioning
  profiles through `AppleProvisioningClient`, then commits and pushes to the
  vault repository.
- `certsCheck(CertCheckConfig)` (`checkCertificates`): Always opens git vaults
  read-only, audits expiration dates against `warnBeforeExpiry` (default 30
  days), optionally cross-checks live App Store Connect certificates and
  profiles, and returns `ExitCode.taskFailed` (`1`) when any entry is expired
  or expiring soon.
- `appleDevicesRegister(AppleDevicesRegisterConfig)` (`registerAppleDevices`):
  Parses Fastlane-compatible TSV (`Device ID\tDevice Name`) or CSV
  (`udid,name`) files and idempotently registers missing test devices in App
  Store Connect.

### Example Configuration

```dart
final certSync = CertSyncConfig.git(
  gitVault: const GitVaultConfig(
    repositoryUrl: 'git@github.com:example/signing-vault.git',
    branch: 'main',
  ),
  passphrase: const EnvSecret('MATCH_PASSWORD'),
  readonly: true,
  ascApiKey: const AscApiKey.env(),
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

```yaml
version: 1

secret-env:
  - MATCH_PASSWORD
  - ASC_KEY_P8_BASE64

tasks:
  certs-check:
    desc: audit signing certificate and profile expirations
    do: certs-check

  certs-sync:
    desc: sync signing certificates in read-only CI mode
    do: certs-sync

  devices-register:
    desc: register iOS test devices in App Store Connect
    do: devices-register
```
