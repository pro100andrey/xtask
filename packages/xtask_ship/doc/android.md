# Android: Keystores, AAB/APK, and Google Play

`xtask_ship` signs and builds Android App Bundles (`.aab`) and APKs (`.apk`)
without committing `key.properties` or passing passwords on command lines, and
uploads directly to the Google Play Developer API v3 (`androidpublisher/v3`)
from any OS (Linux, macOS, or Windows).

## Keystore Signing (`withAndroidSigning`)

`AndroidKeystoreConfig.env()` reads signing material from environment variables:

- `ANDROID_KEYSTORE_BASE64` (base64-encoded JKS or PKCS#12 keystore)
- `ANDROID_KEYSTORE_PASSWORD`
- `ANDROID_KEY_ALIAS`
- `ANDROID_KEY_PASSWORD`

Inside `withAndroidSigning`:

1. Materializes the keystore inside `VerbContext.withScratchDir` with POSIX
   mode `0600`.
2. Optionally verifies the keystore and alias using
   `keytool -list -keystore <path> -storepass:env <envVar>` so passwords never
   appear in process arguments.
3. Injects `ANDROID_KEYSTORE_PATH`, `ANDROID_KEYSTORE_PASSWORD`,
   `ANDROID_KEY_ALIAS`, and `ANDROID_KEY_PASSWORD` into the child process
   environment (`session.env`) for `android/app/build.gradle.kts` to read.
4. When `writeScratchKeyProperties: true`, also writes an escaped `0600`
   `key.properties` inside the scratch directory and includes both
   `ANDROID_KEY_PROPERTIES_PATH` and `ORG_GRADLE_PROJECT_keyPropertiesPath` in
   `session.env` so the repository tree stays clean (on Windows, Gradle builds
   rely on `ORG_GRADLE_PROJECT_keyPropertiesPath` in `env` rather than passing
   `-PkeyPropertiesPath=...` through `gradlew.bat` arguments).

## Building AABs, APKs, and Native Debug Symbols

- `androidBuildBundle` (`buildAndroidBundle`): Resolves `AppVersion`
  (`androidVersionName`, `androidVersionCode` validated to `1..2100000000`),
  accepts `dartDefines` (`Map<String, String>`) and `dartDefineFromFile`
  (`List<String>`), runs `flutter build appbundle --release` (or
  `./gradlew bundleRelease` when `useGradle: true`) inside
  `withAndroidSigning`, and verifies the resulting `.aab` ZIP structure via
  `verifyAndroidArtifact`.
- `androidBuildApk` (`buildAndroidApk`): Builds release `.apk` outputs
  (optionally `--split-per-abi`) and verifies signatures with
  `verifyAndroidSignature` (`apksigner verify` for `.apk`, or
  `jarsigner -verify -strict` for `.aab` and optional APK fallback, accepting
  self-signed upload keystores while rejecting unsigned, expired, weak, or
  disabled certificates).
- `packNativeDebugSymbols`: Packages unstripped native `.so` files from ABI
  subdirectories (`arm64-v8a`, `armeabi-v7a`, `x86_64`, `x86`) into a clean
  Google Play-compatible `native-debug-symbols.zip` using pure-Dart `ZipWriter`
  (refusing symlinks and self-referential outputs).

## Google Play Developer API v3 (`googlePlayUpload`)

`googlePlayUpload` (`uploadToGooglePlay`) talks directly to
`androidpublisher/v3` via `GooglePlayClient` with zero external CLI tools:

- **Authentication:**
  - `ServiceAccountPlayAuth.env()` (`GOOGLE_PLAY_SERVICE_ACCOUNT_JSON`): signs
    an RS256 RFC 7523 JWT bearer assertion in pure Dart (`Rs256JwtSigner`),
    validates `token_uri` against `GooglePlayClient.allowedTokenHosts`
    (defaulting to Google OAuth hosts), exchanges it for an OAuth 2.0 access
    token, and automatically refreshes tokens nearing expiry mid-transaction.
  - `OAuthTokenPlayAuth.env()` (`GOOGLE_PLAY_ACCESS_TOKEN`): accepts a
    short-lived bearer token directly (ideal for GitHub Actions OIDC Workload
    Identity Federation with no static JSON key).
- **Pre-flight validation (`ExitCode.invalidFile`):** Validates package name,
  track (`PlayTrack.internal`, `alpha`, `beta`, `production`, or
  `PlayTrack.custom` including form-factor tracks like `wear:production` and
  `automotive:beta`), staged rollout `userFraction` (required when status is
  `PlayReleaseStatus.inProgress`), `inAppUpdatePriority` (`0..5`), `.aab` ZIP
  integrity, and localized release notes (<= 500 characters per locale).
- **Transactional upload:**
  1. Opens an edit (`POST /edits`).
  2. Streams the `.aab` using Google's resumable upload protocol (constant RAM
     for large bundles, HTTPS `Location` host allowlisting to same-origin /
     `*.googleapis.com` / `allowedUploadHosts`, and same-origin Bearer guards).
  3. Optionally uploads ProGuard/R8 `mapping.txt` (`proguard`) and native debug
     symbols `.zip` (`nativeCode`) via resumable streaming uploads to
     `/deobfuscationFiles/{type}`.
  4. Updates the target track (`PUT /edits/{id}/tracks/{track}`).
  5. Calls `:validate` + `DELETE` when `validateOnly: true`, or `:commit`
     (with optional `changesNotSentForReview: true`). If any step fails before
     commit, deletes the dangling edit in cleanup.
  6. If commit succeeds and a post-commit `onCommitted` callback fails, returns
     `ExitCode.continuationFailed` (`4`).

## Example `xtask.yaml`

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

  upload-play-internal:
    desc: upload Android App Bundle to Google Play internal track
    needs: [build-aab]
    do: upload-play-internal
```
