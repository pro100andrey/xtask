# Apple: iOS, macOS, Notarization, and App Store Connect

`xtask_ship` handles iOS and macOS signing, building, notarization, and App
Store Connect / TestFlight releases using Apple's native command-line tools on
macOS plus a pure-Dart ES256 App Store Connect REST API v1 client.

## Configuration & Authentication

- `AppleApp` describes an iOS (`ApplePlatform.ios`) or macOS
  (`ApplePlatform.macos`) target: `bundleId`, `teamId`, `exportMethod` (Xcode
  15.4+ values: `appStoreConnect` -> `app-store-connect`, `adHoc` -> `ad-hoc`,
  `development`, `enterprise`, `developerId` -> `developer-id`,
  `macApplication` -> `mac-application`), `ascApiKey`, `signing`, `projectDir`,
  `appleId`, `flavor`, `scheme`, and `workspace`.
- `AscApiKey.env()` reads `ASC_KEY_ID`, `ASC_ISSUER_ID`, and base64-encoded
  `ASC_KEY_P8_BASE64`. `AscApiClient` mints ES256 JWTs with deterministic RFC
  6979 nonces (`alg: ES256`, `exp = iat + 1200`, `aud: appstoreconnect-v1`),
  caches tokens until `< 60s` remain, enforces same-origin requests, and parses
  Apple `errors` arrays into concise `ShipHttpException` messages without
  leaking credentials.
- `AppVersion` supplies `iosShortVersion` (`Major.Minor.Patch`, stripping
  pre-release tags for `CFBundleShortVersionString`) and `iosBundleVersion`
  (`CFBundleVersion >= 1`).

## iOS IPA Builds (`appleBuildIpa`)

`appleBuildIpa` (`buildIosIpa`) runs inside `withAppleSigning` when
`app.signing` is configured, writes an XML-escaped `ExportOptions.plist`
(`buildExportOptionsPlist`) into scratch, and runs either:

- `flutter build ipa --release --export-options-plist=<path>` (default),
  forwarding `--build-name`, `--build-number`, `--flavor`, `--obfuscate`,
  `--split-debug-info`, `--dart-define`, and `--dart-define-from-file`; or
- `xcodebuild archive` followed by `xcodebuild -exportArchive` when
  `useXcodebuild: true`.

## macOS Builds & Inside-Out Code Signing

- **Inside-out signing (`codesignInsideOut`):** Walks a `.app` bundle and signs
  nested `.dylib`, `.so`, `.framework`, `.appex`, `.xpc`, and helper binaries
  **deepest-first** (never `--deep`), then signs the outer `.app` bundle with
  `--force --timestamp` and `--options runtime` when hardened runtime is
  enabled.
- **Mac App Store `.pkg` (`appleBuildMacosPkg` / `buildMacosMasPkg`):** Builds
  the macOS release app and packages it with
  `productbuild --component <app> /Applications --sign <installerIdentity>`.
- **Direct distribution `.dmg` / `.zip` (`appleBuildMacosDmg` /
  `buildMacosDmg`):** Signs the `.app` inside-out, creates either a signed
  `.dmg` via `hdiutil create` (optionally with an `/Applications` symlink) or a
  `.zip` via `ditto -c -k --keepParent` (`MacosArchiveFormat.dmg` /
  `MacosArchiveFormat.zip`).

## Notarization & Artifact Verification

- `appleNotarize` (`notarizeMacos`) submits the artifact via
  `xcrun notarytool submit <artifact> --wait --output-format json` using either
  a `0600` scratch `.p8` key (`NotarizationOptions.ascApiKey`) or a named
  keychain profile (`NotarizationOptions.keychainProfile`).
  - On `Invalid`, fetches `xcrun notarytool log <id>` so Apple's rejection
    reasons appear directly in the task log.
  - On `Accepted`, runs `xcrun stapler staple` + `xcrun stapler validate` (when
    `staple: true`) and optional `spctl --assess` (when `assess: true`). If
    notarization succeeded and stapling or assessment fails, returns
    `ExitCode.continuationFailed` (`4`).
- `verifyAppleArtifact` inspects `.ipa` archives using pure-Dart `ZipReader`,
  verifying `Payload/*.app/Info.plist` and `embedded.mobileprovision` (plus
  optional `expectedBundleId`, `expectedVersion`, and `codesign --verify`).

## App Store Connect & TestFlight Uploads (`appStoreUpload`)

`appStoreUpload` (`uploadToAppStore`) works for both iOS `.ipa` and macOS
`.pkg` artifacts:

1. **Pre-flight checks (`ExitCode.invalidFile` on failure):** Validates the
   artifact and any `TestFlightOptions.releaseNotes` /
   `AppStoreReleaseOptions.releaseNotes` against the 4,000-character App Store
   limit before uploading.
2. **Upload:** Materializes `AuthKey_<keyId>.p8` with mode `0600` in scratch
   and runs `xcrun altool --upload-package` (or `--upload-app`).
3. **Post-upload (`ExitCode.continuationFailed` on failure):** Uses
   `AppStoreConnectReleaseClient` to poll build processing (`PROCESSING` ->
   `VALID`) via `pollUntil`, configure TestFlight (`usesNonExemptEncryption`,
   `betaBuildLocalizations`, `betaGroups`, optional external Beta App Review),
   or prepare an App Store release (`appStoreVersions`, build attachment,
   `whatsNew`, optional phased release and `submitForReview` — `false` by
   default).

## Example `xtask.yaml`

```yaml
version: 1

secret-env:
  - ASC_KEY_P8_BASE64
  - APPLE_DIST_P12_BASE64
  - APPLE_DIST_P12_PASSWORD
  - APPLE_PROVISIONING_PROFILE_BASE64

tasks:
  build-macos-dmg:
    desc: build and inside-out sign macOS DMG
    platforms: [macos]
    do: build-macos-dmg

  notarize-macos:
    desc: notarize and staple macOS DMG
    platforms: [macos]
    needs: [build-macos-dmg]
    do: notarize-macos

  build-ios:
    desc: build signed iOS IPA
    platforms: [macos]
    do: build-ios

  upload-testflight:
    desc: upload IPA to App Store Connect and distribute to TestFlight
    platforms: [macos]
    needs: [build-ios]
    do: upload-testflight
```
