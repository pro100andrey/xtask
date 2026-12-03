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

export 'src/android_build.dart'
    show
        AndroidBuildResult,
        androidBuildApk,
        androidBuildBundle,
        androidKeyPropertiesPathEnvVar,
        androidSupportedAbis,
        buildAndroidApk,
        buildAndroidBundle,
        gradleKeyPropertiesProjectEnvVar,
        packNativeDebugSymbols,
        verifyAndroidArtifact;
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
        validateAndroidEnvVarName,
        validateAndroidFlavor,
        validateAndroidPackageName;
export 'src/android_signing.dart'
    show
        AndroidSigningSession,
        escapeJavaPropertiesValue,
        formatAndroidKeyProperties,
        keytoolStorePasswordEnvVar,
        verifyAndroidSignature,
        withAndroidSigning;
export 'src/apple_build.dart'
    show
        AppleArtifactVerification,
        MacosArchiveFormat,
        appleBuildIpa,
        appleBuildMacosDmg,
        appleBuildMacosPkg,
        appleNotarize,
        buildIosIpa,
        buildMacosDmg,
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
        NotarizationOptions,
        TestFlightOptions,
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
        AscProfile,
        buildPkcs12,
        generateRsaCsr;
export 'src/apple_signing.dart'
    show
        AppleSigningSession,
        ProvisioningProfileInfo,
        buildExportOptionsPlist,
        inspectProvisioningProfile,
        parseKeychainSearchList,
        parseProvisioningProfileJson,
        parseProvisioningProfilePlist,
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
        validateVaultRelativePath,
        withGitVault;
export 'src/certs_verbs.dart'
    show
        AppleCertSyncTarget,
        AppleDeviceEntry,
        AppleDevicesRegisterConfig,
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
export 'src/crypto.dart'
    show
        Aes256GcmCipher,
        AesGcmOutput,
        Asn1Element,
        CryptoException,
        EcPrivateKey,
        Es256JwtSigner,
        FastlaneMatchCipher,
        FastlaneMatchKdf,
        FastlaneMatchV2Cipher,
        JwtSigner,
        PemBlock,
        Rs256JwtSigner,
        RsaPrivateKey,
        VaultCipher,
        aes256CbcDecrypt,
        aes256CbcEncrypt,
        aes256DecryptBlock,
        aes256EncryptBlock,
        aes256GcmDecrypt,
        aes256GcmEncrypt,
        base64UrlDecode,
        base64UrlNoPaddingEncode,
        buildJwt,
        constantTimeEquals,
        decodePem,
        decodePemBlocks,
        derElementToBigInt,
        derElementToOid,
        derEncodeInteger,
        derEncodeLength,
        derEncodeSequence,
        derEncodeTag,
        ecdsaDerToRaw,
        ecdsaP256SignDeterministic,
        ecdsaP256Verify,
        ecdsaRawToDer,
        generateSecurePassword,
        parseDer,
        parseDerSequence,
        pbkdf2HmacSha256,
        rs256Verify;
export 'src/direct_release.dart'
    show directReleaseUpload, generateSha256Sums, shipDirectRelease;
export 'src/google_play.dart'
    show
        GooglePlayClient,
        GooglePlayUploadResult,
        googleJwtBearerGrantType,
        googlePlayPublisherScope,
        googlePlayUpload,
        uploadToGooglePlay;
export 'src/http_transport.dart'
    show
        DartIoShipHttpClient,
        ShipHttpException,
        ShipHttpRequest,
        ShipHttpResponse,
        ShipHttpTransport,
        defaultRetryStatusCodes,
        maxRetryAfterSeconds,
        parseRetryAfter,
        sendWithRetry;
export 'src/microsoft_store.dart'
    show
        MicrosoftStoreClient,
        MicrosoftStoreSubmissionStatus,
        MicrosoftStoreUploadResult,
        microsoftStoreCliUpload,
        microsoftStoreUpload,
        msstoreCliUpload,
        uploadToMicrosoftStore;
export 'src/platform.dart' show ShipHost;
export 'src/plist.dart' show parseBinaryPlist, parsePlistBytes, parsePlistXml;
export 'src/polling.dart'
    show PollOutcome, PollResult, cancellableDelay, pollUntil;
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
        ShipException,
        ciMaskMinimumLength,
        emitCiMask,
        materializeSecretFile,
        resolveSecretBytes,
        resolveSecretString;
export 'src/version.dart'
    show
        AppVersion,
        BuildNumberSource,
        EnvBuildNumber,
        FixedBuildNumber,
        GitCommitCountBuildNumber,
        PubspecBuildNumber,
        androidMaxVersionCode,
        msixMaxComponent,
        resolveAppVersion;
export 'src/windows_build.dart'
    show
        WindowsArtifactInfo,
        buildWindowsInstaller,
        buildWindowsMsix,
        generateAppxManifestXml,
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
        defaultWindowsKitsRoot,
        locateWindowsSdkTool,
        signWindowsBinary,
        verifyWindowsSignature,
        withWindowsSigning;
export 'src/zip.dart'
    show
        ZipCompressionMethod,
        ZipEntry,
        ZipEntryHeader,
        ZipException,
        ZipReader,
        ZipWriter,
        crc32,
        defaultMaxEntryUncompressedBytes,
        defaultMaxTotalUncompressedBytes,
        readZipBytes,
        readZipFile,
        validateZipEntryName,
        writeZipBytes,
        writeZipFile,
        zipDirectory;
