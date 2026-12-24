# Apple: iOS, macOS, notarization and App Store Connect

The Apple verbs run Apple's own tools — `xcodebuild`, `codesign`,
`productbuild`, `notarytool`, `altool` — and talk to the App Store Connect API
directly. Everything that builds, signs or uploads needs a Mac with Xcode; on
any other machine the verb refuses with `2` before it starts.

## Before the first run

### An App Store Connect API key

Uploading, TestFlight, App Store releases, notarization with a key, and the
certificate verbs all sign in with one API key.

1. In App Store Connect, open **Users and Access → Integrations → App Store
   Connect API**, and generate a team key. **App Manager** is enough for
   uploads, TestFlight and releases; give it **Admin** if `certsSync` is to
   create certificates and profiles.
2. Download the `.p8`. Apple lets you download it once.
3. Note the **Key ID** from the key's row and the **Issuer ID** above the
   list.
4. Store the three as CI secrets. `AscApiKey.env()` reads them from
   `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_P8_BASE64`, the last being the
   `.p8` base64-encoded (`base64 -i AuthKey_XXXX.p8` on macOS, `base64 -w0` on
   Linux).

### The signing certificate and profile

`AppleSigningConfig` takes the distribution certificate as a `.p12` with its
password, and the provisioning profiles. Export the certificate from Keychain
Access (**My Certificates**, right-click, **Export**), download the profile
from the developer portal, and store both base64-encoded. Or let `certsSync`
keep them and export them for the build, see
[signing-and-certs.md](signing-and-certs.md#sync-then-build).

```dart
const iosApp = AppleApp(
  bundleId: 'com.example.myapp',
  teamId: 'ABCDE12345',
  platform: ApplePlatform.ios,
  ascApiKey: AscApiKey.env(),
  signing: AppleSigningConfig(
    certificateP12: EnvSecret(
      'APPLE_DIST_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    certificatePassword: EnvSecret('APPLE_DIST_P12_PASSWORD'),
    provisioningProfiles: [
      EnvSecret(
        'APPLE_PROVISIONING_PROFILE_BASE64',
        encoding: SecretEncoding.base64,
      ),
    ],
  ),
);
```

`AppleApp.exportMethod` is the distribution the build is for:
`appStoreConnect` (the default), `adHoc`, `development`, `enterprise`, or, on
macOS, `developerId` and `macApplication`. They are written to
`ExportOptions.plist` under the names Xcode 15.4 introduced —
`app-store-connect`, `release-testing` for ad hoc, `debugging` for
development — so the build needs Xcode 15.4 or later.

## iOS

`appleBuildIpa` builds a signed `.ipa` inside a signing session (see
[signing-and-certs.md](signing-and-certs.md#signing-sessions)): it writes the
`ExportOptions.plist` from the config and runs `flutter build ipa`.

The version comes from `pubspec.yaml`, or from `version:`; the build number
from there too, or from `buildNumber:` — `EnvBuildNumber('GITHUB_RUN_NUMBER')`
gives every CI run a new one, which App Store Connect requires. Flavor, entry
point, dart defines and obfuscation go in `options:` (see
[build options](../README.md#build-options)) and are passed to `flutter`. A
flavor names an Xcode scheme, so `prod-free` will do.

With `buildMethod: XcodebuildArchive()` it runs `xcodebuild archive` and
`-exportArchive` instead, for a project whose signing `flutter build ipa` does
not handle. It first runs `flutter build ios --config-only` with the version
and the options, so that the archive is built with them. Flutter looks for an
Xcode scheme named after the flavor, or `Runner` without one;
`AppleApp.scheme` names another, held to the same rule as a flavor. The
`configuration`, `archivePath` and `exportPath` are settings of that method,
and its `extraArgs` go to `xcodebuild archive`, while `options.extraArgs`
still go to `flutter`.

What `ExportOptions.plist` says goes in `export: IosExportOptions(…)`;
`signingStyle: AppleSigningStyle.automatic` there lets Xcode manage the
profiles, using the API key. With manual signing the archive step passes
`DEVELOPMENT_TEAM` when `signing:` is configured and otherwise signs as the
Xcode project is set up — the config mainly shapes the export — so the Runner
target has to be set up for manual signing in Xcode first.

## macOS

`appleBuildMacosPkg` builds a `.pkg` for the Mac App Store;
`appleBuildMacosArchive` a `.dmg` or `.zip` for distributing yourself, which
then needs notarizing. Both build the app with `flutter build macos`, then
sign it. How the app is come by and signed goes in
`sign: MacosSignOptions(…)`, for either verb: `appBundlePath` and
`skipBuild: true` to pack what is already built, `signingIdentity`,
`entitlementsPath`, `nestedEntitlements` and `hardenedRuntime`. The `.pkg`
also needs an `installerIdentity` and signs the app only when an identity is
known; the `.dmg` and `.zip` need a `signingIdentity`. Both come from
`AppleApp.signing` when not given.

The app is signed from the inside out, never with `codesign --deep`: every
Mach-O binary, framework version, XPC service, app extension and helper app
is signed first, deepest first, then the bundle around them. Nested bundles
keep the entitlements they were built with unless `nestedEntitlements` names
a replacement; the app keeps its own unless `entitlementsPath` is given.
Hardened runtime is on unless `hardenedRuntime: false`, which notarization
will not accept.

The Mac App Store `.pkg` is signed with an installer certificate
(**Mac Installer Distribution**), given as `installerCertificateP12` and
`installerCertificatePassword` beside the application certificate.

## Notarization

`appleNotarize` sends an artifact to Apple's notary service with `notarytool`,
waits for the verdict, staples the ticket to it and checks the staple. It
signs in with the API key, or with a `keychainProfile` already stored on the
machine.

A `.dmg` or `.pkg` is notarized and stapled as it is. A `.zip` cannot be
stapled; notarize the `.zip`, and give the `.app` it came from as
`stapleTargetPath`. A bare `.app` cannot be sent at all — zip it first.

When Apple rejects the artifact, Apple's log of the reasons is printed. When
Apple accepts it and stapling then fails, the verb answers `4`: the artifact
is notarized, and only the staple needs another try. Apple's ticket takes a
moment to reach the stapler, so a "ticket not found" is retried a few times
before it counts as a failure.

## App Store Connect

`appStoreUpload` uploads an `.ipa` or `.pkg` with `altool`, then waits for App
Store Connect to finish processing the build, and does what was asked with it.
The app it uploads to is `AppleApp.appleId`; without one, when there is
something to do after the upload, it is the app whose bundle ID is exactly
`bundleId`, and if there is none it refuses with `2` before uploading.

With `waitForProcessing: false` in the options it still waits for the build to
be listed, which takes a while after an upload, but not for processing to
finish. A step Apple only allows on a processed build can then be refused,
which answers `4`.

- **`testFlight:`** sets the "What to Test" notes, adds the build to the
  `betaGroups` (by name or ID; one that does not exist refuses), and with
  `distributeExternal: true` submits it for Beta App Review.
- **`appStoreRelease:`** prepares the release: the App Store version with this
  version string (an existing one, or a draft still in "Prepare for
  Submission", or a new one), the build attached, the "What's New" notes, a
  phased release if asked, and with `submitForReview: true` the submission
  for review. A version that was rejected is not renamed; a review submission
  already running for another version refuses with `1`.
  - Run it again after a run that got as far as the submission and it picks
    up where that stopped: a version already "Ready for Review" is reused, not
    created a second time, and one already waiting for review or in review
    with this build is reported as submitted and left alone. With a different
    build it refuses and tells you which.
  - After the version is attached to the submission it waits (up to about two
    and a half minutes, `readyForReviewWaits`) for App Store Connect to call
    it "Ready for Review", then submits. If that does not happen in time it
    logs so and submits anyway.
  - A 409 from App Store Connect shows its associated errors in the message,
    for example an unfulfilled compliance requirement.
  - The very first version of an app takes no "What's New": Apple rejects it.
    It is skipped, and the log says so.
- **`validateOnly: true`** asks `altool` to validate the artifact and uploads
  nothing.

Before the upload, release notes are checked against the App Store's
4,000-character limit, and the version and the artifact's type against the
platform; either refuses with `2`. The notes are read then, once: a file
changed or removed during the upload does not change what is published.

Once the upload has happened, it cannot be repeated: App Store Connect
refuses a build number it has seen. Every failure after it answers `4`, and
the message says what is left to do. A run stopped during the upload says to
check App Store Connect for the build, and a review submission that gets no
answer answers `4` too: check its state there before running again.

### Export compliance

Review and external testing need an answer to the encryption question. Give it
once, in `Info.plist`, as `ITSAppUsesNonExemptEncryption`; that is what Apple
reads, and it costs no extra step. Or set `usesNonExemptEncryption` in
`testFlight:` or `appStoreRelease:` (the same value in both, or it refuses
with `2`). xtask never answers "no encryption" for you.

- With `submitForReview: true` or `distributeExternal: true`, an `.ipa`
  whose `Info.plist` has no `ITSAppUsesNonExemptEncryption` and no option
  refuses with `2`, before anything is uploaded. A `.pkg` is not opened
  before the upload, so the same gap shows up after processing, as `4`.
- After processing, an answer on the build stands. An option is sent only to a
  build that has none, and then xtask waits until App Store Connect no longer
  reports the build as missing compliance. When the option disagrees with the
  build, the log says the build's answer was kept.
- Without waiting for processing (`waitForProcessing: false`), a build App
  Store Connect is still processing has not taken its `Info.plist` answer yet,
  so a missing one is not held against it; the log says it was not checked.

## Example

```dart
'build-dmg': appleBuildMacosArchive(
  macApp,
  outputPath: 'build/MyApp.dmg',
  buildNumber: const EnvBuildNumber('GITHUB_RUN_NUMBER'),
),
'notarize-dmg': appleNotarize(
  'build/MyApp.dmg',
  const NotarizationOptions(ascApiKey: AscApiKey.env()),
),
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
    usesNonExemptEncryption: false,
  ),
),
```

```yaml
version: 1

secret-env:
  - ASC_KEY_P8_BASE64
  - APPLE_DIST_P12_BASE64
  - APPLE_DIST_P12_PASSWORD
  - APPLE_PROVISIONING_PROFILE_BASE64

tasks:
  build-dmg:
    desc: build and sign the macOS app as a DMG
    platforms: [macos]
    do: build-dmg

  notarize-dmg:
    desc: notarize and staple the DMG
    platforms: [macos]
    needs: [build-dmg]
    do: notarize-dmg

  build-ipa:
    desc: build a signed release iOS IPA
    platforms: [macos]
    do: build-ipa

  ship-ios:
    desc: upload the IPA and hand it to TestFlight testers
    platforms: [macos]
    needs: [build-ipa]
    do: ship-ios
```
