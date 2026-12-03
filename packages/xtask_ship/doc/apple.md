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
  6979 nonces (`alg: ES256`, `exp = iat + 1080`, `aud: appstoreconnect-v1`),
  caches tokens until `< 60s` remain, enforces same-origin requests, supports
  paginated `getPaginated` queries, and parses Apple `errors` arrays into
  concise `ShipHttpException` messages without leaking credentials.
- `AppleSigningConfig` installs `certificateP12` (plus optional
  `installerCertificateP12` / `installerCertificatePassword` for a separate
  `Mac Installer Distribution` certificate when signing Mac App Store `.pkg`
  installers, and optional `wwdrCertificates`) into an ephemeral macOS keychain
  with `-T` access for `codesign`, `security`, `productsign`, `productbuild`,
  and `pkgbuild`. Provisioning profiles are decoded via `security cms -D` and
  parsed directly in pure Dart (handling `<date>` and `<data>` elements that
  `plutil -convert json` rejects). Keychain search-list restoration and
  ephemeral keychain deletion run unconditionally in `finally`, including on
  `Ctrl-C` / `SIGTERM` interruption.
- `AppVersion` supplies `iosShortVersion` (`Major.Minor.Patch`, stripping
  pre-release tags for `CFBundleShortVersionString`) and `iosBundleVersion`
  (`CFBundleVersion >= 1`).

## iOS IPA Builds (`appleBuildIpa`)

`appleBuildIpa` (`buildIosIpa`) runs inside `withAppleSigning` when
`app.signing` is configured, writes an XML-escaped `ExportOptions.plist`
(`buildExportOptionsPlist`, always emitting `destination: export`, omitting
manual-only keys when `signingStyle` is `automatic`, and failing pre-flight
with `ExitCode.invalidFile` if `signingStyle` is `manual` without provisioning
profiles) into scratch, and runs either:

- `flutter build ipa --release --export-options-plist=<path>` (default),
  forwarding `--build-name`, `--build-number`, `--flavor`, `--obfuscate`,
  `--split-debug-info`, `--dart-define`, and `--dart-define-from-file`; or
- `xcodebuild archive` followed by `xcodebuild -exportArchive` when
  `useXcodebuild: true` (passing `-allowProvisioningUpdates` and API-key
  authentication flags when `signingStyle` is `automatic`).

## macOS Builds & Inside-Out Code Signing

- **Inside-out signing (`codesignInsideOut`):** Walks a `.app` bundle with
  `followLinks: false`, detects Mach-O and Universal binaries by inspecting
  their 4-byte magic header (ignoring shell scripts, `.pak`, `.DS_Store`, and
  resource files), resolves each bundle's main executable from `Info.plist`
  (`CFBundleExecutable`), signs non-symlink framework `Versions/<ver>`
  subdirectories before their `.framework` wrapper, skips resource-only
  `*.bundle` directories, and signs nested binaries and sub-bundles
  **deepest-first** (never `--deep`). Nested `.appex`, `.xpc`, and `.app`
  bundles preserve their existing entitlements via
  `--preserve-metadata=entitlements` unless an explicit override is supplied in
  `nestedEntitlements`. Finally signs the outer `.app` bundle with
  `--force --timestamp` and `--options runtime` when hardened runtime is
  enabled.
- **Mac App Store `.pkg` (`appleBuildMacosPkg` / `buildMacosMasPkg`):** Builds
  the macOS release app (locating `build/macos/Build/Products/Release-<flavor>`
  when a flavor is configured), signs it inside-out, and packages it with
  `productbuild --component <app> /Applications --sign <installerIdentity>`.
- **Direct distribution `.dmg` / `.zip` (`appleBuildMacosDmg` /
  `buildMacosDmg`):** Signs the `.app` inside-out, creates either a signed
  `.dmg` (validating pre-flight that `outputPath` ends with `.dmg`) via
  `hdiutil create` (optionally with an `/Applications` symlink) or a `.zip` via
  `ditto -c -k --keepParent` (`MacosArchiveFormat.dmg` /
  `MacosArchiveFormat.zip`).

## Notarization & Artifact Verification

- `appleNotarize` (`notarizeMacos`) submits the artifact via
  `xcrun notarytool submit <artifact> --wait --output-format json` using either
  a `0600` scratch `.p8` key (`NotarizationOptions.ascApiKey`) or a named
  keychain profile (`NotarizationOptions.keychainProfile`).
  - When notarizing a `.zip` archive with `staple: true` or `assess: true`,
    pass `stapleTargetPath` pointing to the `.app` bundle (or set
    `staple: false, assess: false`); attempting to staple or assess a `.zip`
    directly fails pre-flight with `ExitCode.invalidFile`.
  - On `Invalid`, logs `statusSummary` and fetches `xcrun notarytool log <id>`
    so Apple's rejection reasons appear directly in the task log.
  - On `Accepted`, runs `xcrun stapler staple` (with bounded retries on exit
    code `65` while CloudKit tickets propagate) + `xcrun stapler validate`
    (when `staple: true`) and optional `spctl --assess` (when `assess: true`).
    If notarization succeeded and any subsequent stapling or assessment step
    fails or throws, returns `ExitCode.continuationFailed` (`4`).
- `verifyAppleArtifact` inspects `.ipa` archives using pure-Dart `ZipReader`,
  verifying `Payload/*.app/Info.plist` (both UTF-8 XML and binary `bplist00`
  via pure-Dart plist parsing) and `embedded.mobileprovision`, strictly
  enforcing `expectedBundleId` and `expectedVersion` when requested, and
  running `codesign --verify --deep --strict --verbose=2` on `.app` bundles
  (including `.app` bundles extracted via `ditto -x -k` from `.ipa` and `.zip`
  archives) when `checkCodesign: true`.

## App Store Connect & TestFlight Uploads (`appStoreUpload`)

`appStoreUpload` (`uploadToAppStore`) works for both iOS `.ipa` and macOS
`.pkg` artifacts:

1. **Pre-flight checks (`ExitCode.invalidFile` on failure):** Validates the
   artifact and (unless `validateOnly: true`) any
   `TestFlightOptions.releaseNotes` / `AppStoreReleaseOptions.releaseNotes`
   against the 4,000-character App Store limit before uploading.
2. **Upload / Validate:** Materializes `AuthKey_<keyId>.p8` with mode `0600` in
   scratch and runs `xcrun altool --upload-package` (or `--upload-app`), or
   `xcrun altool --validate-app` when `validateOnly: true`.
3. **Post-upload (`ExitCode.continuationFailed` on failure):** Uses
   `AppStoreConnectReleaseClient` to poll platform-filtered build processing
   (`PROCESSING` -> `VALID`) via `pollUntil`, configure TestFlight
   (`usesNonExemptEncryption`, paginated `betaBuildLocalizations` and
   `betaGroups`, idempotent external Beta App Review), or prepare an App Store
   release (reusing or `PATCH`ing an existing editable `appStoreVersions`
   record, build attachment, `INACTIVE` phased release when enabled and not yet
   present, paginated `whatsNew` updates, and idempotent `reviewSubmissions`
   when `submitForReview: true` — `false` by default).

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
