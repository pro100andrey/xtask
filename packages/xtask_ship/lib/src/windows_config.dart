/// Configuration models for Windows code signing, MSIX and installer
/// packaging, Microsoft Store Partner Center submissions, and cross-platform
/// direct GitHub Releases.
library;

import 'release_notes.dart';
import 'secret.dart';

/// Default DigiCert RFC 3161 timestamp server for Authenticode signing.
const defaultWindowsTimestampUrl = 'http://timestamp.digicert.com';

/// Default Microsoft Azure Trusted Signing RFC 3161 timestamp server.
const defaultAzureTrustedTimestampUrl = 'http://timestamp.acs.microsoft.com';

/// Default bounded wait schedule when polling Microsoft Store certification
/// status.
const defaultMicrosoftStoreWaits = <Duration>[
  Duration.zero,
  Duration(seconds: 15),
  Duration(seconds: 30),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
];

/// Strategy for Authenticode-signing Windows binaries and installers.
sealed class WindowsSigner {
  const WindowsSigner();
}

/// Signs Windows binaries using a PKCS#12 (`.pfx`) certificate bundle.
///
/// When [ephemeralCertStore] is `true` (the default), the certificate is
/// imported into `CurrentUser\My` via PowerShell with the password passed
/// strictly through the child process environment (never CLI arguments),
/// signed by SHA-1 thumbprint, and deleted from `CurrentUser\My` in a
/// `finally` block (only when newly imported; pre-existing certificates are
/// preserved).
final class PfxSigner extends WindowsSigner {
  /// Creates a [PfxSigner].
  const PfxSigner({
    required this.pfx,
    required this.password,
    this.timestampUrl = defaultWindowsTimestampUrl,
    this.ephemeralCertStore = true,
    this.digestAlgorithm = 'SHA256',
  });

  /// Secret source yielding the raw `.pfx` certificate bytes.
  final SecretSource pfx;

  /// Secret source yielding the UTF-8 password protecting [pfx].
  final SecretSource password;

  /// RFC 3161 timestamp server URL passed to `signtool sign /tr`.
  final String timestampUrl;

  /// Whether to import [pfx] ephemerally into `CurrentUser\My` so the password
  /// never appears in `signtool.exe` command-line arguments.
  final bool ephemeralCertStore;

  /// File and timestamp digest algorithm passed to `/fd` and `/td`.
  final String digestAlgorithm;

  @override
  String toString() =>
      'PfxSigner(ephemeralCertStore: $ephemeralCertStore, '
      'digestAlgorithm: $digestAlgorithm, timestampUrl: $timestampUrl)';
}

/// Signs Windows binaries using Microsoft Azure Trusted Signing (Artifact
/// Signing) via `signtool.exe` and `Azure.CodeSigning.Dlib.dll`.
final class AzureTrustedSigner extends WindowsSigner {
  /// Creates an [AzureTrustedSigner].
  const AzureTrustedSigner({
    required this.endpoint,
    required this.codeSigningAccountName,
    required this.certificateProfileName,
    required this.dlibPath,
    this.timestampUrl = defaultAzureTrustedTimestampUrl,
    this.digestAlgorithm = 'SHA256',
  });

  /// Regional Azure Trusted Signing HTTPS endpoint URL.
  final String endpoint;

  /// Azure Trusted Signing account name written to `metadata.json`.
  final String codeSigningAccountName;

  /// Certificate profile name written to `metadata.json`.
  final String certificateProfileName;

  /// Path to `Azure.CodeSigning.Dlib.dll` passed to `signtool sign /dlib`.
  final String dlibPath;

  /// RFC 3161 timestamp server URL passed to `signtool sign /tr`.
  final String timestampUrl;

  /// File and timestamp digest algorithm passed to `/fd` and `/td`.
  final String digestAlgorithm;

  @override
  String toString() =>
      'AzureTrustedSigner(endpoint: $endpoint, '
      'account: $codeSigningAccountName, profile: $certificateProfileName)';
}

/// Signs Windows binaries using an existing certificate already installed in a
/// Windows certificate store, selected by its 40-character SHA-1 [thumbprint].
final class StoreThumbprintSigner extends WindowsSigner {
  /// Creates a [StoreThumbprintSigner].
  const StoreThumbprintSigner({
    required this.thumbprint,
    this.storeName,
    this.timestampUrl = defaultWindowsTimestampUrl,
    this.digestAlgorithm = 'SHA256',
  });

  /// 40-character hexadecimal SHA-1 certificate thumbprint.
  final String thumbprint;

  /// Optional certificate store name passed to `signtool sign /s` (for example
  /// `My`).
  final String? storeName;

  /// RFC 3161 timestamp server URL passed to `signtool sign /tr`.
  final String timestampUrl;

  /// File and timestamp digest algorithm passed to `/fd` and `/td`.
  final String digestAlgorithm;

  @override
  String toString() =>
      'StoreThumbprintSigner(thumbprint: $thumbprint, '
      'storeName: ${storeName ?? '<default>'})';
}

/// Signs Windows binaries by invoking a caller-supplied command builder.
final class CustomSignCommand extends WindowsSigner {
  /// Creates a [CustomSignCommand] whose [buildArgv] returns the full process
  /// argument vector (executable first) to sign `filePath`.
  const CustomSignCommand(this.buildArgv);

  /// Returns the command-line argument vector used to sign `filePath`.
  final List<String> Function(String filePath) buildArgv;
}

/// Packaging metadata for generating `AppxManifest.xml` and building a Windows
/// `.msix` package.
final class MsixConfig {
  /// Creates an [MsixConfig].
  const MsixConfig({
    required this.identityName,
    required this.publisher,
    required this.displayName,
    required this.publisherDisplayName,
    required this.executable,
    this.architecture = 'x64',
    this.forMicrosoftStore = true,
    this.logoPath,
    this.description,
    this.capabilities = const <String>['runFullTrust'],
    this.minOsVersion = '10.0.17763.0',
    this.maxOsVersionTested = '10.0.22621.0',
  });

  /// Package identity name (`Identity/@Name`, for example `Acme.MyApp`).
  final String identityName;

  /// Publisher distinguished name (`Identity/@Publisher`, for example
  /// `CN=12345678-ABCD-...` for Microsoft Store).
  final String publisher;

  /// Human-readable application display name.
  final String displayName;

  /// Human-readable publisher display name.
  final String publisherDisplayName;

  /// Relative executable path inside the MSIX root (for example `my_app.exe`).
  final String executable;

  /// Target processor architecture (`x64`, `arm64`, `x86`, or `neutral`).
  final String architecture;

  /// Whether the `.msix` targets Microsoft Store ingestion.
  ///
  /// When `true`, the 4th version component is forced to `0`
  /// (`Major.Minor.Patch.0`) and local Authenticode signing is skipped because
  /// Microsoft Store re-signs packages on ingestion.
  final bool forMicrosoftStore;

  /// Optional relative path to the package logo inside the MSIX archive
  /// (defaults to `Assets\StoreLogo.png` in the generated manifest).
  final String? logoPath;

  /// Optional application description placed on `<uap:VisualElements>`.
  final String? description;

  /// Capability names declared in `<Capabilities>` (for example
  /// `['runFullTrust', 'internetClient']`).
  final List<String> capabilities;

  /// Minimum supported Windows 10/11 OS version
  /// (`TargetDeviceFamily/@MinVersion`).
  final String minOsVersion;

  /// Maximum tested Windows OS version (`TargetDeviceFamily/@MaxVersionTested`).
  final String maxOsVersionTested;
}

/// Strategy for packaging a Windows MSIX archive.
enum MsixPackagingTool {
  /// Stages files with a generated `AppxManifest.xml` and runs `MakeAppx.exe`.
  makeAppx,

  /// Invokes `dart run msix:create` in the project directory.
  dartMsix,
}

/// Configuration for building a traditional Windows installer (`.exe` or
/// `.msi`).
sealed class WindowsInstallerConfig {
  const WindowsInstallerConfig();

  /// Expected path of the compiled installer artifact.
  String get outputPath;
}

/// Inno Setup compiler (`ISCC.exe`) configuration.
final class InnoSetupConfig extends WindowsInstallerConfig {
  /// Creates an [InnoSetupConfig].
  const InnoSetupConfig({
    required this.scriptPath,
    required this.outputPath,
    this.defines = const <String, String>{},
    this.outputDir,
    this.isccPath,
  });

  /// Path to the `.iss` Inno Setup script.
  final String scriptPath;

  @override
  final String outputPath;

  /// Preprocessor defines passed as `/D<key>=<value>` to `ISCC.exe`.
  final Map<String, String> defines;

  /// Optional output directory override passed as `/O<dir>` to `ISCC.exe`.
  final String? outputDir;

  /// Optional explicit path to `ISCC.exe` (falls back to `PATH` lookup).
  final String? isccPath;
}

/// WiX Toolset v4+ (`wix build`) configuration.
final class WixInstallerConfig extends WindowsInstallerConfig {
  /// Creates a [WixInstallerConfig].
  const WixInstallerConfig({
    required this.sourcePaths,
    required this.outputPath,
    this.defines = const <String, String>{},
    this.extensions = const <String>[],
    this.architecture = 'x64',
    this.wixPath,
  });

  /// WiX `.wxs` source file paths passed to `wix build`.
  final List<String> sourcePaths;

  @override
  final String outputPath;

  /// Preprocessor variables passed as `-d <key>=<value>` to `wix build`.
  final Map<String, String> defines;

  /// Optional WiX extension names or paths passed as `-ext <extension>`.
  final List<String> extensions;

  /// Target installer architecture passed to `-arch` (`x86`, `x64`, or
  /// `arm64`; default `x64`).
  final String architecture;

  /// Optional explicit path to `wix` / `wix.exe` (falls back to `PATH` lookup).
  final String? wixPath;
}

/// Azure AD (Microsoft Entra ID) service-principal credentials for the
/// Microsoft Store Submission API.
final class MicrosoftStoreAuth {
  /// Creates a [MicrosoftStoreAuth] from explicit [SecretSource]s.
  const MicrosoftStoreAuth({
    required SecretSource tenantId,
    required SecretSource clientId,
    required SecretSource clientSecret,
  }) : _sources = (
         tenantId: tenantId,
         clientId: clientId,
         clientSecret: clientSecret,
       ),
       _envSpec = null;

  /// Reads Microsoft Store credentials from environment variables.
  ///
  /// Defaults to `MS_STORE_TENANT_ID`, `MS_STORE_CLIENT_ID`, and
  /// `MS_STORE_CLIENT_SECRET`.
  const MicrosoftStoreAuth.env({
    String tenantId = 'MS_STORE_TENANT_ID',
    String clientId = 'MS_STORE_CLIENT_ID',
    String clientSecret = 'MS_STORE_CLIENT_SECRET',
  }) : _sources = null,
       _envSpec = (
         tenantId: tenantId,
         clientId: clientId,
         clientSecret: clientSecret,
       );

  final ({
    SecretSource tenantId,
    SecretSource clientId,
    SecretSource clientSecret,
  })?
  _sources;

  final ({String tenantId, String clientId, String clientSecret})? _envSpec;

  /// Source of the Azure AD tenant ID.
  SecretSource get tenantId =>
      _sources?.tenantId ?? EnvSecret(_envSpec!.tenantId);

  /// Source of the Azure AD application (client) ID.
  SecretSource get clientId =>
      _sources?.clientId ?? EnvSecret(_envSpec!.clientId);

  /// Source of the Azure AD client secret.
  SecretSource get clientSecret =>
      _sources?.clientSecret ?? EnvSecret(_envSpec!.clientSecret);

  @override
  String toString() =>
      'MicrosoftStoreAuth(tenantId: $tenantId, clientId: $clientId, '
      'clientSecret: <redacted>)';
}

/// Target publish timing for a Microsoft Store submission.
enum MicrosoftStorePublishMode {
  /// Publish automatically as soon as certification passes.
  immediate('Immediate'),

  /// Hold after certification until manually published in Partner Center.
  manual('Manual'),

  /// Publish automatically at `MicrosoftStoreTarget.targetPublishDate`.
  specificDate('SpecificDate');

  const MicrosoftStorePublishMode(this.apiValue);

  /// Exact enum string expected by the Partner Center Submission API.
  final String apiValue;
}

/// Target configuration for uploading a package to Microsoft Store Partner
/// Center.
final class MicrosoftStoreTarget {
  /// Creates a [MicrosoftStoreTarget].
  const MicrosoftStoreTarget({
    required this.applicationId,
    this.auth = const MicrosoftStoreAuth.env(),
    this.publishMode = MicrosoftStorePublishMode.immediate,
    this.targetPublishDate,
    this.gradualRolloutPercentage,
    this.deletePendingSubmission = false,
    this.deleteOldPackages = true,
    this.releaseNotes,
    this.waitForCertification = false,
    this.waits = defaultMicrosoftStoreWaits,
  });

  /// Partner Center Store ID (for example `9NBLGGH4R315`).
  final String applicationId;

  /// Azure AD OAuth2 client-credentials configuration.
  final MicrosoftStoreAuth auth;

  /// When the certified submission should be published.
  final MicrosoftStorePublishMode publishMode;

  /// Scheduled UTC publish timestamp required when [publishMode] is
  /// [MicrosoftStorePublishMode.specificDate].
  final DateTime? targetPublishDate;

  /// Optional initial gradual package rollout percentage (`0 < p <= 100`).
  final double? gradualRolloutPercentage;

  /// Whether to delete an existing pending submission before creating a new
  /// one. Defaults to `false` so concurrent work is not silently discarded.
  final bool deletePendingSubmission;

  /// Whether to mark previously uploaded packages as `PendingDelete` when
  /// attaching the new package.
  final bool deleteOldPackages;

  /// Optional localized release notes applied to existing `listings.<locale>`
  /// entries.
  final ReleaseNotesSource? releaseNotes;

  /// Whether to poll `/submissions/{id}/status` after committing until
  /// `Published` (or `PendingPublication` when [publishMode] is not
  /// [MicrosoftStorePublishMode.immediate]) or terminal failure.
  final bool waitForCertification;

  /// Bounded polling wait schedule used when [waitForCertification] is `true`.
  final List<Duration> waits;
}

/// Configuration for cross-platform direct distribution via a GitHub Release
/// with optional `SHA256SUMS.txt` checksum generation.
final class DirectReleaseConfig {
  /// Creates a [DirectReleaseConfig].
  const DirectReleaseConfig({
    required this.tag,
    required this.assets,
    this.title,
    this.generateChecksums = true,
    this.checksumFileName = 'SHA256SUMS.txt',
    this.releaseNotes,
    this.version,
    this.prerelease = false,
    this.draft = false,
    this.latest,
    this.clobber = true,
    this.repository,
    this.target,
  });

  /// Git tag of the GitHub Release (for example `v1.2.3`).
  final String tag;

  /// Optional human-readable release title (defaults to [tag]).
  final String? title;

  /// Local paths of release assets to attach (relative to repository root or
  /// absolute).
  final List<String> assets;

  /// Whether to generate and upload a SHA-256 checksum manifest alongside
  /// [assets].
  final bool generateChecksums;

  /// Filename of the generated checksum manifest (defaults to
  /// `SHA256SUMS.txt`).
  final String checksumFileName;

  /// Optional release notes source passed to
  /// `gh release create --notes-file -`.
  final ReleaseNotesSource? releaseNotes;

  /// Optional version string forwarded to [releaseNotes] (defaults to [tag]
  /// with any leading `v` stripped).
  final String? version;

  /// Whether to mark the GitHub Release as a prerelease (`--prerelease`).
  final bool prerelease;

  /// Whether to create the GitHub Release as a draft (`--draft`).
  final bool draft;

  /// Optional explicit latest-release flag (`--latest` / `--latest=false`).
  final bool? latest;

  /// Whether to overwrite existing assets with the same name (`--clobber`).
  final bool clobber;

  /// Optional GitHub repository override (`[HOST/]OWNER/REPO`) passed to
  /// `--repo`.
  final String? repository;

  /// Optional commitish (branch name or full SHA) the tag is created at,
  /// passed as `--target` to `gh release create`.
  ///
  /// Without it `gh` tags the head of the repository's default branch when
  /// the tag does not exist yet, which is not the commit that was built.
  final String? target;
}
