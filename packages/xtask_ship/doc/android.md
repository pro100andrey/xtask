# Android and Google Play

The Android verbs build a signed `.aab` or `.apk` with `flutter` and publish
the bundle to Google Play through the Play Developer API. They run on Linux,
macOS and Windows alike; the build needs the Android SDK and a JDK, the
upload nothing but the network.

## Before the first run

### The upload keystore

Store the keystore base64-encoded, and its passwords and alias, as CI
secrets. `AndroidKeystoreConfig.env()` reads them from:

| Variable | Holds |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | The keystore (JKS or PKCS#12), base64-encoded. |
| `ANDROID_KEYSTORE_PASSWORD` | The keystore password. |
| `ANDROID_KEY_ALIAS` | The alias of the key in it. |
| `ANDROID_KEY_PASSWORD` | The key's password. |

### Gradle reads the key from the environment

The verb does not edit your Gradle files. While the build runs it puts the
keystore in the task's scratch directory and gives Gradle four variables;
`android/app/build.gradle.kts` signs the release with them:

```kotlin
android {
    signingConfigs {
        create("release") {
            System.getenv("ANDROID_KEYSTORE_PATH")?.let { path ->
                storeFile = file(path)
                storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("ANDROID_KEY_ALIAS")
                keyPassword = System.getenv("ANDROID_KEY_PASSWORD")
            }
        }
    }
    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
        }
    }
}
```

A project that already reads a `key.properties` can keep doing so:
`writeScratchKeyProperties: true` writes one into the scratch directory and
passes its path as the Gradle property `keyPropertiesPath` (and as
`ANDROID_KEY_PROPERTIES_PATH`), so the file never lands in the repository.

### A Google Play service account

1. In Google Cloud, in a project of your choice, enable the **Google Play
   Android Developer API**.
2. Create a service account there, and a JSON key for it.
3. In Play Console, **Users and permissions → Invite new users**, invite the
   service account's e-mail address, and give it the release permissions for
   the app — releasing to testing tracks, and to production if it is to.
4. Store the JSON key as the CI secret `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON`,
   which `ServiceAccountPlayAuth.env()` reads.

A CI that gets short-lived Google tokens through workload identity federation
needs no JSON key: `OAuthTokenPlayAuth.env()` takes the access token from
`GOOGLE_PLAY_ACCESS_TOKEN`.

## Building

`androidBuildBundle` runs `flutter build appbundle --release`,
`androidBuildApk` runs `flutter build apk --release` (`splitPerAbi: true` for
one APK per ABI). Before the build, `keytool` checks that the alias and
passwords open the keystore, so a wrong password fails in a second rather than
at the end of a Gradle build.

Flavor, entry point, dart defines and obfuscation go in `options:` (see
[build options](../README.md#build-options)). A flavor here is a Gradle one, so
it must be a letter followed by letters, digits and `_`, or the run refuses
with `2`.

The version name and code come from `pubspec.yaml`, or from `version:` and
`buildNumber:`. Google Play refuses a version code it has seen, so on CI give
it one that grows, such as `EnvBuildNumber('GITHUB_RUN_NUMBER')`.

`useGradle: true` runs `./gradlew bundleRelease` instead of `flutter`. Gradle
then takes the version from the Gradle files, so `version:` and
`buildNumber:` with it refuse with `2` rather than be silently ignored. So do
all of `options:` but `flavor`, which picks the Gradle task, and `extraArgs`,
which go to `gradlew`.

After the build every artifact must exist, and is checked to be a well-formed
`.aab` or `.apk`; `verifyArtifact: false` skips that inspection only.
`verifySignature: true` checks the signature, with or without it — `apksigner`
for an `.apk`, found in the SDK's build-tools, `jarsigner` for an `.aab`. The
warnings `jarsigner` raises for a self-signed upload key are accepted; an
unsigned artifact or an expired, weak or disabled certificate is not.

`packNativeDebugSymbols` packs the unstripped `.so` files of a build into the
`native-debug-symbols.zip` Play Console expects, for `nativeDebugSymbols:`
below.

## Google Play

`googlePlayUpload` publishes an `.aab` to one track:

```dart
const playTarget = GooglePlayTarget(
  packageName: 'com.example.myapp',
  auth: ServiceAccountPlayAuth.env(),
  track: PlayTrack.beta,
  status: PlayReleaseStatus.inProgress,
  userFraction: 0.1,
  releaseNotes: ChangelogReleaseNotes(),
  mappingFile: 'build/app/outputs/mapping/release/mapping.txt',
);
```

- **`track`** is `internal` (the default), `alpha`, `beta`, `production`, or
  `PlayTrack.custom('…')` for a closed testing track of your own or a
  form-factor track such as `wear:production`.
- **`status`** is `completed` (the default), `draft`, `halted`, or
  `inProgress` for a staged rollout, which then needs `userFraction`.
- **`releaseNotes`** per language, at most 500 characters each;
  **`releaseName`** at most 50.
- **`mappingFile`** and **`nativeDebugSymbols`** are uploaded with the bundle,
  so Play Console can deobfuscate crashes.
- **`validateOnly: true`** has Google Play check the whole release and
  discards it.
- **`changesNotSentForReview: true`** is for an app whose changes Play
  Console sends for review by hand. The result then has `sentForReview:
  false`.
- When Google Play refuses a commit over `changesNotSentForReview`, the edit
  stays valid and the commit is tried once more. The refusal "The query
  parameter changesNotSentForReview must not be set" means Google Play sends
  this app's changes for review automatically: the verb logs that and commits
  the same edit again without the flag. The refusal "Changes cannot be sent
  for review automatically" comes after Google rejected an update, and the
  app's changes are no longer sent for review automatically. By default the
  run fails, answers `1`, commits nothing, and the error names
  **`retryWithoutSendingForReview: true`**. With it the same edit is committed
  again with `changesNotSentForReview=true`, with a warning in the log; the
  result has `sentForReview: false` and the final line says "NOT sent for
  review". The risk: that release is committed, and waits until someone
  presses "Send for review" in Play Console. Both wordings are known from
  fastlane `supply`, Bitrise and Codemagic, not from Google; any other
  refusal is an ordinary error and is not tried again.
- **`cancelChangesInReview`** decides what happens to changes of the app that
  are already in review — a store listing update, say. By default the commit
  does what Google Play does by default: takes them out of review and sends
  them again with this release. `cancelChangesInReview: false` makes the
  commit fail instead and leaves them alone, with a hint (reason
  `CHANGES_ALREADY_IN_REVIEW`) to wait for the review or set
  `cancelChangesInReview: true`. The second commit keeps the setting.

Everything that can be checked locally — the options, the bundle, the notes —
is checked before Google Play is called, and refuses with `2`.

The upload happens in a Play "edit": the bundle, the symbols and the track
change are collected in it, and nothing is public until the edit is
committed. The track is set to this one release, as fastlane `supply` does;
there is no option yet to keep other version codes in it. A failure before
the commit deletes the edit, and the run answers `1`; running it again is
safe.

A commit whose answer is lost is never sent again: the verb reads the track to
see whether the release landed. If it did, the run answers `4`, and running it
again would fail on the version code; if it did not, `1`; if the track cannot
be read, `4`. This holds for the second commit after a refusal too. A run
stopped during the commit keeps the edit and says to look for the version code
on the track in Play Console before running again. A callback given as
`onCommitted` runs after a commit, and its failure answers `4` as well.

## Example

```dart
'build-aab': androidBuildBundle(
  androidApp,
  buildNumber: const EnvBuildNumber('GITHUB_RUN_NUMBER'),
  options: const FlutterBuildOptions(
    obfuscate: true,
    splitDebugInfo: 'build/symbols',
  ),
),
'ship-android': googlePlayUpload(
  target: playTarget,
  bundlePath: 'build/app/outputs/bundle/release/app-release.aab',
),
```

```yaml
version: 1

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
    desc: publish the bundle to the Google Play beta track
    needs: [build-aab]
    do: ship-android
```
