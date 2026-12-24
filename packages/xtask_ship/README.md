# xtask_ship

Release verbs for [`xtask`](https://pub.dev/packages/xtask): build, sign,
notarize and upload iOS, macOS, Android and Windows apps, and keep the signing
certificates they need in an encrypted git repository.

A release pipeline is mostly the same steps in every project: unlock a
keychain, build, sign, upload, wait for the store to process it, clean up. The
steps are easy to get almost right and expensive to get wrong — a password in
a command line, a keychain left on a shared runner, a build number uploaded
twice. This package is those steps written once, configured with Dart data and
registered like any verb of the project's own. It needs no Ruby and writes no
credentials into the repository: secrets are read from the environment when
the verb runs and put on disk only inside the task's scratch directory.

## Verbs

| Verb | What it does | Details |
| --- | --- | --- |
| `appleBuildIpa` | A signed iOS `.ipa`, built with `flutter build ipa` or `xcodebuild` inside a temporary keychain. | [doc/apple.md](doc/apple.md) |
| `appleBuildMacosPkg`, `appleBuildMacosArchive` | A macOS app signed from the inside out, packaged as a Mac App Store `.pkg`, or as a `.dmg` or `.zip` for direct download. | [doc/apple.md](doc/apple.md#macos) |
| `appleNotarize` | A macOS artifact notarized with `notarytool`, then stapled. | [doc/apple.md](doc/apple.md#notarization) |
| `appStoreUpload` | An `.ipa` or `.pkg` uploaded to App Store Connect, then handed to TestFlight testers or prepared as an App Store release. | [doc/apple.md](doc/apple.md#app-store-connect) |
| `androidBuildBundle`, `androidBuildApk` | A signed release `.aab` or `.apk`, with the keystore present only while the build runs. | [doc/android.md](doc/android.md) |
| `googlePlayUpload` | An `.aab` published to a Google Play track through the Play Developer API. | [doc/android.md](doc/android.md#google-play) |
| `windowsBuildMsix`, `windowsBuildInstaller` | An `.msix`, or an Inno Setup or WiX installer, Authenticode-signed. | [doc/windows.md](doc/windows.md) |
| `microsoftStoreUpload`, `microsoftStoreCliUpload` | An `.msix` submitted to the Microsoft Store, through Partner Center's API or the `msstore` CLI. | [doc/windows.md](doc/windows.md#microsoft-store) |
| `directReleaseUpload` | Release assets and a `SHA256SUMS.txt` published to a GitHub release with `gh`. | [doc/windows.md](doc/windows.md#github-releases) |
| `certsSync`, `certsCheck`, `appleDevicesRegister` | Signing certificates and profiles kept in an encrypted git repository, checked for expiry, and test devices registered with Apple. | [doc/signing-and-certs.md](doc/signing-and-certs.md) |

## Quick start

A Flutter app published to Google Play, which needs no Mac: the Android verbs
run on Linux, macOS and Windows, with the Android SDK and a JDK. In the
project, where its `pubspec.yaml` is:

```shell
dart pub add xtask xtask_ship
```

The verbs are registered in `bin/xtask.dart`:

```dart
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const androidApp = AndroidApp(
  packageName: 'com.example.myapp',
  keystore: AndroidKeystoreConfig.env(),
);

const playTarget = GooglePlayTarget(
  packageName: 'com.example.myapp',
  auth: ServiceAccountPlayAuth.env(),
  // The internal track, unless `track:` names another.
  releaseNotes: ChangelogReleaseNotes(),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'build-aab': androidBuildBundle(androidApp),
      'ship-android': googlePlayUpload(
        target: playTarget,
        bundlePath: 'build/app/outputs/bundle/release/app-release.aab',
      ),
    },
  );
}
```

`xtask.yaml`, beside `pubspec.yaml`, names them in `do:`:

```yaml
version: 1

# Masked in every line xtask prints, and on GitHub Actions.
secret-env:
  - ANDROID_KEYSTORE_BASE64
  - ANDROID_KEYSTORE_PASSWORD
  - ANDROID_KEY_PASSWORD
  - GOOGLE_PLAY_SERVICE_ACCOUNT_JSON

tasks:
  build-aab:
    desc: build a signed release Android App Bundle
    do: build-aab

  ship-android:
    desc: publish the bundle to the Google Play internal track
    needs: [build-aab]
    do: ship-android
```

Before the first run, [set up the keystore, Gradle and the service
account](doc/android.md#before-the-first-run), and give `CHANGELOG.md` a section
for the version in `pubspec.yaml`: the release notes are read from it. Then:

```shell
dart run :xtask --list                  # the tasks
dart run :xtask --dry-run ship-android  # what would run, running nothing
dart run :xtask build-aab               # build and sign
dart run :xtask ship-android            # build, then publish
```

The same files are in [example/](example/README.md). For the other platforms, see
[Apple](doc/apple.md) and [Windows](doc/windows.md). [Dart
verbs](https://github.com/pro100andrey/xtask/blob/main/packages/xtask/doc/dart-verbs.md) is `bin/xtask.dart`,
a verb of your own and the installed `xtask` command.

## As functions

Behind each verb is a plain function, for a verb of your own that does several
steps or uses what a step returns:

| Verb | Function | Returns |
| --- | --- | --- |
| `appleBuildIpa` | `buildIosIpa` | |
| `appleBuildMacosPkg` | `buildMacosMasPkg` | the `.pkg` file |
| `appleBuildMacosArchive` | `buildMacosArchive` | the `.dmg` or `.zip` file |
| `appleNotarize` | `notarizeMacos` | |
| `appStoreUpload` | `uploadToAppStore` | `AscBuild?` |
| `androidBuildBundle`, `androidBuildApk` | `buildAndroidBundle`, `buildAndroidApk` | `AndroidBuildResult` |
| `googlePlayUpload` | `uploadToGooglePlay` | `GooglePlayUploadResult` |
| `windowsBuildMsix` | `buildWindowsMsix` | the `.msix` file |
| `windowsBuildInstaller` | `buildWindowsInstaller` | the installer file |
| `microsoftStoreUpload` | `uploadToMicrosoftStore` | `MicrosoftStoreUploadResult` |
| `microsoftStoreCliUpload` | `uploadWithMsstoreCli` | |
| `directReleaseUpload` | `uploadDirectRelease` | `DirectReleaseResult` |
| `certsSync` | `syncCertificates` | |
| `certsCheck` | `checkCertificates` | `CertAuditReport` |
| `appleDevicesRegister` | `registerAppleDevices` | `List<AscDevice>` |

A function reports failure by throwing a `ShipException`, which carries the exit
code a verb answers with:

```dart
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

Verb uploadAndReport(GooglePlayTarget target, String bundlePath) =>
    (context) async {
      try {
        final result = await uploadToGooglePlay(
          context,
          target: target,
          bundlePath: bundlePath,
        );
        context.log('version code ${result.versionCode} is uploaded');
        return ExitCode.success;
      } on ShipException catch (error) {
        context.log(error.message);
        return error.exitCode;
      }
    };
```

`shipVerb` does that catching for you, and refuses command-line arguments the
verb does not take.

## Versions and release notes

The verbs read the version from `pubspec.yaml` (`version: 2.3.4+56`) unless
given one, and turn it into what each store calls it: `2.3.4` and `56` for
Apple, version name and code for Android, `2.3.4.0` for the Microsoft Store.
Every store refuses a build number it has already seen, so on CI the build
number usually comes from `buildNumber:` instead —
`EnvBuildNumber('GITHUB_RUN_NUMBER')`, `GitCommitCountBuildNumber()` or
`FixedBuildNumber(57)`.

Release notes come from a `ReleaseNotesSource`:

- `ChangelogReleaseNotes()` — this version's section of `CHANGELOG.md`, as
  `en-US`.
- `DirectoryReleaseNotes('metadata/notes')` — one file per language,
  `en-US.txt`, or fastlane's `en-US/release_notes.txt`.
- `InlineReleaseNotes({'en-US': '…'})` — written in code.

They are checked against the store's length limit before anything is
uploaded.

## Build options

The build verbs of all three platforms take what to ask of `flutter build` as
`options:`:

```dart
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

Verb buildProdApk(AndroidApp app) => androidBuildApk(
  app,
  options: const FlutterBuildOptions(
    flavor: 'prod',
    target: 'lib/main_prod.dart',
    dartDefines: {'API_URL': 'https://api.example.com'},
    obfuscate: true,
    splitDebugInfo: 'build/symbols',
  ),
);
```

It holds `flavor`, `target`, `dartDefines`, `dartDefineFromFile`, `obfuscate`,
`splitDebugInfo` and `extraArgs`. A value that cannot be passed on refuses
with `2` before anything is built:

- `obfuscate` without `splitDebugInfo`;
- a blank path, or one with a line break or NUL byte, in `splitDebugInfo`,
  `dartDefineFromFile` or `target`; a `target` starting with `-`;
- a dart define whose key is blank or holds `=`, or a key or value with a line
  break or NUL byte;
- a `flavor` that is blank, padded with spaces, more than one line, starting
  with `-`, or holding `/`, `\` or `..`; an Android build also needs a Gradle
  identifier: a letter followed by letters, digits and `_`.

`flavor` left out means the `flavor` of the `AndroidApp` or `AppleApp`.
`extraArgs` are appended as written and unchecked, after the rest, so a repeat
of an option there is `flutter`'s to resolve. Give a flavor as `flavor`, not
there: the build looks for its output by it.

## Exit codes

The verbs answer with `xtask`'s five codes, and the last one matters most
here: a store upload cannot be taken back.

| Code | Means | For example |
| --- | --- | --- |
| `0` | Everything asked for happened. | |
| `1` | A step failed and nothing irreversible had happened. Re-running is safe. | a build error, a store API refusing the request, a failed signature check |
| `2` | Refused before anything ran. The configuration or the machine is wrong. | a missing secret, a secret file tracked by git, an expired profile, release notes over the store's limit, a package version the Microsoft Store already has, an Apple verb on Linux |
| `3` | A tool the verb needs is not installed. | `xcrun`, `keytool`, `signtool`, `gh`, `git`, `openssl` |
| `4` | The irreversible step happened and something after it failed, or nobody can tell whether it happened. **Read the message before re-running**: the guides say per verb what is left, and whether a second run finishes the job. | the store accepted the build but processing or TestFlight setup failed; notarization was accepted but stapling failed; a Play commit landed but its answer was lost |

## Status

0.1.0 has not yet been run against the live stores and Apple's tools. What
could be checked without them has been:

- Every request the tests send to App Store Connect, Google Play and the
  Microsoft Store, and every answer they fake, is checked against the
  service's own description of its API: Apple's OpenAPI specification, Google's
  discovery document, and Microsoft's submission API documentation. An
  endpoint, parameter, field or value the service does not define fails the
  test.
- The command lines, exit codes and output the verbs expect from `jarsigner`,
  `apksigner`, `keytool`, `flutter`, `gh`, `notarytool`, `codesign`,
  `signtool`, `MakeAppx` and the other tools were checked against their source
  code where it is open, and their documentation where it is not.

What only a live run can show — how a store behaves beyond what it documents,
and Apple's and Microsoft's tools on their own systems — has not been seen.
Before relying on a path in a release, run it once on a project you can afford
to experiment with.

## Guides

- [Signing, secrets and the certificate vault](doc/signing-and-certs.md)
- [Apple: iOS, macOS, notarization and App Store Connect](doc/apple.md)
- [Android and Google Play](doc/android.md)
- [Windows, the Microsoft Store and GitHub releases](doc/windows.md)

## License

MIT — see [LICENSE](LICENSE).
