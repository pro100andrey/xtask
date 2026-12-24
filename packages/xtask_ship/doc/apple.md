# Apple: iOS, macOS, notarization and App Store Connect

The Apple verbs run Apple's own tools — `xcodebuild`, `codesign`,
`productbuild`, `notarytool`, `altool` — and talk to the App Store Connect API
directly. Everything that builds, signs or uploads needs a Mac with Xcode; on
any other machine the verb refuses with `2` before it starts.

## Before the first run

You need a membership of the Apple Developer Program, a Mac with Xcode 15.4 or
later, and for anything uploaded an app record in App Store Connect with the
app's bundle identifier.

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

`AppleSigningConfig` takes a certificate as a `.p12` with its password, and
the provisioning profiles. Export a certificate from Keychain Access (**My
Certificates**, right-click, **Export**), download the profile from the
developer portal, and store both base64-encoded. Or let `certsSync` keep them
and export them for the build, see
[signing-and-certs.md](signing-and-certs.md#sync-then-build).

The [example](#example) has one `AppleApp` per distribution:

| For | Certificate | Secrets |
| --- | --- | --- |
| iOS, App Store and TestFlight | Apple Distribution, with an App Store provisioning profile | `APPLE_DIST_P12_BASE64`, `APPLE_DIST_P12_PASSWORD`, `APPLE_PROVISIONING_PROFILE_BASE64` |
| Mac App Store | Apple Distribution and Mac Installer Distribution, with a Mac App Store provisioning profile | `APPLE_DIST_P12_*`, `APPLE_INSTALLER_P12_BASE64`, `APPLE_INSTALLER_P12_PASSWORD`, `APPLE_MAC_PROVISIONING_PROFILE_BASE64` |
| A `.dmg` or `.zip` of your own | [Developer ID Application](https://developer.apple.com/help/account/certificates/create-developer-id-certificates), which the Account Holder creates | `APPLE_DEVELOPER_ID_P12_BASE64`, `APPLE_DEVELOPER_ID_P12_PASSWORD` |

The verbs take the signing identity as written in `signingIdentity` and
`installerIdentity`; they do not read it from the `.p12`. `security
find-identity -v` lists the identities of a Mac that has the certificates.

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

### The provisioning profile of a `.pkg`

TestFlight [always requires a profile](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles);
the App Store itself only for an app that claims an entitlement a profile has
to authorize. Before signing, `appleBuildMacosPkg` writes into the app, as
`Contents/embedded.provisionprofile`, the profile of
`AppleSigningConfig.provisioningProfiles` that fits it: a Mac App Store
distribution profile of the team and the bundle identifier, a wildcard
included, and not expired. One for the exact identifier goes before a
wildcard. App extensions and helper `.app` bundles inside the app get the
profile that fits their own identifier in the same way; XPC services and
frameworks get none. Profiles that are given and none of which fits the app
refuse with `2` before the build.

Without a profile of your own, the one Xcode embedded stays. That is often a
development profile, which TestFlight does not take, and the log says so, as
it does when there is no profile at all.

The signature of a bundle with a profile has to name the app and the team, so
`com.apple.application-identifier` and
`com.apple.developer.team-identifier` are added, from the profile, to the
entitlements it is signed with when they are not there. The file of
`entitlementsPath` or `nestedEntitlements` is not changed, and one that names
another app or team is refused with `2`. The log says what was added.

A `.dmg` or `.zip` is signed as before: `appleBuildMacosArchive` puts no
profile into the app. If yours needs a Developer ID profile, for an entitlement
that has to be authorized, have Xcode embed it.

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
something to do after the upload, or with `skipUploadIfPresent: true`, it is
the app whose bundle ID is exactly `bundleId`, and if there is none it refuses
with `2` before uploading.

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
  - A version that is already "Ready for Review" is reused, not created a
    second time. One already submitted with this build (waiting for review, in
    review, approved or released) is reported and left alone; with another
    build the step refuses and names it. A version Apple or you took out of
    review is submitted again when `submitForReview` is on.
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

### Running it again

With `skipUploadIfPresent: true`, `appStoreUpload` first asks App Store Connect
for a build of this app, platform, version and build number. If it has one,
nothing is uploaded and the TestFlight and release steps are taken for it, so a
run that stopped after the upload is finished by running it again, and the
setting can stay on in a CI job that is re-run. If it has none, the upload
happens as usual. It is off by default, because the build in App Store Connect
cannot be compared with the file: the file is checked as before, and the log
says that the uploaded build was used.

What a second run finds:

- A build still processing is waited for, as after an upload.
- A build Apple marked `INVALID` or `FAILED` refuses with `2`: that build
  number is spent, so build with a higher one. An expired build refuses the
  same way when `testFlight:` is set; a release alone goes on, and Apple
  decides.
- Notes are written over, a phased release, a Beta App Review submission and a
  review submission that exist already are not made again, and the beta groups
  are added once more.
- A build uploaded moments ago may not be listed yet. The upload is then tried,
  `altool` refuses it as already uploaded, and the run answers `1`: run it
  again in a few minutes.

Without `testFlight:` and `appStoreRelease:` there is nothing to take up, and
the setting only skips the upload of a build that is there. With
`validateOnly: true` it does nothing.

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

`bin/xtask.dart`. Replace the team, the bundle identifier and the identities
with your own; the beta group `Internal Testers` has to exist in App Store
Connect.

```dart
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const teamId = 'ABCDE12345';
const bundleId = 'com.example.myapp';
const apiKey = AscApiKey.env();

/// Every CI run gets a build number of its own.
const buildNumber = EnvBuildNumber('GITHUB_RUN_NUMBER');

const iosApp = AppleApp(
  bundleId: bundleId,
  teamId: teamId,
  platform: ApplePlatform.ios,
  ascApiKey: apiKey,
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

/// The macOS app as the Mac App Store takes it.
const macStoreApp = AppleApp(
  bundleId: bundleId,
  teamId: teamId,
  platform: ApplePlatform.macos,
  ascApiKey: apiKey,
  signing: AppleSigningConfig(
    certificateP12: EnvSecret(
      'APPLE_DIST_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    certificatePassword: EnvSecret('APPLE_DIST_P12_PASSWORD'),
    signingIdentity: 'Apple Distribution: Example Inc (ABCDE12345)',
    installerCertificateP12: EnvSecret(
      'APPLE_INSTALLER_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    installerCertificatePassword: EnvSecret('APPLE_INSTALLER_P12_PASSWORD'),
    installerIdentity:
        '3rd Party Mac Developer Installer: Example Inc (ABCDE12345)',
    provisioningProfiles: [
      EnvSecret(
        'APPLE_MAC_PROVISIONING_PROFILE_BASE64',
        encoding: SecretEncoding.base64,
      ),
    ],
  ),
);

/// The macOS app as you distribute it yourself.
const macDirectApp = AppleApp(
  bundleId: bundleId,
  teamId: teamId,
  platform: ApplePlatform.macos,
  exportMethod: AppleExportMethod.developerId,
  signing: AppleSigningConfig(
    certificateP12: EnvSecret(
      'APPLE_DEVELOPER_ID_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    certificatePassword: EnvSecret('APPLE_DEVELOPER_ID_P12_PASSWORD'),
    signingIdentity: 'Developer ID Application: Example Inc (ABCDE12345)',
  ),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'build-ipa': appleBuildIpa(iosApp, buildNumber: buildNumber),
      'testflight': appStoreUpload(
        iosApp,
        artifactPath: 'build/ios/ipa/myapp.ipa',
        buildNumber: buildNumber,
        testFlight: const TestFlightOptions(
          betaGroups: ['Internal Testers'],
          releaseNotes: ChangelogReleaseNotes(),
          // The app owner's answer about encryption, not a default:
          // see "Export compliance" in doc/apple.md.
          usesNonExemptEncryption: false,
        ),
      ),
      'release-ios': appStoreUpload(
        iosApp,
        artifactPath: 'build/ios/ipa/myapp.ipa',
        buildNumber: buildNumber,
        appStoreRelease: const AppStoreReleaseOptions(
          releaseNotes: ChangelogReleaseNotes(),
          submitForReview: true,
          phasedRelease: true,
          // The app owner's answer about encryption, not a default:
          // see "Export compliance" in doc/apple.md.
          usesNonExemptEncryption: false,
        ),
      ),
      'build-pkg': appleBuildMacosPkg(
        macStoreApp,
        outputPkgPath: 'build/MyApp.pkg',
        buildNumber: buildNumber,
      ),
      'build-dmg': appleBuildMacosArchive(
        macDirectApp,
        outputPath: 'build/MyApp.dmg',
        buildNumber: buildNumber,
      ),
      'notarize-dmg': appleNotarize(
        'build/MyApp.dmg',
        const NotarizationOptions(ascApiKey: apiKey),
      ),
    },
  );
}
```

`xtask.yaml`:

```yaml
version: 1

secret-env:
  - ASC_KEY_P8_BASE64
  - APPLE_DIST_P12_BASE64
  - APPLE_DIST_P12_PASSWORD
  - APPLE_PROVISIONING_PROFILE_BASE64
  - APPLE_MAC_PROVISIONING_PROFILE_BASE64
  - APPLE_INSTALLER_P12_BASE64
  - APPLE_INSTALLER_P12_PASSWORD
  - APPLE_DEVELOPER_ID_P12_BASE64
  - APPLE_DEVELOPER_ID_P12_PASSWORD

tasks:
  build-ipa:
    desc: build a signed release iOS IPA
    platforms: [macos]
    do: build-ipa

  testflight:
    desc: upload the IPA and hand it to TestFlight testers
    platforms: [macos]
    needs: [build-ipa]
    do: testflight

  release-ios:
    desc: upload the IPA and submit it for App Store review
    platforms: [macos]
    needs: [build-ipa]
    do: release-ios

  build-pkg:
    desc: build and sign the macOS app for the Mac App Store
    platforms: [macos]
    do: build-pkg

  build-dmg:
    desc: build and sign the macOS app as a DMG
    platforms: [macos]
    do: build-dmg

  notarize-dmg:
    desc: notarize and staple the DMG
    platforms: [macos]
    needs: [build-dmg]
    do: notarize-dmg
```

`testflight` and `release-ios` each upload the build, so run one of them for a
build number. To do both, give one `appStoreUpload` both `testFlight:` and
`appStoreRelease:`, or give the second `skipUploadIfPresent: true`. `GITHUB_RUN_NUMBER` is set by GitHub Actions; on another
machine set it, or give another `buildNumber:`.

## Settings

A relative path is read from the repository root and may not lead out of it,
through `..` or a link, or the verb refuses with `2`; an absolute path may be
anywhere.

### `AppleApp`

| Setting | What it does | Default |
| --- | --- | --- |
| `bundleId` | The bundle identifier; an uploaded artifact must have it. | required |
| `teamId` | The developer team the export is for. | required |
| `platform` | `ApplePlatform.ios` or `ApplePlatform.macos`. | required |
| `exportMethod` | The distribution the build is for. | `appStoreConnect` |
| `ascApiKey` | The API key for uploads and automatic signing. | none |
| `signing` | The certificates and profiles put in a temporary keychain. | none, the machine's own |
| `projectDir` | The Flutter project, inside the repository. | `.` |
| `appleId` | The app's numeric ID in App Store Connect. | looked up by `bundleId` |
| `flavor` | The flavor to build, unless `options:` names one. | none |
| `scheme` | The Xcode scheme of `XcodebuildArchive`. | the flavor, or `Runner` |
| `workspace` | The `.xcworkspace` or `.xcodeproj` of `XcodebuildArchive`, inside `projectDir`. | `ios/Runner.xcworkspace` |

`AscApiKey.env()` takes `keyId`, `issuerId` and `privateKey`, the names of the
variables, and `privateKeyEncoding`, `SecretEncoding.base64` by default.

### `AppleSigningConfig`

| Setting | What it does | Default |
| --- | --- | --- |
| `certificateP12`, `certificatePassword` | The application certificate and its password. | required |
| `installerCertificateP12`, `installerCertificatePassword` | The installer certificate of a `.pkg`. | none |
| `provisioningProfiles` | Profiles installed for the build; a `.pkg` also [carries](#the-provisioning-profile-of-a-pkg) the ones that fit. | none |
| `wwdrCertificates` | Apple intermediate certificates to import too. | none |
| `signingIdentity`, `installerIdentity` | The identities `codesign` and `productbuild` sign with. | none |
| `teamId` | The team, where it differs from `AppleApp.teamId`. | none |

### Building

| Setting | Verbs | What it does | Default |
| --- | --- | --- | --- |
| `version`, `buildNumber` | all builds | The version to build and where the build number comes from. | from `pubspec.yaml` |
| `options` | all builds | What is asked of `flutter build`, see [build options](../README.md#build-options). | none |
| `buildMethod` | `appleBuildIpa` | `flutter build ipa`, or `XcodebuildArchive`. | `FlutterIpaBuild()` |
| `export` | `appleBuildIpa` | What `ExportOptions.plist` says, below. | `IosExportOptions()` |
| `outputPkgPath` | `appleBuildMacosPkg` | The `.pkg` to write. | required |
| `installerIdentity` | `appleBuildMacosPkg` | The identity that signs the `.pkg`. | `signing.installerIdentity` |
| `outputPath` | `appleBuildMacosArchive` | The `.dmg` or `.zip` to write. | required |
| `format` | `appleBuildMacosArchive` | `.dmg` or `.zip`. | by the extension of `outputPath` |
| `volumeName` | `appleBuildMacosArchive` | The name of the mounted `.dmg`. | the app's name |
| `includeApplicationsSymlink` | `appleBuildMacosArchive` | Puts a link to Applications in the `.dmg`. | `true` |
| `sign` | macOS builds | How the `.app` is found and signed, below. | `MacosSignOptions()` |

| `XcodebuildArchive` | What it does | Default |
| --- | --- | --- |
| `configuration` | The Xcode build configuration. | `Release` |
| `archivePath` | Where the `.xcarchive` is kept. | the scratch directory, then removed |
| `exportPath` | Where the `.ipa` is written. | `build/ios/ipa` of the project |
| `extraArgs` | Arguments added to `xcodebuild archive`. | none |

| `IosExportOptions` | What it does | Default |
| --- | --- | --- |
| `signingStyle` | Manual or automatic signing. | manual with `signing` or profiles, else automatic |
| `provisioningProfiles` | The profile to use per bundle identifier. | from `signing` |
| `stripSwiftSymbols`, `uploadSymbols` | The keys of that name in the plist. | `true` |
| `manageAppVersionAndBuildNumber` | Lets Xcode change the version and build number. | `false` |

| `MacosSignOptions` | What it does | Default |
| --- | --- | --- |
| `appBundlePath` | The `.app` to sign and pack. | found in the build output |
| `skipBuild` | Packs what is already built. | `false` |
| `signingIdentity` | The identity that signs the app. | `signing.signingIdentity` |
| `entitlementsPath` | The entitlements of the app. | the ones it was built with |
| `nestedEntitlements` | Entitlements of nested bundles, by path or name. | none |
| `hardenedRuntime` | Signs with the hardened runtime. | `true` |

### `appleNotarize`

The verb takes the artifact, the `NotarizationOptions`, and `stapleTargetPath`,
what to staple when it is not the artifact.

| Setting | What it does | Default |
| --- | --- | --- |
| `ascApiKey` | The API key `notarytool` signs in with. | none |
| `keychainProfile` | A `notarytool` profile of the machine, used without a key. | none |
| `staple` | Staples the ticket and checks the staple. | `true` |
| `assess` | Then asks Gatekeeper, with `spctl --assess`. | `false` |
| `timeout` | The longest wait for the verdict. | 30 minutes |

### `appStoreUpload`

| Setting | What it does | Default |
| --- | --- | --- |
| `artifactPath` | The `.ipa` or `.pkg` to upload. | required |
| `version`, `buildNumber` | The version the artifact must have. | from `pubspec.yaml` |
| `ascApiKey` | The API key, instead of the app's. | `AppleApp.ascApiKey` |
| `testFlight` | What to do in TestFlight afterwards. | nothing |
| `appStoreRelease` | The App Store release to prepare afterwards. | nothing |
| `validateOnly` | Has `altool` check the artifact, and uploads nothing. | `false` |
| `useUploadApp` | Uploads with `altool --upload-app`. | `false` |
| `skipUploadIfPresent` | Uploads nothing when App Store Connect has the build already, see [running it again](#running-it-again). | `false` |

| `TestFlightOptions`, `AppStoreReleaseOptions` | What it does | Default |
| --- | --- | --- |
| `releaseNotes` | "What to Test", or "What's New". | none |
| `usesNonExemptEncryption` | The [export compliance](#export-compliance) answer. | none |
| `waitForProcessing` | Waits for the build to be processed. | `true` |
| `waits` | The pauses between those checks. | `defaultAppleBuildProcessingWaits` |
| `betaGroups` | TestFlight: the groups that get the build, by name or ID. | none |
| `distributeExternal` | TestFlight: submits the build for Beta App Review. | `false` |
| `submitForReview` | Release: submits the version for App Store review. | `false` |
| `phasedRelease` | Release: rolls the version out over seven days. | `false` |
| `readyForReviewWaits` | Release: the pauses while waiting for "Ready for Review". | `defaultReadyForReviewWaits` |

## Exit codes

| Code | Here | What to do |
| --- | --- | --- |
| `0` | The artifact is built, notarized, or uploaded and set up. | |
| `1` | A step failed, with no upload to App Store Connect and no verdict of Accepted from the notary service. | Fix the cause the message names and run again. |
| `2` | Refused before the work started: not a Mac, a setting, a secret, a file, an expired profile. | Fix what the message names. |
| `3` | `flutter`, `xcrun` or another tool is not found. | Install it, or put it on `PATH`. |
| `4` | `appStoreUpload`: the build is in App Store Connect, or may be, and a later step failed or did not run. | Fix what the message names and run again with [`skipUploadIfPresent: true`](#running-it-again), or finish in App Store Connect. Without the setting the run stops at the upload. |
| `4` | `appleNotarize`: Apple accepted the artifact, and stapling or the assessment failed. | Run `xcrun stapler staple` on the file, or run the verb again, which submits it once more. After a failed `spctl --assess`, find the reason first: the same file fails again. |

The build verbs never answer `4`: they can be run again.
