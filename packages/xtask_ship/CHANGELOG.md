# Changelog

## 0.1.0

First release: release verbs for `xtask`.

### Added

- **Apple:** `appleBuildIpa`, `appleBuildMacosPkg` and `appleBuildMacosArchive`
  build and sign inside a temporary keychain that is removed afterwards, after
  Ctrl-C too; macOS apps are signed from the inside out.
  `appleNotarize` notarizes and staples. `appStoreUpload` uploads an `.ipa`
  or `.pkg`, waits for processing, and sets up TestFlight or an App Store
  release.
- **Android:** `androidBuildBundle` and `androidBuildApk` build with the
  keystore present only for the build and passwords passed through the
  environment. `googlePlayUpload` publishes an `.aab` to a track through the
  Play Developer API, with mapping and native debug symbols.
- **Windows:** `windowsBuildMsix` and `windowsBuildInstaller` build and
  Authenticode-sign an `.msix` or an Inno Setup or WiX installer, with a
  `.pfx`, Azure Trusted Signing, an installed certificate or a command of
  your own. `microsoftStoreUpload` submits through the Partner Center API,
  `microsoftStoreCliUpload` through `msstore`.
- **GitHub releases:** `directReleaseUpload` publishes assets and a
  `SHA256SUMS.txt` with `gh`.
- **Certificates:** `certsSync` keeps certificates and profiles in an
  encrypted git repository and repairs them through App Store Connect,
  `certsCheck` reports expiries, `appleDevicesRegister` registers test
  devices. Files encrypted by fastlane `match` can be read.
- **Shared pieces:** `SecretSource` for secrets read when a verb runs,
  `AppVersion` and `BuildNumberSource` for store versions, and
  `ReleaseNotesSource` for release notes checked against each store's limit.
  `shipVerb` makes a verb of your own out of these functions: a
  `ShipException` carries the exit code the verb answers with.
- Every verb refuses command-line arguments it does not take.
- Every verb answers with `xtask`'s exit codes, `4` meaning that an
  irreversible step (an upload, a commit, a notarization) happened and
  something after it failed.
