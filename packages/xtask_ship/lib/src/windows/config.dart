/// Configuration models for Windows code signing, MSIX and installer
/// packaging.
library;

import '../common/secret.dart';

/// Default DigiCert RFC 3161 timestamp server for Authenticode signing.
const defaultWindowsTimestampUrl = 'http://timestamp.digicert.com';

/// Default Microsoft Azure Trusted Signing RFC 3161 timestamp server.
const defaultAzureTrustedTimestampUrl = 'http://timestamp.acs.microsoft.com';

/// Strategy for Authenticode-signing Windows binaries and installers.
sealed class WindowsSigner {
  const WindowsSigner();
}

/// Signs Windows binaries using a PKCS#12 (`.pfx`) certificate bundle.
///
/// When [ephemeralCertStore] is `true` (the default), the certificate is
/// imported into `CurrentUser\My` via PowerShell with the password passed
/// only through the child process environment (never CLI arguments),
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
