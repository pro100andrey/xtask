# xtask_ship

Fastlane-style release, signing, certificate, build, and store-upload verbs
and primitives for [`xtask`](https://pub.dev/packages/xtask) across iOS, macOS,
Android, and Windows.

No Ruby runtime, no shell wrappers, and no credentials written into the
repository tree: every target is configured as typed Dart data, secrets are
resolved at execution time into `0600` scratch files or per-call child
environments, and every upload honors `xtask`'s 5-exit-code contract.

## Verbs

| Verb | What it does | Details |
| --- | --- | --- |
| `appleBuildIpa` | Builds and exports a signed iOS `.ipa` inside an ephemeral macOS keychain (`flutter build ipa` or `xcodebuild`). | [doc/apple.md](doc/apple.md) |
| `appleBuildMacosPkg` | Builds and signs a Mac App Store `.pkg` installer with `productbuild`. | [doc/apple.md](doc/apple.md) |
| `appleBuildMacosDmg` | Signs a macOS `.app` inside-out and packages a signed `.dmg` or `.zip` for direct distribution. | [doc/apple.md](doc/apple.md) |
| `appleNotarize` | Submits a macOS artifact to `xcrun notarytool`, staples with `xcrun stapler`, and optionally runs `spctl --assess`. | [doc/apple.md](doc/apple.md) |
| `appStoreUpload` | Uploads an iOS `.ipa` or macOS `.pkg` to App Store Connect via `xcrun altool`, then polls processing and configures TestFlight or an App Store release. | [doc/apple.md](doc/apple.md) |
| `androidBuildBundle`, `androidBuildApk` | Builds a release `.aab` or `.apk` with ephemeral keystore materialization and per-call environment injection. | [doc/android.md](doc/android.md) |
| `googlePlayUpload` | Uploads an `.aab` (plus optional mapping and native debug symbols) to Google Play Developer API v3 with resumable streaming and transactional edits. | [doc/android.md](doc/android.md) |
| `windowsBuildMsix` | Generates `AppxManifest.xml` (4-part Store or sideload version) and packages an `.msix` via `MakeAppx.exe` or `dart run msix:create`. | [doc/windows.md](doc/windows.md) |
| `windowsBuildInstaller` | Compiles and Authenticode-signs an Inno Setup (`.exe`) or WiX v4+ (`.msi`) installer. | [doc/windows.md](doc/windows.md) |
| `microsoftStoreUpload`, `microsoftStoreCliUpload` | Submits an `.msix`/`.msixupload` to Microsoft Store Partner Center via REST API + Azure Blob streaming or `msstore` CLI. | [doc/windows.md](doc/windows.md) |
| `directReleaseUpload` | Generates `SHA256SUMS.txt` and publishes release assets to a GitHub Release via `gh`. | [doc/windows.md](doc/windows.md#direct-github-releases) |
| `certsSync`, `certsCheck`, `appleDevicesRegister` | Manages an encrypted git certificate vault (`AES-256-GCM` + `fastlane match` read/write compatibility), audits expirations, and registers Apple test devices. | [doc/signing-and-certs.md](doc/signing-and-certs.md) |

### Composable Helpers

- **Secrets & host seams:** `SecretSource` (`EnvSecret`, `FileSecret` with
  git-tracked refusal, `InlineSecret`), `resolveSecretBytes`,
  `resolveSecretString`, `materializeSecretFile` (`0600` on POSIX),
  `emitCiMask`, `ShipHost`, `ShipException`.
- **Versioning & release notes:** `AppVersion`, `resolveAppVersion`,
  `BuildNumberSource` (`PubspecBuildNumber`, `EnvBuildNumber`,
  `GitCommitCountBuildNumber`, `FixedBuildNumber`), `LocalizedNotes`,
  `ReleaseNotesSource` (`ChangelogReleaseNotes`, `DirectoryReleaseNotes`,
  `InlineReleaseNotes`), `loadReleaseNotes`, `validateReleaseNotes`.
- **HTTP & polling:** `ShipHttpTransport`, `DartIoShipHttpClient` (streaming
  uploads with single total deadline and query-token redaction),
  `sendWithRetry`, `pollUntil`, `cancellableDelay`.
- **Pure-Dart crypto, plist & ZIP:** `Rs256JwtSigner`, `Es256JwtSigner` (NIST
  P-256 with RFC 6979 deterministic nonces), `buildJwt`, `Aes256GcmCipher`,
  `FastlaneMatchCipher`, `FastlaneMatchV2Cipher`, `pbkdf2HmacSha256`,
  `generateSecurePassword`, `parsePlistBytes` / `parsePlistXml` /
  `parseBinaryPlist` (XML + binary `bplist00`), and `ZipReader` / `ZipWriter`
  (ZIP64, random-access file reads, streaming stored writer, zip-slip and
  zip-bomb safe).
- **Store & signing building blocks:** `AscApiClient` (with `getPaginated`),
  `withAppleSigning`, `parseProvisioningProfilePlist`, `codesignInsideOut`,
  `verifyAppleArtifact`, `withAndroidSigning`, `packNativeDebugSymbols`,
  `verifyAndroidArtifact`, `withWindowsSigning`, `signWindowsBinary`,
  `CertVault`, `AppleProvisioningClient`.

## Quick Start

Register release verbs in `bin/xtask.dart`:

```dart
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const iosApp = AppleApp(
  bundleId: 'com.example.myapp',
  teamId: 'ABCDE12345',
  platform: ApplePlatform.ios,
  appleId: '1234567890',
  ascApiKey: AscApiKey.env(),
  signing: AppleSigningConfig(
    certificateP12: EnvSecret(
      'APPLE_DIST_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    certificatePassword: EnvSecret('APPLE_DIST_P12_PASSWORD'),
    provisioningProfiles: [
      EnvSecret('APPLE_PROVISIONING_PROFILE_BASE64', encoding: SecretEncoding.base64),
    ],
  ),
);

const androidApp = AndroidApp(
  packageName: 'com.example.myapp',
  keystore: AndroidKeystoreConfig.env(),
);

const playTarget = GooglePlayTarget(
  packageName: 'com.example.myapp',
  auth: ServiceAccountPlayAuth.env(),
  track: PlayTrack.internal,
  releaseNotes: ChangelogReleaseNotes(),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'build-ipa': appleBuildIpa(
        iosApp,
        buildNumber: const EnvBuildNumber('GITHUB_RUN_NUMBER'),
      ),
      'ship-ios': appStoreUpload(
        iosApp,
        artifactPath: 'build/ios/ipa/myapp.ipa',
        testFlight: const TestFlightOptions(
          betaGroups: ['Internal Testers'],
          releaseNotes: ChangelogReleaseNotes(),
        ),
      ),
      'build-aab': androidBuildBundle(
        androidApp,
        buildNumber: const EnvBuildNumber('GITHUB_RUN_NUMBER'),
      ),
      'ship-android': googlePlayUpload(
        target: playTarget,
        bundlePath: 'build/app/outputs/bundle/release/app-release.aab',
      ),
    },
  );
}
```

Declare the tasks and `secret-env:` in `xtask.yaml`:

```yaml
version: 1

secret-env:
  - ASC_KEY_P8_BASE64
  - APPLE_DIST_P12_BASE64
  - APPLE_DIST_P12_PASSWORD
  - APPLE_PROVISIONING_PROFILE_BASE64
  - ANDROID_KEYSTORE_BASE64
  - ANDROID_KEYSTORE_PASSWORD
  - ANDROID_KEY_PASSWORD
  - GOOGLE_PLAY_SERVICE_ACCOUNT_JSON

tasks:
  build-ipa:
    desc: build a signed release iOS IPA
    platforms: [macos]
    do: build-ipa

  ship-ios:
    desc: upload iOS IPA to TestFlight
    platforms: [macos]
    needs: [build-ipa]
    do: ship-ios

  build-aab:
    desc: build a signed release Android App Bundle
    do: build-aab

  ship-android:
    desc: upload Android App Bundle to Google Play internal track
    needs: [build-aab]
    do: ship-android
```

## Exit-Code Contract

`xtask_ship` preserves `xtask`'s five exit codes across every verb:

| Code | Constant | Meaning in `xtask_ship` |
| --- | --- | --- |
| `0` | `ExitCode.success` | Everything requested succeeded. |
| `1` | `ExitCode.taskFailed` | A build, signing step, store API call, or audit check failed before irreversible upload (or the run was interrupted). |
| `2` | `ExitCode.invalidFile` | Pre-flight refusal before work begins: missing secret env var, git-tracked secret file, expired profile, oversized release notes, invalid version or artifact. |
| `3` | `ExitCode.missingTool` | A required native tool (`flutter`, `xcodebuild`, `xcrun`, `security`, `keytool`, `signtool`, `MakeAppx`, `gh`, `git`, `openssl`) is not installed. |
| `4` | `ExitCode.continuationFailed` | The irreversible step succeeded (store upload, notarization acceptance, edit commit, or tag/release creation) and a follow-up step (polling, stapling, TestFlight setup, or `onCommitted` hook) failed. Do not blindly re-upload the same build number. |

## Guides

- [Signing, Secrets, and Certificate Vault](doc/signing-and-certs.md)
- [Apple: iOS, macOS, Notarization, and App Store Connect](doc/apple.md)
- [Android: Keystores, AAB/APK, and Google Play](doc/android.md)
- [Windows: Authenticode, MSIX/Installers, Microsoft Store, and Direct Releases](doc/windows.md)

## License

MIT — see [LICENSE](LICENSE).
