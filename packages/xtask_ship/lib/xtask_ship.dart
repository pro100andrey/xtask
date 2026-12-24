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

export 'src/android_artifact.dart' show packNativeDebugSymbols;
export 'src/android_build.dart'
    show
        AndroidBuildResult,
        androidBuildApk,
        androidBuildBundle,
        buildAndroidApk,
        buildAndroidBundle;
export 'src/android_config.dart' show AndroidApp, AndroidKeystoreConfig;
export 'src/android_signing.dart'
    show AndroidSigningSession, withAndroidSigning;
export 'src/apple_build.dart'
    show
        MacosArchiveFormat,
        appleBuildIpa,
        appleBuildMacosArchive,
        appleBuildMacosPkg,
        appleNotarize,
        buildIosIpa,
        buildMacosArchive,
        buildMacosMasPkg,
        notarizeMacos;
export 'src/apple_config.dart'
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
export 'src/apple_provisioning.dart'
    show AppleCertificateType, AppleDevicePlatform, AppleProfileType, AscDevice;
export 'src/apple_signing.dart'
    show AppleSigningSession, ProvisioningProfileInfo, withAppleSigning;
export 'src/apple_store.dart' show AscBuild, appStoreUpload, uploadToAppStore;
export 'src/asc_auth.dart' show AscApiKey;
export 'src/asc_connection.dart' show AscConnection;
export 'src/cert_vault.dart'
    show
        CertAuditFinding,
        CertAuditReport,
        CertHealthStatus,
        CertMetadata,
        CertVault,
        GitVaultBackend,
        GitVaultConfig,
        VaultBackend,
        VaultEntryKind,
        VaultPlatform,
        VaultPushOutcomeUnknownException,
        withGitVault;
export 'src/certs_verbs.dart'
    show
        AppleCertSyncTarget,
        AppleDeviceEntry,
        AppleDevicesRegisterConfig,
        AppleExportedFiles,
        CertCheckConfig,
        CertSyncConfig,
        CertVaultSource,
        appleDevicesRegister,
        certsCheck,
        certsSync,
        checkCertificates,
        registerAppleDevices,
        syncCertificates;
export 'src/common/errors.dart' show ShipException;
export 'src/crypto.dart'
    show CryptoException, JwtSigner, Pbkdf2, VaultFormat, VaultKey;
export 'src/direct_release.dart'
    show DirectReleaseResult, directReleaseUpload, uploadDirectRelease;
export 'src/direct_release_config.dart' show DirectReleaseConfig;
export 'src/flutter_build.dart' show FlutterBuildOptions;
export 'src/google_play.dart'
    show
        GooglePlayClient,
        GooglePlayUploadResult,
        googlePlayUpload,
        uploadToGooglePlay;
export 'src/google_play/config.dart'
    show
        GooglePlayAuth,
        GooglePlayTarget,
        OAuthTokenPlayAuth,
        PlayReleaseStatus,
        PlayTrack,
        ServiceAccountPlayAuth;
export 'src/http_transport.dart'
    show
        ShipHttpException,
        ShipHttpRequest,
        ShipHttpResponse,
        ShipHttpTransport;
export 'src/microsoft_store.dart'
    show
        MicrosoftStoreClient,
        MicrosoftStoreSubmissionStatus,
        MicrosoftStoreUploadResult,
        microsoftStoreCliUpload,
        microsoftStoreUpload,
        uploadToMicrosoftStore,
        uploadWithMsstoreCli;
export 'src/microsoft_store/config.dart'
    show
        MicrosoftStoreAuth,
        MicrosoftStorePublishMode,
        MicrosoftStoreTarget,
        defaultMicrosoftStoreWaits;
export 'src/platform.dart' show ShipHost;
export 'src/release_notes.dart'
    show
        ChangelogReleaseNotes,
        DirectoryReleaseNotes,
        InlineReleaseNotes,
        ReleaseNotesSource;
export 'src/secret.dart'
    show
        EnvSecret,
        FileSecret,
        InlineSecret,
        SecretEncoding,
        SecretException,
        SecretSource;
export 'src/ship_verb.dart' show shipVerb;
export 'src/version.dart'
    show
        AppVersion,
        BuildNumberSource,
        EnvBuildNumber,
        FixedBuildNumber,
        GitCommitCountBuildNumber,
        PubspecBuildNumber;
export 'src/windows_build.dart'
    show
        buildWindowsInstaller,
        buildWindowsMsix,
        windowsBuildInstaller,
        windowsBuildMsix;
export 'src/windows_config.dart'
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
export 'src/windows_signing.dart'
    show WindowsSigningSession, signWindowsBinary, withWindowsSigning;
