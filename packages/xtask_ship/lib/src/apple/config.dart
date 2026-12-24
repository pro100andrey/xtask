/// Configuration models for Apple (iOS and macOS) code signing, building,
/// notarization, TestFlight distribution, and App Store Connect releases.
library;

import '../common/release_notes.dart';
import '../common/secret.dart';
import 'asc_auth.dart';

/// Default polling backoff schedule while waiting for App Store Connect to
/// finish processing an uploaded build (20 attempts, ~15 minutes total).
const defaultAppleBuildProcessingWaits = <Duration>[
  Duration.zero,
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 30),
  Duration(seconds: 30),
  Duration(seconds: 30),
  Duration(seconds: 45),
  Duration(seconds: 45),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
];

/// Target Apple operating system platform.
enum ApplePlatform {
  /// iOS / iPadOS (`.ipa` bundles).
  ios(ascValue: 'IOS', altoolType: 'ios'),

  /// macOS (`.pkg`, `.dmg`, `.zip`, `.app` bundles).
  macos(ascValue: 'MAC_OS', altoolType: 'macos');

  const ApplePlatform({required this.ascValue, required this.altoolType});

  /// App Store Connect REST API v1 `Platform` enum value (`IOS` or `MAC_OS`).
  final String ascValue;

  /// Platform type argument accepted by `xcrun altool --type` (`ios` or
  /// `macos`).
  final String altoolType;
}

/// Export distribution method written to Xcode 15.4+ `ExportOptions.plist`.
enum AppleExportMethod {
  /// App Store Connect / TestFlight distribution (`app-store-connect`).
  appStoreConnect('app-store-connect'),

  /// Ad Hoc distribution (`release-testing`, called `ad-hoc` before Xcode
  /// 15.4).
  adHoc('release-testing'),

  /// Development signing (`debugging`, called `development` before Xcode
  /// 15.4).
  development('debugging'),

  /// Enterprise in-house distribution (`enterprise`).
  enterprise('enterprise'),

  /// Direct macOS distribution signed with Developer ID (`developer-id`).
  developerId('developer-id'),

  /// Direct macOS application export (`mac-application`).
  macApplication('mac-application');

  const AppleExportMethod(this.plistValue);

  /// Xcode 15.4+ `ExportOptions.plist` `<string>` value for `<key>method</key>`.
  ///
  /// The names are the ones `flutter_tools` writes for Xcode 15.4 and later
  /// (`build_ios.dart`, `_getVersionAppropriateExportMethod`); Xcode still
  /// reads the older `ad-hoc` and `development` as aliases.
  final String plistValue;
}

/// Credentials and signing material installed into an ephemeral macOS keychain
/// for the duration of an Apple build or signing operation.
final class AppleSigningConfig {
  /// Creates an [AppleSigningConfig].
  const AppleSigningConfig({
    required this.certificateP12,
    required this.certificatePassword,
    this.installerCertificateP12,
    this.installerCertificatePassword,
    this.wwdrCertificates = const [],
    this.provisioningProfiles = const [],
    this.signingIdentity,
    this.installerIdentity,
    this.teamId,
  });

  /// PKCS#12 (`.p12`) signing certificate and private key bundle.
  final SecretSource certificateP12;

  /// Passphrase protecting [certificateP12].
  final SecretSource certificatePassword;

  /// Optional PKCS#12 (`.p12`) installer certificate and private key bundle
  /// (for example `Mac Installer Distribution` / `3rd Party Mac Developer
  /// Installer`) imported into the ephemeral keychain alongside
  /// [certificateP12] for signing Mac App Store `.pkg` installers via
  /// `productbuild`.
  final SecretSource? installerCertificateP12;

  /// Passphrase protecting [installerCertificateP12].
  ///
  /// Must be provided whenever [installerCertificateP12] is non-null.
  final SecretSource? installerCertificatePassword;

  /// Optional Apple WWDR intermediate certificates (`.cer`) to import alongside
  /// [certificateP12].
  final List<SecretSource> wwdrCertificates;

  /// Optional `.mobileprovision` / `.provisionprofile` files to inspect and
  /// install for the signing session. A Mac App Store `.pkg` also carries the
  /// one that fits the app and each app extension in it.
  final List<SecretSource> provisioningProfiles;

  /// Code signing identity name or SHA-1 hash (for example
  /// `Apple Distribution: Example Inc (TEAM123456)` or
  /// `Developer ID Application: Example Inc (TEAM123456)`).
  final String? signingIdentity;

  /// macOS installer signing identity for `productbuild --sign` (for example
  /// `3rd Party Mac Developer Installer: Example Inc (TEAM123456)`).
  final String? installerIdentity;

  /// Apple Developer Team ID (10-character alphanumeric identifier).
  final String? teamId;

  @override
  String toString() =>
      'AppleSigningConfig(certificateP12: $certificateP12, '
      'hasInstallerCertificate: ${installerCertificateP12 != null}, '
      'wwdrCertificates: ${wwdrCertificates.length}, '
      'provisioningProfiles: ${provisioningProfiles.length}, '
      'teamId: $teamId)';
}

/// How `buildIosIpa` turns the Flutter project into an `.ipa`.
sealed class IosBuildMethod {
  const IosBuildMethod();
}

/// `flutter build ipa`, which archives and exports in one step.
final class FlutterIpaBuild extends IosBuildMethod {
  /// Creates a [FlutterIpaBuild].
  const FlutterIpaBuild();
}

/// `xcodebuild archive` and `-exportArchive`, for a project whose signing
/// `flutter build ipa` does not handle.
///
/// `flutter build ios --config-only` runs first, so the archive is built with
/// the version and the options of the run.
final class XcodebuildArchive extends IosBuildMethod {
  /// Creates an [XcodebuildArchive].
  const XcodebuildArchive({
    this.configuration = 'Release',
    this.archivePath,
    this.exportPath,
    this.extraArgs = const [],
  });

  /// Xcode build configuration; its name also tells the `flutter` build mode.
  final String configuration;

  /// Where to keep the `.xcarchive`; a scratch directory when null.
  final String? archivePath;

  /// Where `-exportArchive` writes the `.ipa`; `build/ios/ipa` of the project
  /// when null.
  final String? exportPath;

  /// Arguments appended to `xcodebuild archive`, such as `KEY=VALUE` build
  /// settings. Those of `flutter` are `FlutterBuildOptions.extraArgs`.
  final List<String> extraArgs;
}

/// Who picks the provisioning profiles of an export.
enum AppleSigningStyle {
  /// Xcode manages them.
  automatic,

  /// The run names them.
  manual,
}

/// What `ExportOptions.plist` says beyond the method and team of the
/// [AppleApp].
final class IosExportOptions {
  /// Creates [IosExportOptions].
  const IosExportOptions({
    this.signingStyle,
    this.provisioningProfiles,
    this.stripSwiftSymbols = true,
    this.uploadSymbols = true,
    this.manageAppVersionAndBuildNumber = false,
  });

  /// [AppleSigningStyle.manual] when null and the app has `signing` or
  /// [provisioningProfiles] is not empty, else [AppleSigningStyle.automatic].
  final AppleSigningStyle? signingStyle;

  /// Profile name or UUID per bundle identifier, for manual signing.
  final Map<String, String>? provisioningProfiles;

  /// `stripSwiftSymbols` of the plist.
  final bool stripSwiftSymbols;

  /// `uploadSymbols` of the plist.
  final bool uploadSymbols;

  /// `manageAppVersionAndBuildNumber` of the plist.
  final bool manageAppVersionAndBuildNumber;
}

/// How the `.app` of a macOS package is come by and code-signed.
final class MacosSignOptions {
  /// Creates [MacosSignOptions].
  const MacosSignOptions({
    this.appBundlePath,
    this.skipBuild = false,
    this.signingIdentity,
    this.entitlementsPath,
    this.nestedEntitlements = const {},
    this.hardenedRuntime = true,
  });

  /// The `.app` to sign and pack; found in the project's build output when
  /// null.
  final String? appBundlePath;

  /// Whether to pack what is already built, without `flutter build macos`.
  final bool skipBuild;

  /// `codesign` identity of the app; the one of [AppleApp.signing] when null.
  final String? signingIdentity;

  /// Entitlements file of the app; the app keeps its own when null.
  final String? entitlementsPath;

  /// Entitlements files of nested bundles, by path inside the app or by name.
  final Map<String, String> nestedEntitlements;

  /// Whether to sign with `--options runtime`.
  final bool hardenedRuntime;
}

/// Declarative descriptor of an iOS or macOS application to build, sign,
/// notarize, or upload to App Store Connect.
final class AppleApp {
  /// Creates an [AppleApp].
  const AppleApp({
    required this.bundleId,
    required this.teamId,
    required this.platform,
    this.exportMethod = AppleExportMethod.appStoreConnect,
    this.ascApiKey,
    this.signing,
    this.projectDir = '.',
    this.appleId,
    this.flavor,
    this.scheme,
    this.workspace,
  });

  /// Reverse-DNS bundle identifier (for example `com.example.myapp`).
  final String bundleId;

  /// Apple Developer Team ID (for example `ABCDE12345`).
  final String teamId;

  /// Target Apple platform ([ApplePlatform.ios] or [ApplePlatform.macos]).
  final ApplePlatform platform;

  /// Xcode export distribution method written to `ExportOptions.plist`.
  final AppleExportMethod exportMethod;

  /// Optional App Store Connect API key used for uploads, notarization, and
  /// REST API calls.
  final AscApiKey? ascApiKey;

  /// Optional ephemeral keychain and provisioning-profile signing
  /// configuration.
  final AppleSigningConfig? signing;

  /// Repository-relative path to the Flutter or Xcode project directory.
  final String projectDir;

  /// Numeric App Store Connect application ID (Apple ID, e.g. `1234567890`).
  final String? appleId;

  /// Optional Flutter build flavor.
  final String? flavor;

  /// Optional Xcode scheme name (defaults to [flavor] or `Runner` when
  /// invoking `xcodebuild`).
  final String? scheme;

  /// Optional Xcode `.xcworkspace` or `.xcodeproj` path relative to
  /// [projectDir].
  final String? workspace;

  @override
  String toString() =>
      'AppleApp(bundleId: $bundleId, teamId: $teamId, '
      'platform: ${platform.name}, exportMethod: ${exportMethod.plistValue})';
}

/// Default schedule for waiting until an App Store version reports
/// `READY_FOR_REVIEW` after its build is attached to a review submission: one
/// immediate check, then ten checks 15 seconds apart (fastlane `deliver` polls
/// the same 10 x 15 s).
const defaultReadyForReviewWaits = <Duration>[
  Duration.zero,
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 15),
  Duration(seconds: 15),
];

/// Options for post-upload TestFlight configuration via App Store Connect API.
final class TestFlightOptions {
  /// Creates [TestFlightOptions].
  const TestFlightOptions({
    this.betaGroups = const [],
    this.releaseNotes,
    this.usesNonExemptEncryption,
    this.distributeExternal = false,
    this.waitForProcessing = true,
    this.waits = defaultAppleBuildProcessingWaits,
  });

  /// TestFlight beta group names or IDs to attach to the uploaded build.
  final List<String> betaGroups;

  /// Optional localized TestFlight "What to Test" notes (validated to <= 4000
  /// characters per locale).
  final ReleaseNotesSource? releaseNotes;

  /// Optional export-compliance answer (`PATCH /v1/builds/{id}`).
  ///
  /// Sent only when the processed build has no answer of its own; an answer
  /// declared in `Info.plist` (`ITSAppUsesNonExemptEncryption`) stands. When
  /// [distributeExternal] is `true` and neither this nor the `.ipa`'s
  /// `Info.plist` gives an answer, the upload is refused before it starts
  /// (exit 2). xtask never answers on the user's behalf.
  final bool? usesNonExemptEncryption;

  /// Whether to submit the build to Beta App Review for external testing.
  final bool distributeExternal;

  /// Whether to poll App Store Connect until the build reaches `VALID`.
  ///
  /// When `false`, the upload still waits for the build to be listed, then goes
  /// on without waiting for Apple to process it.
  final bool waitForProcessing;

  /// Bounded polling wait schedule for the uploaded build.
  final List<Duration> waits;
}

/// Options for preparing (and optionally submitting) an App Store release
/// version via App Store Connect API.
final class AppStoreReleaseOptions {
  /// Creates [AppStoreReleaseOptions].
  const AppStoreReleaseOptions({
    this.releaseNotes,
    this.submitForReview = false,
    this.phasedRelease = false,
    this.usesNonExemptEncryption,
    this.waitForProcessing = true,
    this.waits = defaultAppleBuildProcessingWaits,
    this.readyForReviewWaits = defaultReadyForReviewWaits,
  });

  /// Optional localized "What's New" release notes (validated to <= 4000
  /// characters per locale).
  final ReleaseNotesSource? releaseNotes;

  /// Whether to create and submit an App Store `reviewSubmission`.
  ///
  /// Defaults to `false` so releases can be reviewed in App Store Connect
  /// before submission.
  final bool submitForReview;

  /// Whether to enable 7-day phased release on the App Store version.
  final bool phasedRelease;

  /// Export-compliance answer (`PATCH /v1/builds/{id}`), same rules as
  /// [TestFlightOptions.usesNonExemptEncryption]: sent only when the processed
  /// build has no answer; required (here or in the `.ipa`'s `Info.plist` as
  /// `ITSAppUsesNonExemptEncryption`) when [submitForReview] is `true`.
  ///
  /// For a `.pkg` the `Info.plist` is not read before the upload; a missing
  /// answer is found only after processing (exit 4).
  final bool? usesNonExemptEncryption;

  /// Whether to poll App Store Connect until the build reaches `VALID`.
  ///
  /// When `false`, the upload still waits for the build to be listed, then goes
  /// on without waiting for Apple to process it.
  final bool waitForProcessing;

  /// Bounded polling wait schedule for the uploaded build.
  final List<Duration> waits;

  /// Bounded wait schedule for the App Store version to reach
  /// `READY_FOR_REVIEW` after it is attached to the review submission. On
  /// timeout the submission is attempted anyway (as fastlane does) and the
  /// timeout is logged.
  final List<Duration> readyForReviewWaits;
}

/// Options for macOS notarization via `xcrun notarytool`, stapling via
/// `xcrun stapler`, and optional Gatekeeper assessment via `spctl`.
final class NotarizationOptions {
  /// Creates [NotarizationOptions].
  ///
  /// Provide either [ascApiKey] or [keychainProfile] for `notarytool`
  /// authentication.
  const NotarizationOptions({
    this.ascApiKey,
    this.keychainProfile,
    this.staple = true,
    this.assess = false,
    this.timeout = const Duration(minutes: 30),
  });

  /// App Store Connect API key materialized as a scratch `.p8` for
  /// `notarytool --key --key-id --issuer`.
  final AscApiKey? ascApiKey;

  /// Named `notarytool` keychain profile (`--keychain-profile`), used when
  /// [ascApiKey] is omitted.
  final String? keychainProfile;

  /// Whether to run `xcrun stapler staple` and `xcrun stapler validate` after
  /// notarization is `Accepted`.
  final bool staple;

  /// Whether to run `spctl --assess` after stapling.
  final bool assess;

  /// Maximum duration to wait for `notarytool submit --wait`.
  final Duration? timeout;
}
