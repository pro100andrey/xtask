# Windows: Authenticode, MSIX/Installers, Microsoft Store, and Direct Releases

`xtask_ship` supports Authenticode code signing, MSIX and Inno Setup/WiX
installer packaging, Microsoft Store Partner Center submissions (REST API and
`msstore` CLI), and cross-platform direct GitHub Releases with SHA-256
checksums.

## Code Signing (`withWindowsSigning`)

`withWindowsSigning` locates `signtool.exe` (via `PATH` or Windows Kits root
scanning via `locateWindowsSdkTool`, falling back from `x64` to `arm64` and
`x86` when needed) and supports four `WindowsSigner` strategies:

| Strategy | How it signs |
| --- | --- |
| `PfxSigner` | Default `ephemeralCertStore: true` imports `.pfx` into `CurrentUser\My` via PowerShell (`powershell.exe` or `pwsh.exe`) with the password passed strictly through the child environment (never CLI arguments), signs by SHA-1 thumbprint (`/s My`), and removes the certificate from `CurrentUser\My` in `finally` (including on interruption) only if newly imported — pre-existing certificates are preserved. |
| `AzureTrustedSigner` | Writes `metadata.json` (`Endpoint`, `CodeSigningAccountName`, `CertificateProfileName`) into scratch and invokes `signtool sign /dlib <Azure.CodeSigning.Dlib.dll> /dmdf <metadata.json>` with Microsoft's RFC 3161 timestamp server (`http://timestamp.acs.microsoft.com`). |
| `StoreThumbprintSigner` | Signs with a certificate already installed in a Windows certificate store by 40-char SHA-1 thumbprint (`/sha1`). |
| `CustomSignCommand` | Invokes a caller-supplied argument vector builder (for hardware HSM / cloud KMS signers). |

Every `signtool.exe` invocation timestamps signatures with RFC 3161 (`/tr` +
`/td SHA256`). Use `verifyWindowsSignature` (`signtool verify /pa /v`) to
confirm signatures after signing.

## MSIX & Installer Packaging

- **4-part MSIX version rules:** `AppVersion.msixStoreVersion` validates each
  component is in `0..65535` and forces the 4th component to `0`
  (`Major.Minor.Patch.0`), which Microsoft Store Partner Center reserves.
  `AppVersion.msixSideloadVersion` produces `Major.Minor.Patch.Build` when
  `0 <= buildNumber <= 65535`.
- **`windowsBuildMsix` (`buildWindowsMsix`):** Runs `flutter build windows
  --release` when needed (forwarding `dartDefines` as `Map<String, String>` and
  `dartDefineFromFile` as `List<String>`), generates an XML-1.0-validated
  `AppxManifest.xml` (`generateAppxManifestXml`) with XSD-ordered
  `<Capabilities>`, packages via `MakeAppx.exe` (`MsixPackagingTool.makeAppx`)
  or `dart run msix:create --build-windows false --version ...`
  (`MsixPackagingTool.dartMsix`), signs sideload builds when
  `forMicrosoftStore: false` (Store builds are re-signed by Microsoft on
  ingestion), and validates the archive via `verifyWindowsArtifact` (pure-Dart
  `ZipReader` reading `AppxManifest.xml`).
- **`windowsBuildInstaller` (`buildWindowsInstaller`):** Signs application
  binaries first (`binariesToSign`), compiles either an Inno Setup script
  (`InnoSetupConfig` -> `ISCC.exe`) or WiX v4+ sources (`WixInstallerConfig`
  -> `wix build` for `x86`, `x64`, or `arm64`), then Authenticode-signs and
  verifies the resulting `.exe` or `.msi` installer.

## Microsoft Store Submissions

### Partner Center REST API (`microsoftStoreUpload`)

`microsoftStoreUpload` (`uploadToMicrosoftStore`) authenticates with Azure AD
(`MicrosoftStoreAuth.env()`: `MS_STORE_TENANT_ID`, `MS_STORE_CLIENT_ID`,
`MS_STORE_CLIENT_SECRET`) and drives the Partner Center Submission API v1.0 via
`MicrosoftStoreClient` (works from any OS):

1. Pre-flight validates package extension (`.msix`, `.msixbundle`, `.appx`,
   `.appxbundle`, or `.msixupload`) and localized release notes (<= 1,500
   characters per locale).
2. Refuses an existing pending submission unless `deletePendingSubmission: true`.
3. Creates a submission, streams `.msix`/`.appx` inputs into a `.msixupload`
   ZIP via `ZipWriter.writeSingleStoredFile` without buffering the whole package
   in RAM, updates existing listing release notes and publish settings
   (`MicrosoftStorePublishMode.immediate`, `manual`, or `specificDate`, plus
   optional `gradualRolloutPercentage` nested under `packageDeliveryOptions`),
   normalizes Partner Center SAS query `+` characters to `%2B`, and streams the
   `.msixupload` to the Azure Blob SAS URL (single-shot `Put Blob` up to 32 MiB
   `chunkThresholdBytes`, or automatic chunked 4 MiB `Put Block` + `Put Block
   List` uploads for larger packages, with query tokens redacted from logs and
   errors).
4. Commits the submission and optionally polls certification status via
   `pollUntil` until `Published` (or `PendingPublication` for `manual` and
   `specificDate` publish modes). If commit succeeded and polling fails or
   times out, returns `ExitCode.continuationFailed` (`4`).

### `msstore` CLI (`microsoftStoreCliUpload`)

`microsoftStoreCliUpload` (`msstoreCliUpload`) wraps Microsoft's official
`msstore publish` CLI for teams already configured with `msstore reconfigure`:

- Local `.msix`, `.msixbundle`, `.msixupload`, `.appx`, and `.appxbundle`
  packages are passed via `-i <path>`.
- HTTPS download URLs (for developer-hosted Win32/PWA listings), `.exe`/`.msi`
  installers, and project directories are passed positionally.
- `packageRolloutPercentage` accepts an integer (`1..100`) passed as `-prp`.
- Non-zero `msstore` exit codes normalize to `ExitCode.taskFailed` (`1`), while
  a missing `msstore` binary returns `ExitCode.missingTool` (`3`).

## Direct GitHub Releases

`directReleaseUpload` (`shipDirectRelease`) publishes release artifacts from
any platform (macOS `.dmg`, Windows `.exe`/`.msi`/`.msix`, Linux `.AppImage` /
`.tar.gz`, Android `.apk`) to GitHub Releases via `gh`:

- Computes streaming SHA-256 digests (`generateSha256Sums`) and attaches
  `SHA256SUMS.txt` alongside the declared assets.
- Passes release notes over `stdin` (`--notes-file -`) so Unicode and shell
  metacharacters are preserved on Windows and POSIX alike.
- Updates an existing release with `gh release upload` (with `--clobber` by
  default) or creates a new one with `gh release create`.

## Example `xtask.yaml`

```yaml
version: 1

secret-env:
  - WINDOWS_PFX_BASE64
  - WINDOWS_PFX_PASSWORD
  - MS_STORE_TENANT_ID
  - MS_STORE_CLIENT_ID
  - MS_STORE_CLIENT_SECRET

tasks:
  build-msix:
    desc: build a Windows MSIX package for Microsoft Store
    platforms: [windows]
    do: build-msix

  upload-ms-store:
    desc: submit MSIX package to Microsoft Store Partner Center
    needs: [build-msix]
    do: upload-ms-store

  build-installer:
    desc: compile and sign Windows Inno Setup installer
    platforms: [windows]
    do: build-installer

  release-github:
    desc: publish signed release artifacts and SHA256SUMS.txt to GitHub
    needs: [build-installer]
    do: release-github
```
