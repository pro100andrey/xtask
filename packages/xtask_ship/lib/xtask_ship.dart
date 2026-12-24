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

export 'src/android_artifact.dart'
    show
        androidSupportedAbis,
        packNativeDebugSymbols,
        verifyAndroidArtifact,
        verifyAndroidSignature;
export 'src/android_build.dart'
    show
        AndroidBuildResult,
        androidBuildApk,
        androidBuildBundle,
        androidKeyPropertiesPathEnvVar,
        buildAndroidApk,
        buildAndroidBundle,
        gradleKeyPropertiesProjectEnvVar;
export 'src/android_config.dart'
    show
        AndroidApp,
        AndroidKeystoreConfig,
        GooglePlayAuth,
        GooglePlayTarget,
        OAuthTokenPlayAuth,
        PlayReleaseStatus,
        PlayTrack,
        ServiceAccountPlayAuth,
        googlePlayReleaseNameMaxChars;
export 'src/android_signing.dart'
    show AndroidSigningSession, withAndroidSigning;
export 'src/apple_build.dart'
    show
        AppleArtifactVerification,
        MacosArchiveFormat,
        appleBuildIpa,
        appleBuildMacosArchive,
        appleBuildMacosPkg,
        appleNotarize,
        buildIosIpa,
        buildMacosArchive,
        buildMacosMasPkg,
        codesignInsideOut,
        notarizeMacos,
        verifyAppleArtifact;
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
        defaultAppleBuildProcessingWaits;
export 'src/apple_provisioning.dart'
    show
        AppleCertificateType,
        AppleDevicePlatform,
        AppleProfileType,
        AppleProvisioningClient,
        AscBundleId,
        AscCertificate,
        AscDevice,
        AscProfile;
export 'src/apple_signing.dart'
    show
        AppleSigningSession,
        ProvisioningProfileInfo,
        buildExportOptionsPlist,
        inspectProvisioningProfile,
        withAppleSigning;
export 'src/apple_store.dart'
    show
        AppStoreConnectReleaseClient,
        AppStoreReleaseResult,
        AscBuild,
        appStoreUpload,
        uploadToAppStore;
export 'src/asc_auth.dart'
    show AscApiClient, AscApiKey, ResolvedAscApiKey, resolveAscApiKey;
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
        MemoryVaultBackend,
        VaultBackend,
        VaultEntryKind,
        VaultPlatform,
        withGitVault;
export 'src/certs_verbs.dart'
    show
        AppleCertSyncTarget,
        AppleDeviceEntry,
        AppleDevicesRegisterConfig,
        AppleExportedFiles,
        BackendCertVaultSource,
        CertCheckConfig,
        CertSyncConfig,
        CertVaultSource,
        GitCertVaultSource,
        appleDevicesRegister,
        certsCheck,
        certsSync,
        checkCertificates,
        parseDevicesFile,
        registerAppleDevices,
        syncCertificates;
export 'src/common/errors.dart' show ShipException;
export 'src/crypto.dart'
    show
        CryptoException,
        FastlaneMatchCipher,
        FastlaneMatchKdf,
        FastlaneMatchV2Cipher,
        JwtSigner,
        VaultCipher,
        VaultFormat;
export 'src/direct_release.dart'
    show
        DirectReleaseResult,
        directReleaseUpload,
        generateSha256Sums,
        uploadDirectRelease;
export 'src/flutter_build.dart' show FlutterBuildOptions;
export 'src/google_play.dart'
    show
        GooglePlayClient,
        GooglePlayUploadResult,
        googlePlayUpload,
        uploadToGooglePlay;
export 'src/http_transport.dart'
    show
        DartIoShipHttpClient,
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
export 'src/platform.dart' show ShipHost;
export 'src/release_notes.dart'
    show
        ChangelogReleaseNotes,
        DirectoryReleaseNotes,
        InlineReleaseNotes,
        LocalizedNotes,
        ReleaseNotesSource,
        appStoreReleaseNotesMaxChars,
        assertValidReleaseNotes,
        googlePlayReleaseNotesMaxChars,
        loadReleaseNotes,
        microsoftStoreReleaseNotesMaxChars,
        validateReleaseNotes;
export 'src/secret.dart'
    show
        EnvSecret,
        FileSecret,
        InlineSecret,
        SecretEncoding,
        SecretException,
        SecretSource,
        emitCiMask,
        materializeSecretFile,
        resolveSecretBytes,
        resolveSecretString;
export 'src/ship_verb.dart' show shipVerb;
export 'src/version.dart'
    show
        AppVersion,
        BuildNumberSource,
        EnvBuildNumber,
        FixedBuildNumber,
        GitCommitCountBuildNumber,
        PubspecBuildNumber,
        resolveAppVersion;
export 'src/windows_build.dart'
    show
        WindowsArtifactInfo,
        buildWindowsInstaller,
        buildWindowsMsix,
        verifyWindowsArtifact,
        windowsBuildInstaller,
        windowsBuildMsix;
export 'src/windows_config.dart'
    show
        AzureTrustedSigner,
        CustomSignCommand,
        DirectReleaseConfig,
        InnoSetupConfig,
        MicrosoftStoreAuth,
        MicrosoftStorePublishMode,
        MicrosoftStoreTarget,
        MsixConfig,
        MsixPackagingTool,
        PfxSigner,
        StoreThumbprintSigner,
        WindowsInstallerConfig,
        WindowsSigner,
        WixInstallerConfig,
        defaultAzureTrustedTimestampUrl,
        defaultMicrosoftStoreWaits,
        defaultWindowsTimestampUrl;
export 'src/windows_signing.dart'
    show
        WindowsSigningSession,
        signWindowsBinary,
        verifyWindowsSignature,
        withWindowsSigning;
