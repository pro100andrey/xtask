# Windows, the Microsoft Store and GitHub releases

The Windows build verbs sign with Authenticode and package an `.msix` or an
installer; they need Windows and the Windows SDK, and refuse with `2`
anywhere else. Submitting to the Microsoft Store through its API and
publishing a GitHub release work from any machine.

## Signing

Every signing verb takes a `WindowsSigner`:

| Signer | Signs with |
| --- | --- |
| `PfxSigner` | A `.pfx` and its password. For the run the certificate is imported into the current user's certificate store and used by thumbprint, so the password reaches PowerShell through its environment and never `signtool`'s command line. A certificate that was already in the store is left there afterwards; one the run imported is removed, after Ctrl-C too. |
| `AzureTrustedSigner` | Azure Trusted Signing, through Microsoft's signing dlib (`dlibPath`). The dlib signs in to Azure the way the Azure SDK does: environment variables such as `AZURE_TENANT_ID`, `AZURE_CLIENT_ID` and `AZURE_CLIENT_SECRET`, or a managed identity. |
| `StoreThumbprintSigner` | A certificate already installed on the machine, by its SHA-1 thumbprint. |
| `CustomSignCommand` | A command you build yourself, for a hardware token or a cloud key the others do not cover. |

```dart
const signer = PfxSigner(
  pfx: EnvSecret('WINDOWS_PFX_BASE64', encoding: SecretEncoding.base64),
  password: EnvSecret('WINDOWS_PFX_PASSWORD'),
);
```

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

```dart
const msixConfig = MsixConfig(
  identityName: 'Example.MyApp',
  publisher: 'CN=00000000-0000-0000-0000-000000000000',
  displayName: 'My App',
  publisherDisplayName: 'Example',
  executable: 'myapp.exe',
  logoPath: r'Assets\StoreLogo.png',
);
```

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

### Before the first run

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

```dart
'release-github': directReleaseUpload(
  const DirectReleaseConfig(
    tag: 'v2.3.4',
    assets: ['dist/MyApp-setup.exe', 'dist/MyApp.dmg'],
    releaseNotes: ChangelogReleaseNotes(),
  ),
),
```

It writes a `SHA256SUMS.txt` of the assets and attaches it too. `gh` reads
`#` in an asset path as the start of a label and `*`, `?`, `[` (and `\` on
POSIX hosts) as a pattern, so upload paths with those characters refuse with
`2`. When the release
exists, the assets are added to it, replacing ones of the same name
(with `clobber: false`, `gh` fails instead); when it does not, it is created, at
`target` if the tag does not exist yet. On CI, `gh` needs a token with write
access to the repository in `GH_TOKEN`.

If the release was created and uploading an asset failed, the run answers
`4`: the release exists, and running again uploads the rest to it.

## Example

```dart
'build-msix': windowsBuildMsix(
  config: msixConfig,
  outputPath: 'build/MyApp.msix',
),
'ship-windows': microsoftStoreUpload(
  target: const MicrosoftStoreTarget(
    applicationId: '9NBLGGH4R315',
    releaseNotes: ChangelogReleaseNotes(),
  ),
  packagePath: 'build/MyApp.msix',
),
```

```yaml
version: 1

secret-env:
  - WINDOWS_PFX_BASE64
  - WINDOWS_PFX_PASSWORD
  - MS_STORE_CLIENT_SECRET

tasks:
  build-msix:
    desc: build the MSIX package for the Microsoft Store
    platforms: [windows]
    do: build-msix

  ship-windows:
    desc: submit the MSIX to the Microsoft Store
    needs: [build-msix]
    do: ship-windows

  release-github:
    desc: publish the installers and SHA256SUMS.txt to a GitHub release
    do: release-github
```
