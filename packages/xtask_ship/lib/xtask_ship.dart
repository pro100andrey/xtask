/// `xtask_ship` — Fastlane-style release, signing, certificate, build, and
/// store-upload verbs and primitives for `xtask` across iOS, macOS, Android,
/// and Windows.
///
/// Configure targets as Dart data and register the verbs with `runXtask`:
///
/// ```dart
/// exitCode = await runXtask(args, verbs: {
///   'certs-sync': certsSync(syncConfig),
///   'build-ipa': appleBuildIpa(iosApp),
///   'upload-ios': appStoreUpload(iosApp, artifactPath: 'build/ios/ipa/app.ipa'),
///   'build-aab': androidBuildBundle(androidApp),
///   'upload-play': googlePlayUpload(
///     target: playTarget,
///     bundlePath: 'build/app/outputs/bundle/release/app-release.aab',
///   ),
///   'build-msix': windowsBuildMsix(
///     config: msixConfig,
///     outputPath: 'build/windows/app.msix',
///   ),
///   'upload-ms-store': microsoftStoreUpload(
///     target: storeTarget,
///     packagePath: 'build/windows/app.msix',
///   ),
/// });
/// ```
library;

// Android.
export 'src/android/artifact.dart' show packNativeDebugSymbols;
export 'src/android/build.dart'
    show
        AndroidBuildResult,
        androidBuildApk,
        androidBuildBundle,
        buildAndroidApk,
        buildAndroidBundle;
export 'src/android/config.dart' show AndroidApp, AndroidKeystoreConfig;
export 'src/android/signing.dart'
    show AndroidSigningSession, withAndroidSigning;

// App Store Connect upload.
export 'src/app_store/builds.dart' show AscBuild;
export 'src/app_store/upload.dart' show appStoreUpload, uploadToAppStore;

// Apple: build, signing, notarization, App Store Connect access.
export 'src/apple/asc_auth.dart' show AscApiKey;
export 'src/apple/asc_connection.dart' show AscConnection;
export 'src/apple/build_ios.dart' show appleBuildIpa, buildIosIpa;
export 'src/apple/build_macos.dart'
    show
        MacosArchiveFormat,
        appleBuildMacosArchive,
        appleBuildMacosPkg,
        buildMacosArchive,
        buildMacosMasPkg;
export 'src/apple/config.dart'
    show
        AppStoreReleaseOptions,
        AppleApp,
        AppleExportMethod,
        ApplePlatform,
        AppleSigningConfig,
        AppleSigningStyle,
        FlutterIpaBuild,
        IosBuildMethod,
        IosExportOptions,
        MacosSignOptions,
        NotarizationOptions,
        TestFlightOptions,
        XcodebuildArchive,
        defaultAppleBuildProcessingWaits,
        defaultReadyForReviewWaits;
export 'src/apple/notarize.dart' show appleNotarize, notarizeMacos;
export 'src/apple/provisioning.dart'
    show AppleCertificateType, AppleDevicePlatform, AppleProfileType, AscDevice;
export 'src/apple/provisioning_profile.dart' show ProvisioningProfileInfo;
export 'src/apple/signing_session.dart'
    show AppleSigningSession, withAppleSigning;

// Certificate verbs.
export 'src/certs/check.dart' show certsCheck, checkCertificates;
export 'src/certs/config.dart'
    show
        AppleCertSyncTarget,
        AppleCertificateFiles,
        AppleExportedFiles,
        AppleInstallerSyncTarget,
        AppleSyncTarget,
        CertCheckConfig,
        CertSyncConfig,
        CertVaultSource;
export 'src/certs/devices.dart'
    show
        AppleDeviceEntry,
        AppleDevicesRegisterConfig,
        appleDevicesRegister,
        registerAppleDevices;
export 'src/certs/sync.dart' show certsSync, syncCertificates;

// What every platform uses.
export 'src/common/errors.dart' show ShipException;
export 'src/common/flutter_build.dart' show FlutterBuildOptions;
export 'src/common/http_transport.dart'
    show
        ShipHttpException,
        ShipHttpRequest,
        ShipHttpResponse,
        ShipHttpTransport;
export 'src/common/platform.dart' show ShipHost;
export 'src/common/release_notes.dart'
    show
        ChangelogReleaseNotes,
        DirectoryReleaseNotes,
        InlineReleaseNotes,
        ReleaseNotesSource;
export 'src/common/secret.dart'
    show
        EnvSecret,
        FileSecret,
        InlineSecret,
        SecretEncoding,
        SecretException,
        SecretSource;
export 'src/common/ship_verb.dart' show shipVerb;
export 'src/common/version.dart'
    show
        AppVersion,
        BuildNumberSource,
        EnvBuildNumber,
        FixedBuildNumber,
        GitCommitCountBuildNumber,
        PubspecBuildNumber;

// Cryptography.
export 'src/crypto/common.dart' show CryptoException;
export 'src/crypto/jwt.dart' show JwtSigner;
export 'src/crypto/vault_cipher.dart' show Pbkdf2, VaultFormat, VaultKey;

// Direct release.
export 'src/direct_release/config.dart' show DirectReleaseConfig;
export 'src/direct_release/upload.dart'
    show DirectReleaseResult, directReleaseUpload, uploadDirectRelease;

// Google Play.
export 'src/google_play/client.dart' show GooglePlayClient;
export 'src/google_play/config.dart'
    show
        GooglePlayAuth,
        GooglePlayTarget,
        OAuthTokenPlayAuth,
        PlayReleaseStatus,
        PlayTrack,
        ServiceAccountPlayAuth;
export 'src/google_play/upload.dart'
    show GooglePlayUploadResult, googlePlayUpload, uploadToGooglePlay;

// Microsoft Store.
export 'src/microsoft_store/client.dart'
    show MicrosoftStoreClient, MicrosoftStoreSubmissionStatus;
export 'src/microsoft_store/config.dart'
    show
        MicrosoftStoreAuth,
        MicrosoftStorePublishMode,
        MicrosoftStoreTarget,
        defaultMicrosoftStoreWaits;
export 'src/microsoft_store/msstore_cli.dart'
    show microsoftStoreCliUpload, uploadWithMsstoreCli;
export 'src/microsoft_store/upload.dart'
    show
        MicrosoftStoreUploadResult,
        microsoftStoreUpload,
        uploadToMicrosoftStore;

// Certificate vault.
export 'src/vault/audit.dart'
    show CertAuditFinding, CertAuditReport, CertHealthStatus;
export 'src/vault/backend.dart' show VaultBackend;
export 'src/vault/git_backend.dart'
    show
        GitVaultBackend,
        GitVaultConfig,
        VaultPushOutcomeUnknownException,
        withGitVault;
export 'src/vault/metadata.dart'
    show CertMetadata, VaultEntryKind, VaultPlatform;
export 'src/vault/vault.dart' show CertVault;

// Windows.
export 'src/windows/config.dart'
    show
        AzureTrustedSigner,
        CustomSignCommand,
        InnoSetupConfig,
        MsixConfig,
        MsixPackagingTool,
        PfxSigner,
        StoreThumbprintSigner,
        WindowsInstallerConfig,
        WindowsSigner,
        WixInstallerConfig,
        defaultAzureTrustedTimestampUrl,
        defaultWindowsTimestampUrl;
export 'src/windows/installer.dart'
    show buildWindowsInstaller, windowsBuildInstaller;
export 'src/windows/msix.dart' show buildWindowsMsix, windowsBuildMsix;
export 'src/windows/signing.dart'
    show WindowsSigningSession, signWindowsBinary, withWindowsSigning;
