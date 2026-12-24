# Windows, the Microsoft Store and GitHub releases

The Windows build verbs sign with Authenticode and package an `.msix` or an
installer; they need Windows and the Windows SDK, and refuse with `2`
anywhere else. Submitting to the Microsoft Store through its API and
publishing a GitHub release work from any machine.

## Before the first run

| For | Needs |
| --- | --- |
| `windowsBuildMsix`, `windowsBuildInstaller` | Windows, the Windows SDK (`signtool`, `MakeAppx`) and Flutter. |
| An installer | [Inno Setup](https://jrsoftware.org/isinfo.php) (`ISCC.exe`), or [WiX](https://docs.firegiant.com/wix/using-wix/) (`dotnet tool install --global wix`). |
| Signing | A certificate, see below. |
| `microsoftStoreUpload` | A Partner Center account, see [Microsoft Store](#microsoft-store). |
| `microsoftStoreCliUpload` | [`msstore`](https://aka.ms/msstore-cli), and a project set up with `msstore reconfigure`. |
| `directReleaseUpload` | [`gh`](https://cli.github.com), and `GH_TOKEN` with write access to the repository. |

For a `PfxSigner`, store the `.pfx` base64-encoded and its password as the CI
secrets the [example](#example) reads, `WINDOWS_PFX_BASE64` and
`WINDOWS_PFX_PASSWORD`.

For an `AzureTrustedSigner` (Microsoft now calls the service
[Artifact Signing](https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-signing-integrations)),
you need an account with an identity validation and a certificate profile, the
role **Artifact Signing Certificate Profile Signer** for whoever signs, and the
dlib of the `Microsoft.ArtifactSigning.Client` package on the build machine.
`endpoint` is the one of the region of the account.

## Signing

Every signing verb takes a `WindowsSigner`:

| Signer | Signs with |
| --- | --- |
| `PfxSigner` | A `.pfx` and its password. For the run the certificate is imported into the current user's certificate store and used by thumbprint, so the password reaches PowerShell through its environment and never `signtool`'s command line. A certificate that was already in the store is left there afterwards; one the run imported is removed, after Ctrl-C too. |
| `AzureTrustedSigner` | Azure Trusted Signing, through Microsoft's signing dlib (`dlibPath`). The dlib signs in to Azure the way the Azure SDK does: environment variables such as `AZURE_TENANT_ID`, `AZURE_CLIENT_ID` and `AZURE_CLIENT_SECRET`, or a managed identity. |
| `StoreThumbprintSigner` | A certificate already installed on the machine, by its SHA-1 thumbprint. |
| `CustomSignCommand` | A command you build yourself, for a hardware token or a cloud key the others do not cover. |

`signtool` is found on `PATH` or in the Windows SDK. Every signature is
timestamped, so it stays valid after the certificate expires; a timestamp
server that fails is retried twice before the signing fails.

## MSIX

`windowsBuildMsix` runs `flutter build windows --release`, writes the
`AppxManifest.xml` from an `MsixConfig`, packages the build with `MakeAppx`
(or with the `msix` package, `packagingTool: MsixPackagingTool.dartMsix`),
and checks the result. What to ask of `flutter build` goes in `options:` (see
[build options](../README.md#build-options)). A `flavor` such as `prod-free`
is taken as written. With a `flavor` the build is
packed from `build/windows/<arch>/<flavor>/runner/Release`; the flavor reaches
CMake as `FLUTTER_APP_FLAVOR`, which the default Windows project ignores.

`msix:create` cannot express all of `MsixConfig`, so with `dartMsix` the verb
refuses with `2`, before anything is built:

- `bundleDir`, `description` (the package reads it from `pubspec.yaml`) and
  `maxOsVersionTested`;
- a `flavor`: `msix:create` packs the unflavored build directory;
- an `executable` other than `BINARY_NAME` of `windows/CMakeLists.txt`;
- an `architecture` other than `x64` and `arm64`;
- a capability the `msix` package does not know, which it would leave out of
  the manifest;
- a `logoPath` that is not a file in the project.

`capabilities`, `logoPath` and `minOsVersion` are passed only when you set
them; left at their defaults, `msix_config` in your `pubspec.yaml` applies.
`msix:create` declares `runFullTrust` whether or not you list it.

For the Store, `identityName`, `publisher` and `publisherDisplayName` are the
values Partner Center shows under **Product identity**. A Flutter project has
no Store logo: add one at `logoPath` (`Assets\StoreLogo.png` when not given),
relative to the project, and it is copied into the package. A manifest that
names a file the package would not contain refuses with `2` before `MakeAppx`
runs.

The Store requires the fourth part of the version to be `0`, so a Store
package of `2.3.4+56` is `2.3.4.0`, and a new build number alone is not a new
Store version. A package for sideloading (`forMicrosoftStore: false`) keeps
the build number, `2.3.4.56`, and is signed with `signer:`; a Store package
need not be signed, the Store signs it.

## Installers

`windowsBuildInstaller` signs the executables you list in `binariesToSign`,
compiles the installer — an Inno Setup script (`InnoSetupConfig`, with
`ISCC.exe`) or WiX sources (`WixInstallerConfig`, with `wix build`) — then
signs the installer and checks its signature.

Inno Setup always writes an `.exe`, named by the script unless told
otherwise; the verb tells it, so the installer lands at `outputPath`, which
has to end in `.exe`.

## Microsoft Store

### The account

The Store's submission API signs in as an application in your Microsoft Entra
ID (formerly Azure AD) tenant.

1. In Partner Center, **Account settings → User management → Microsoft Entra
   applications**, add an application (Partner Center can create one), and
   give it the **Manager** role.
2. On the application's page, add a key. Note the key, the client ID and the
   tenant ID.
3. Store them as the CI secrets `MS_STORE_CLIENT_SECRET`,
   `MS_STORE_CLIENT_ID` and `MS_STORE_TENANT_ID`, which
   `MicrosoftStoreAuth.env()` reads.
4. The API cannot make an app's first submission. Submit the first version in
   Partner Center by hand; after that the verb can submit the next ones.

`MicrosoftStoreTarget.applicationId` is the app's Store ID, the one that
starts with `9`, from **Product identity**.

### `microsoftStoreUpload`

Submits an `.msix` (or `.msixbundle`, `.appx`, `.appxbundle`,
`.msixupload`) through the submission API:

1. Refuses with `2` when a submission is already pending, which is often
   one somebody is editing in Partner Center. `deletePendingSubmission: true`
   deletes it instead.
2. Creates a submission from the last published one, and refuses with `2`
   when it already holds a package of the same version and architecture. A
   lower version is allowed: the Store offers each device the highest
   version that fits it, whatever order they were submitted in.
3. Uploads the package, replacing the previous submission's packages
   (`deleteOldPackages: false` keeps them, for a listing with one package per
   architecture), sets the release notes in the listing's languages, and the
   publish mode — `immediate`, `manual`, or `specificDate` with
   `targetPublishDate` — and a `gradualRolloutPercentage` if given.
4. Commits the submission.

If anything fails before the commit, the verb deletes the submission it
created, and the run answers `1`; running it again is safe.

The commit call answers before the Store has taken the commit, so the verb
waits until it has. A commit the Store refuses (`CommitFailed`) is deleted
too and answers `1`. Once the commit is taken, the submission is with
Microsoft: with `waitForCertification: true` the verb goes on waiting until
it is certified, and a failure from then on answers `4`.

A commit that gets no answer and whose status cannot be read, or that is
interrupted, may have gone through: the submission is not deleted, the run
answers `4`, and Partner Center tells which it was.

### `microsoftStoreCliUpload`

Runs Microsoft's own `msstore publish` CLI, for a project already set up with
`msstore reconfigure`. It takes the package or project as `inputPath`, an
optional `flightId` and `packageRolloutPercentage`, and answers `1` when
`msstore` fails. Stopped while `msstore publish` is running (without
`noCommit`), it says to check Partner Center, since the submission may have
been committed.

## GitHub releases

`directReleaseUpload` publishes assets to a GitHub release with the `gh`
CLI, from any machine, and is not limited to Windows: a `.dmg`, an
`.AppImage` or an `.apk` go the same way.

It writes a `SHA256SUMS.txt` of the assets and attaches it too. `gh` reads
`#` in an asset path as the start of a label and `*`, `?`, `[` (and `\` on
POSIX hosts) as a pattern, so upload paths with those characters refuse with
`2`. When the release
exists, the assets are added to it, replacing ones of the same name
(with `clobber: false`, `gh` fails instead); when it does not, it is created, at
`target` if the tag does not exist yet. On CI, `gh` needs a token with write
access to the repository in `GH_TOKEN`.

If the release was created and uploading an asset failed, the run answers
`4`: the release exists, and running again uploads to it. With `clobber:
false`, first delete the assets that did arrive.

Replacing an asset
[deletes the old one before the new one is uploaded](https://cli.github.com/manual/gh_release_upload),
so when the upload to an existing release fails or is interrupted, the release
may be left without files of those names, and the run answers `4`: run again to
upload them. With `clobber: false` nothing is deleted and such a failure
answers `1`.

## Example

`bin/xtask.dart`. The installer script, the `.wxs` file, the logo and the
certificate accounts are yours.

```dart
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const pfxSigner = PfxSigner(
  pfx: EnvSecret('WINDOWS_PFX_BASE64', encoding: SecretEncoding.base64),
  password: EnvSecret('WINDOWS_PFX_PASSWORD'),
);

const azureSigner = AzureTrustedSigner(
  endpoint: 'https://weu.codesigning.azure.net',
  codeSigningAccountName: 'example-signing',
  certificateProfileName: 'example-public',
  dlibPath: r'C:\signing\bin\x64\Azure.CodeSigning.Dlib.dll',
);

const msixConfig = MsixConfig(
  identityName: 'Example.MyApp',
  publisher: 'CN=00000000-0000-0000-0000-000000000000',
  displayName: 'My App',
  publisherDisplayName: 'Example',
  executable: 'myapp.exe',
  logoPath: r'Assets\StoreLogo.png',
);

const innoSetup = InnoSetupConfig(
  scriptPath: 'installer/myapp.iss',
  outputPath: 'dist/MyApp-setup.exe',
  defines: {'AppVersion': '2.3.4'},
);

const wixInstaller = WixInstallerConfig(
  sourcePaths: ['installer/myapp.wxs'],
  outputPath: 'dist/MyApp.msi',
);

const storeTarget = MicrosoftStoreTarget(
  applicationId: '9NBLGGH4R315',
  releaseNotes: ChangelogReleaseNotes(),
);

const githubRelease = DirectReleaseConfig(
  tag: 'v2.3.4',
  assets: ['dist/MyApp-setup.exe', 'dist/MyApp.msi'],
  releaseNotes: ChangelogReleaseNotes(),
);

/// What the installers carry, built by `flutter build windows` before them.
const appExe = 'build/windows/x64/runner/Release/myapp.exe';

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'build-msix': windowsBuildMsix(
        config: msixConfig,
        outputPath: 'build/MyApp.msix',
        buildNumber: const EnvBuildNumber('GITHUB_RUN_NUMBER'),
      ),
      'build-setup': windowsBuildInstaller(
        installer: innoSetup,
        signer: pfxSigner,
        binariesToSign: [appExe],
      ),
      'build-msi': windowsBuildInstaller(
        installer: wixInstaller,
        signer: azureSigner,
        binariesToSign: [appExe],
      ),
      'ship-store': microsoftStoreUpload(
        target: storeTarget,
        packagePath: 'build/MyApp.msix',
      ),
      'ship-store-cli': microsoftStoreCliUpload(
        inputPath: 'build/MyApp.msix',
        appId: '9NBLGGH4R315',
      ),
      'release-github': directReleaseUpload(githubRelease),
    },
  );
}
```

`xtask.yaml`:

```yaml
version: 1

secret-env:
  - WINDOWS_PFX_BASE64
  - WINDOWS_PFX_PASSWORD
  - AZURE_CLIENT_SECRET
  - MS_STORE_CLIENT_SECRET
  - GH_TOKEN

tasks:
  build-msix:
    desc: build the MSIX package for the Microsoft Store
    platforms: [windows]
    do: build-msix

  build-setup:
    desc: build a signed Inno Setup installer
    platforms: [windows]
    needs: [build-msix]
    do: build-setup

  build-msi:
    desc: build a signed MSI
    platforms: [windows]
    needs: [build-msix]
    do: build-msi

  ship-store:
    desc: submit the MSIX through the submission API
    needs: [build-msix]
    do: ship-store

  ship-store-cli:
    desc: submit the MSIX with msstore
    needs: [build-msix]
    do: ship-store-cli

  release-github:
    desc: publish the installers and SHA256SUMS.txt to a GitHub release
    needs: [build-setup, build-msi]
    do: release-github
```

`ship-store` and `ship-store-cli` are two ways to the same submission: keep
one. The installers need the app built, which `build-msix` does; a project with
no MSIX runs `flutter build windows --release` in a task of its own.

## Settings

A relative path is read from the repository root and may not lead out of it,
through `..` or a link, or the verb refuses with `2`; an absolute path may be
anywhere.

### Signers

| Setting | Signer | What it does | Default |
| --- | --- | --- | --- |
| `pfx`, `password` | `PfxSigner` | The certificate and its password. | required |
| `ephemeralCertStore` | `PfxSigner` | Signs by thumbprint from the certificate store; `false` passes the password to `signtool`. | `true` |
| `endpoint`, `codeSigningAccountName`, `certificateProfileName` | `AzureTrustedSigner` | The account and certificate profile that sign. | required |
| `dlibPath` | `AzureTrustedSigner` | The signing dlib. | required |
| `thumbprint` | `StoreThumbprintSigner` | The SHA-1 thumbprint of an installed certificate. | required |
| `storeName` | `StoreThumbprintSigner` | The certificate store it is in. | `signtool`'s default |
| the function | `CustomSignCommand` | Builds the command that signs one file. | required |
| `timestampUrl` | the first three | The timestamp server. | `http://timestamp.digicert.com`, `http://timestamp.acs.microsoft.com` for Azure |
| `digestAlgorithm` | the first three | The digest of the signature. | `SHA256` |

### `windowsBuildMsix`

| Setting | What it does | Default |
| --- | --- | --- |
| `config` | The `MsixConfig`, below. | required |
| `outputPath` | The `.msix` to write. | required |
| `version`, `buildNumber` | The version of the package. | from `pubspec.yaml` |
| `projectDir` | The Flutter project. | `.` |
| `bundleDir` | A built application to pack, instead of the build output. | the build output |
| `runFlutterBuild` | Runs `flutter build windows` first. | `true` without `bundleDir` |
| `packagingTool` | `MakeAppx`, or the `msix` package. | `MsixPackagingTool.makeAppx` |
| `signer` | Signs a package that is not for the Store. | none |
| `verify` | Inspects the package afterwards. | `true` |
| `options` | What is asked of `flutter build`, see [build options](../README.md#build-options). | none |

| `MsixConfig` | What it does | Default |
| --- | --- | --- |
| `identityName`, `publisher` | The identity of the package. | required |
| `displayName`, `publisherDisplayName` | The names shown to users. | required |
| `executable` | The `.exe` the package starts. | required |
| `architecture` | The architecture of the package. | `x64` |
| `forMicrosoftStore` | A Store package: version ending in `.0`, not signed. | `true` |
| `logoPath` | The logo, relative to the project. | `Assets\StoreLogo.png` |
| `description` | The description in the manifest. | none |
| `capabilities` | The capabilities the manifest declares. | `['runFullTrust']` |
| `minOsVersion` | The oldest Windows the package installs on. | `10.0.17763.0` |
| `maxOsVersionTested` | The newest Windows the manifest says it was tested on. | `10.0.22621.0` |

### `windowsBuildInstaller`

| Setting | What it does | Default |
| --- | --- | --- |
| `installer` | An `InnoSetupConfig` or a `WixInstallerConfig`. | required |
| `signer` | Signs the listed executables and the installer. | none, unsigned |
| `binariesToSign` | Executables signed before the installer is compiled. | none |
| `verifySignature` | Checks the installer's signature. | `true` with a `signer` |

| Setting | Of | What it does | Default |
| --- | --- | --- | --- |
| `outputPath` | both | The installer to write. | required |
| `defines` | both | Preprocessor variables of the script or sources. | none |
| `scriptPath` | `InnoSetupConfig` | The `.iss` script. | required |
| `outputDir` | `InnoSetupConfig` | May only be the directory of `outputPath`. | that directory |
| `isccPath` | `InnoSetupConfig` | `ISCC.exe`, when it is not on `PATH`. | from `PATH` |
| `sourcePaths` | `WixInstallerConfig` | The `.wxs` files. | required |
| `extensions` | `WixInstallerConfig` | WiX extensions. | none |
| `architecture` | `WixInstallerConfig` | `x86`, `x64` or `arm64`. | `x64` |
| `wixPath` | `WixInstallerConfig` | `wix`, when it is not on `PATH`. | from `PATH` |

### `microsoftStoreUpload`

The verb takes the `target`, `packagePath`, and `version`, the one the release
notes are looked up for (from `pubspec.yaml`).

| `MicrosoftStoreTarget` | What it does | Default |
| --- | --- | --- |
| `applicationId` | The Store ID of the app. | required |
| `auth` | The application that signs in. | `MicrosoftStoreAuth.env()` |
| `publishMode` | When a certified submission is published. | `immediate` |
| `targetPublishDate` | The date, for `specificDate`. | none |
| `gradualRolloutPercentage` | The share of users that get it first. | everyone |
| `deletePendingSubmission` | Deletes a pending submission instead of refusing. | `false` |
| `deleteOldPackages` | Removes the packages of the previous submission. | `true` |
| `releaseNotes` | The "What's new" text. | none |
| `waitForCertification` | Waits until the submission is certified. | `false` |
| `waits` | The pauses between the status checks. | `defaultMicrosoftStoreWaits` |

### `microsoftStoreCliUpload`

| Setting | What it does | Default |
| --- | --- | --- |
| `inputPath` | The package or project, or an `https://` URL. | required |
| `appId` | The Store ID of the app. | `msstore`'s own |
| `flightId` | The flight to publish to. | none |
| `packageRolloutPercentage` | The share of users that get it first, 1 to 100. | everyone |
| `noCommit` | Leaves the submission uncommitted. | `false` |
| `extraArgs` | Arguments added to `msstore publish`. | none |

### `directReleaseUpload`

| `DirectReleaseConfig` | What it does | Default |
| --- | --- | --- |
| `tag` | The tag of the release. | required |
| `assets` | The files to attach. | required |
| `title` | The title of a release the run creates. | the tag |
| `releaseNotes` | The text of a release the run creates. | empty |
| `version` | The version those notes are looked up for. | the tag without its `v` |
| `generateChecksums` | Attaches a list of SHA-256 sums. | `true` |
| `checksumFileName` | The name of that list. | `SHA256SUMS.txt` |
| `prerelease` | Creates the release as a prerelease. | `false` |
| `draft` | Creates it as a draft. | `false` |
| `latest` | Marks it, or not, as the latest release. | GitHub decides |
| `clobber` | Replaces assets of the same name. | `true` |
| `repository` | `OWNER/REPO` or `HOST/OWNER/REPO`. | the one `gh` finds |
| `target` | The branch or commit a missing tag is created at. | the default branch |

The title, the notes, `prerelease`, `draft`, `latest` and `target` are of a
release the run creates; an existing release only gets the assets.

## Exit codes

| Code | Here | What to do |
| --- | --- | --- |
| `0` | The package is built, submitted, or attached to the release. | |
| `1` | A step failed; no submission was committed. | Fix the cause the message names and run again. |
| `2` | Refused before it started: not Windows, a setting, a secret, a file, a pending submission, a version the Store has. | Fix what the message names. |
| `3` | `signtool`, `MakeAppx`, `ISCC.exe`, `wix`, `msstore` or `gh` is not found. | Install it, or give its path. |
| `4` | `microsoftStoreUpload`: the submission was committed, or may have been, and what followed failed or timed out. | Do not run again. Open the submission in Partner Center. With `deletePendingSubmission: true` a second run would delete it. |
| `4` | `microsoftStoreCliUpload`: stopped while `msstore publish` was committing. | Check Partner Center before running again. |
| `4` | `directReleaseUpload`: the assets are not all there, on a release the run created, or on an existing one whose files it was replacing, which may then be gone. | Run again: it uploads to the release. |

The build verbs never answer `4`: they can be run again.
