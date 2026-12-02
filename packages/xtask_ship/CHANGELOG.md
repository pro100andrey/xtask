# Changelog

## 0.1.0

### Added

- **Core primitives:**
  - `ShipHost` injectable host OS and environment abstraction for cross-platform
    testing.
  - `SecretSource` (`EnvSecret`, `FileSecret` with git-tracked file refusal,
    `InlineSecret`), `resolveSecretBytes`, `resolveSecretString`,
    `materializeSecretFile` (enforcing POSIX mode `0600` before writing bytes),
    `emitCiMask` for GitHub Actions runtime masking, and `ShipException` /
    `SecretException` exit-code mapping.
  - `AppVersion`, `BuildNumberSource` (`PubspecBuildNumber`, `EnvBuildNumber`,
    `GitCommitCountBuildNumber`, `FixedBuildNumber`), `resolveAppVersion`, and
    platform formatters (`iosShortVersion`, `iosBundleVersion`,
    `androidVersionName`, `androidVersionCode`, `msixStoreVersion`,
    `msixSideloadVersion`).
  - `LocalizedNotes`, `ReleaseNotesSource` (`ChangelogReleaseNotes` reusing
    `xtask_kit`'s `changelogEntry`, `DirectoryReleaseNotes` supporting both
    flat `<locale>.txt` and Fastlane `<locale>/<fileName>`,
    `InlineReleaseNotes`), `loadReleaseNotes`, `validateReleaseNotes`, and
    `assertValidReleaseNotes` with Google Play (500), App Store (4000), and
    Microsoft Store (1500) limits.
  - `ShipHttpTransport`, streaming `DartIoShipHttpClient` with single total
    deadline and query-token redaction, `parseRetryAfter`, `sendWithRetry`, and
    bounded interruption-aware `pollUntil` / `cancellableDelay`.
- **Pure-Dart cryptography and ZIP:**
  - PEM and strict ASN.1 DER parser/encoder, `Rs256JwtSigner` and
    `Es256JwtSigner` (NIST P-256 with deterministic RFC 6979 nonces),
    `buildJwt`, `pbkdf2HmacSha256`, FIPS-197 AES-256, NIST SP 800-38D
    AES-256-GCM (`Aes256GcmCipher` with versioned `XSHP` envelope and
    constant-time tag verification), AES-256-CBC `FastlaneMatchCipher`
    (OpenSSL `Salted__` compatibility), and `generateSecurePassword`.
  - Pure-Dart `ZipReader` and `ZipWriter` supporting Store and raw Deflate,
    ZIP64, IEEE 802.3 CRC-32 validation, zip-slip traversal rejection, and
    bounded chunked inflation.
- **App Store Connect authentication (`AscApiKey`, `AscApiClient`):**
  - `.p8` key resolution and `0600` `AuthKey_<keyId>.p8` materialization,
    cached ES256 JWT minting (20-minute TTL, 60-second refresh leeway),
    same-origin host enforcement, and structured Apple `errors` parsing.
- **Apple (iOS and macOS):**
  - `withAppleSigning` ephemeral macOS keychain lifecycle with search-list
    restoration, expired provisioning-profile refusal, dual Xcode 16+ and legacy
    profile directory installation, and XML-escaped `buildExportOptionsPlist`.
  - `appleBuildIpa` / `buildIosIpa`, `codesignInsideOut` (deepest-first nested
    signing without `--deep`), `appleBuildMacosPkg` / `buildMacosMasPkg`,
    `appleBuildMacosDmg` / `buildMacosDmg`, `appleNotarize` / `notarizeMacos`
    (`notarytool` + `stapler` + optional `spctl`), and `verifyAppleArtifact`.
  - `appStoreUpload` / `uploadToAppStore` and `AppStoreConnectReleaseClient`
    for `xcrun altool` uploads, build-processing polling, TestFlight group and
    localization setup, and App Store release preparation.
- **Android and Google Play:**
  - `withAndroidSigning` ephemeral keystore materialization, `keytool`
    verification via `-storepass:env`, per-call environment injection, and
    optional scratch `key.properties` generation.
  - `androidBuildBundle` / `buildAndroidBundle`, `androidBuildApk` /
    `buildAndroidApk`, `packNativeDebugSymbols`, `verifyAndroidArtifact`, and
    `verifyAndroidSignature`.
  - `googlePlayUpload` / `uploadToGooglePlay` and `GooglePlayClient` with
    RS256 service-account and OIDC OAuth2 authentication, streaming resumable
    `.aab` upload, ProGuard and native debug symbols upload, track updates,
    `validateOnly`, and pre-commit edit cleanup.
- **Windows, Microsoft Store, and Direct GitHub Releases:**
  - `withWindowsSigning` (`PfxSigner` with ephemeral `CurrentUser\My` cert store
    import/cleanup, `AzureTrustedSigner`, `StoreThumbprintSigner`,
    `CustomSignCommand`), `signWindowsBinary`, `verifyWindowsSignature`, and
    `locateWindowsSdkTool`.
  - `windowsBuildMsix` / `buildWindowsMsix`, `generateAppxManifestXml`,
    `windowsBuildInstaller` / `buildWindowsInstaller` (Inno Setup and WiX v4+),
    and `verifyWindowsArtifact`.
  - `microsoftStoreUpload` / `uploadToMicrosoftStore` (`MicrosoftStoreClient`,
    `.msixupload` packaging, streaming Azure Blob upload, certification polling)
    and `microsoftStoreCliUpload` / `msstoreCliUpload`.
  - `directReleaseUpload` / `shipDirectRelease` and `generateSha256Sums` for
    cross-platform GitHub Releases with `SHA256SUMS.txt`.
- **Certificate vault and Apple provisioning:**
  - `CertVault`, `GitVaultBackend` / `withGitVault`, `MemoryVaultBackend`,
    `AppleProvisioningClient`, `generateRsaCsr`, `buildPkcs12`, and the
    `certsSync`, `certsCheck`, and `appleDevicesRegister` verbs.
