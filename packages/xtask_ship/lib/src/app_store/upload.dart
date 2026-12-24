/// `xcrun altool` upload and the steps that follow it.
library;

import 'package:xtask/xtask.dart';

import '../apple/asc_auth.dart';
import '../apple/asc_connection.dart';
import '../apple/config.dart';
import '../apple/verify.dart';
import '../common/errors.dart';
import '../common/http_transport.dart';
import '../common/paths.dart';
import '../common/platform.dart';
import '../common/process.dart';
import '../common/redaction.dart';
import '../common/release_notes.dart';
import '../common/secret.dart';
import '../common/ship_verb.dart';
import '../common/version.dart';
import 'builds.dart';
import 'client.dart';
import 'localizations.dart';

/// Uploads an iOS `.ipa` or macOS `.pkg` artifact to App Store Connect via
/// `xcrun altool` using an ephemeral scratch `.p8` key, and optionally runs
/// post-upload build processing polling, TestFlight configuration, and App
/// Store release preparation.
///
/// Pre-flight checks run BEFORE uploading:
/// - refuses off macOS (`ExitCode.invalidFile`);
/// - verifies the artifact matches [AppleApp.platform] (`.ipa` for iOS,
///   `.pkg` for macOS) and passes [verifyAppleArtifact];
/// - loads and validates any configured TestFlight or App Store release notes
///   (`<= 4000` characters per locale);
/// - when the run submits for App Store review or to external testers, refuses
///   (`ExitCode.invalidFile`) an `.ipa` whose `Info.plist` lacks
///   `ITSAppUsesNonExemptEncryption` while no `usesNonExemptEncryption` option
///   is set. For a `.pkg` the `Info.plist` is not read before the upload; the
///   missing answer is found after processing and ends with exit 4.
///
/// If the `xcrun altool` upload succeeds and ANY subsequent post-upload step
/// fails (or is interrupted), the code is [ExitCode.continuationFailed] (`4`)
/// so pipelines know the binary is already uploaded to App Store Connect. An
/// interrupted upload answers `4` as well, since the binary may have arrived.
/// With [validateOnly], nothing is uploaded and `4` is never answered.
///
/// Returns the processed build when [testFlight] or [appStoreRelease] had it
/// waited for, and `null` otherwise. Throws a [ShipException] on failure.
Future<AscBuild?> uploadToAppStore(
  VerbContext context,
  AppleApp app, {
  required String artifactPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  AscApiKey? ascApiKey,
  TestFlightOptions? testFlight,
  AppStoreReleaseOptions? appStoreRelease,
  bool validateOnly = false,
  bool useUploadApp = false,
  AscConnection connection = const AscConnection(),
  ShipHost? host,
}) async {
  final clients = _ReleaseClients(connection);
  try {
    final upload = await _preflight(
      context,
      app,
      artifactPath: artifactPath,
      version: version,
      buildNumber: buildNumber,
      ascApiKey: ascApiKey,
      testFlight: testFlight,
      appStoreRelease: appStoreRelease,
      validateOnly: validateOnly,
      clients: clients,
      host: host,
    );
    await _altoolUpload(
      context,
      app,
      upload,
      validateOnly: validateOnly,
      useUploadApp: useUploadApp,
    );
    if (validateOnly || !upload.needsPostUpload) {
      return null;
    }
    // Awaited: `finally` must not close the client while these steps use it.
    return await _postUpload(
      context,
      app,
      upload,
      testFlight: testFlight,
      appStoreRelease: appStoreRelease,
      connection: connection,
      clients: clients,
    );
  } finally {
    clients.close();
  }
}

/// What [_preflight] settled about an upload, for the steps after it.
typedef _Upload = ({
  ShipHost host,
  ResolvedAscApiKey key,
  String artifactPath,
  AppVersion? version,
  String? appleId,
  bool needsPostUpload,
  bool? complianceAnswer,
  bool complianceRequired,
  LocalizedNotes? testFlightNotes,
  LocalizedNotes? appStoreNotes,
});

/// The App Store Connect client of one upload, made when first asked for, with
/// the HTTP client it opens if the connection brings no transport.
final class _ReleaseClients {
  _ReleaseClients(this.connection);

  final AscConnection connection;
  DartIoShipHttpClient? _ownedHttpClient;
  AppStoreConnectReleaseClient? _client;

  AppStoreConnectReleaseClient open(ResolvedAscApiKey key) =>
      _client ??= AppStoreConnectReleaseClient(
        AscApiClient(
          key: key,
          transport:
              connection.transport ??
              (_ownedHttpClient ??= DartIoShipHttpClient()).send,
          signer: connection.jwtSigner,
          baseUri: connection.baseUri,
          now: connection.now,
          sleep: connection.sleep,
        ),
      );

  void close() => _ownedHttpClient?.close();
}

/// Everything checked before anything is uploaded. Throws a [ShipException].
Future<_Upload> _preflight(
  VerbContext context,
  AppleApp app, {
  required String artifactPath,
  required AppVersion? version,
  required BuildNumberSource? buildNumber,
  required AscApiKey? ascApiKey,
  required TestFlightOptions? testFlight,
  required AppStoreReleaseOptions? appStoreRelease,
  required bool validateOnly,
  required _ReleaseClients clients,
  required ShipHost? host,
}) async {
  final effectiveHost = host ?? ShipHost.current();
  if (!effectiveHost.isMacOS) {
    throw ShipException(
      'App Store Connect upload requires macOS (`xcrun altool`); '
      'current host: ${effectiveHost.operatingSystem}',
      exitCode: ExitCode.invalidFile,
    );
  }

  final effectiveKeySpec = ascApiKey ?? app.ascApiKey;
  if (effectiveKeySpec == null) {
    throw const ShipException(
      'App Store Connect upload requires an AscApiKey',
      exitCode: ExitCode.invalidFile,
    );
  }

  final expectedExt = app.platform == ApplePlatform.ios ? '.ipa' : '.pkg';
  if (!artifactPath.toLowerCase().endsWith(expectedExt)) {
    throw ShipException(
      'App Store Connect upload for ${app.platform.name} requires a '
      '`$expectedExt` artifact, got `$artifactPath`',
      exitCode: ExitCode.invalidFile,
    );
  }

  final needsPostUpload =
      !validateOnly && (testFlight != null || appStoreRelease != null);
  final effectiveVersion = (await resolveRequestedVersion(
    context,
    directory: app.projectDir,
    version: version,
    buildNumber: buildNumber,
    required: needsPostUpload,
    host: effectiveHost,
  ))?.requireApple();

  // Pre-flight artifact check before upload.
  final verification = await verifyAppleArtifact(
    context,
    artifactPath,
    expectedBundleId: app.bundleId,
    expectedVersion: effectiveVersion,
    host: effectiveHost,
  );

  // Export compliance: a run that submits for App Store review or to
  // external testers needs an answer. Find out before the upload when the
  // `.ipa`'s Info.plist can tell; a `.pkg` is checked after processing.
  final complianceAnswer = _exportComplianceAnswer(
    testFlight,
    appStoreRelease,
  );
  final complianceRequired =
      needsPostUpload &&
      ((appStoreRelease?.submitForReview ?? false) ||
          (testFlight?.distributeExternal ?? false));
  if (complianceRequired &&
      complianceAnswer == null &&
      verification.appBundleName != null &&
      verification.usesNonExemptEncryption == null) {
    throw const ShipException(
      'export compliance is unanswered: the `.ipa` Info.plist has no '
      '`ITSAppUsesNonExemptEncryption` and neither '
      '`TestFlightOptions.usesNonExemptEncryption` nor '
      '`AppStoreReleaseOptions.usesNonExemptEncryption` is set; add the key '
      'to Info.plist once (recommended) or set the option. Nothing was '
      'uploaded.',
      exitCode: ExitCode.invalidFile,
    );
  }

  // Release notes are read and checked BEFORE uploading the binary, and what
  // was read is what gets published (skipped when validateOnly is true / no
  // post-upload steps will run).
  LocalizedNotes? testFlightNotes;
  LocalizedNotes? appStoreNotes;
  if (needsPostUpload) {
    final notesVersion =
        effectiveVersion?.versionName ?? verification.shortVersion ?? '';
    testFlightNotes = await storeNotes(
      context,
      testFlight?.releaseNotes,
      version: notesVersion,
      storeName: 'TestFlight',
    );
    appStoreNotes = await storeNotes(
      context,
      appStoreRelease?.releaseNotes,
      version: notesVersion,
      storeName: 'App Store',
    );
  }

  final resolvedKey = await resolveAscApiKey(
    context,
    effectiveKeySpec,
    host: effectiveHost,
  );
  emitCiMask(context, resolvedKey.privateKeyPem, host: effectiveHost);

  var resolvedAppleId = app.appleId?.trim();
  if (resolvedAppleId != null && resolvedAppleId.isEmpty) {
    resolvedAppleId = null;
  }
  if (resolvedAppleId != null) {
    resolvedAppleId = validateResourceId(resolvedAppleId, 'appleId');
  }
  if (resolvedAppleId == null && needsPostUpload) {
    final lookedUp = await clients
        .open(resolvedKey)
        .findAppIdByBundleId(
          context,
          app.bundleId,
        );
    if (lookedUp == null) {
      throw ShipException(
        'no App Store Connect app has the bundle id `${app.bundleId}`; '
        'register the app, or set AppleApp.appleId to the Apple ID of the '
        'one to upload to. Nothing was uploaded.',
        exitCode: ExitCode.invalidFile,
      );
    }
    resolvedAppleId = validateResourceId(lookedUp, 'appleId');
  }

  ensureToolAvailable(
    context,
    'xcrun',
    installHint: 'requires Xcode Command Line Tools',
  );

  return (
    host: effectiveHost,
    key: resolvedKey,
    artifactPath: verification.artifactPath,
    version: effectiveVersion,
    appleId: resolvedAppleId,
    needsPostUpload: needsPostUpload,
    complianceAnswer: complianceAnswer,
    // An answer in the `.ipa`'s Info.plist is App Store Connect's to read.
    complianceRequired:
        complianceRequired && verification.usesNonExemptEncryption == null,
    testFlightNotes: testFlightNotes,
    appStoreNotes: appStoreNotes,
  );
}

/// Runs `xcrun altool` with the key written to a scratch directory, and says
/// what its exit and an interrupt mean for the run.
Future<void> _altoolUpload(
  VerbContext context,
  AppleApp app,
  _Upload upload, {
  required bool validateOnly,
  required bool useUploadApp,
}) => context.withScratchDir((scratch) async {
  await upload.key.materializeP8(context, scratch, host: upload.host);
  final altoolArgv = _buildAltoolArgv(
    app: app,
    artifactPath: upload.artifactPath,
    appleId: upload.appleId,
    version: upload.version,
    key: upload.key,
    validateOnly: validateOnly,
    useUploadApp: useUploadApp,
  );
  if (context.isInterrupted) {
    throw const ShipException('interrupted before xcrun altool upload');
  }
  final code = await context.run(
    altoolArgv,
    env: {'API_PRIVATE_KEYS_DIR': scratch.path},
  );
  if (code == ExitCode.success) {
    if (context.isInterrupted) {
      if (validateOnly) {
        throw const ShipException(
          'interrupted right after `xcrun altool` validated the '
          'artifact; nothing was uploaded',
        );
      }
      throw const ShipException(
        'interrupted right after `xcrun altool` upload succeeded; '
        'post-upload steps did not run. Do not upload this build again: '
        'check App Store Connect and finish the setup there',
        exitCode: ExitCode.continuationFailed,
      );
    }
    return;
  }
  if (code == ExitCode.missingTool) {
    throw const ShipException(
      'macOS `xcrun` CLI not found on PATH',
      exitCode: ExitCode.missingTool,
    );
  }
  if (context.isInterrupted) {
    if (validateOnly) {
      throw const ShipException(
        'interrupted during `xcrun altool` validation; nothing was '
        'uploaded',
      );
    }
    throw const ShipException(
      'interrupted during `xcrun altool` upload; the build may or may not '
      'have reached App Store Connect, check App Store Connect for it '
      'before re-running',
      exitCode: ExitCode.continuationFailed,
    );
  }
  throw ShipException('`xcrun altool` failed (exit $code)');
}, prefix: 'xtask_altool_');

/// The steps after an upload that happened. It cannot be repeated, so every
/// failure from here on is [ExitCode.continuationFailed].
Future<AscBuild> _postUpload(
  VerbContext context,
  AppleApp app,
  _Upload upload, {
  required TestFlightOptions? testFlight,
  required AppStoreReleaseOptions? appStoreRelease,
  required AscConnection connection,
  required _ReleaseClients clients,
}) async {
  final version = upload.version!;
  context.log(
    'App Store Connect upload succeeded for ${app.bundleId} '
    '(${version.iosShortVersion}+'
    '${version.iosBundleVersion})',
  );

  if (context.isInterrupted) {
    throw const ShipException(
      'App Store Connect upload succeeded, but post-upload configuration '
      'was interrupted',
      exitCode: ExitCode.continuationFailed,
    );
  }

  final AscBuild build;
  try {
    final client = clients.open(upload.key);
    final appId = upload.appleId!;
    final shortVersion = version.iosShortVersion;
    final bundleVersion = version.iosBundleVersion;

    final untilValid =
        (testFlight?.waitForProcessing ?? false) ||
        (appStoreRelease?.waitForProcessing ?? false);
    // The schedule of whoever asked to wait; with neither, TestFlight's.
    final waits = (testFlight?.waitForProcessing ?? false)
        ? testFlight!.waits
        : (appStoreRelease?.waitForProcessing ?? false)
        ? appStoreRelease!.waits
        : testFlight?.waits ?? appStoreRelease!.waits;

    // A build just uploaded is not listed yet, so it is always waited for;
    // `waitForProcessing` only says whether it also has to be `VALID`.
    build = await client.waitForBuildProcessing(
      context,
      appId: appId,
      version: shortVersion,
      buildNumber: bundleVersion,
      platform: app.platform,
      waits: waits,
      sleep: connection.sleep,
      untilValid: untilValid,
    );

    await client.ensureExportCompliance(
      context,
      buildId: build.id,
      answer: upload.complianceAnswer,
      required: upload.complianceRequired,
      waits: waits,
      sleep: connection.sleep,
    );

    if (testFlight case final tfOptions?) {
      await client.configureTestFlight(
        context,
        buildId: build.id,
        options: tfOptions,
        version: version.versionName,
        appId: appId,
        notes: upload.testFlightNotes,
      );
    }

    if (appStoreRelease case final releaseOptions?) {
      await client.prepareAppStoreRelease(
        context,
        appId: appId,
        buildId: build.id,
        platform: app.platform,
        version: shortVersion,
        options: releaseOptions,
        releaseNotesVersion: version.versionName,
        notes: upload.appStoreNotes,
        sleep: connection.sleep,
      );
    }
  } on Object catch (error) {
    final sanitized = redactSecrets('$error', [upload.key.privateKeyPem]);
    throw ShipException(
      'App Store Connect upload succeeded, but post-upload step failed: '
      '$sanitized',
      exitCode: ExitCode.continuationFailed,
    );
  }

  if (context.isInterrupted) {
    throw const ShipException(
      'App Store Connect upload succeeded, but post-upload step was '
      'interrupted',
      exitCode: ExitCode.continuationFailed,
    );
  }
  return build;
}

/// The export-compliance answer configured on either option set, refusing
/// two different answers for the one build.
bool? _exportComplianceAnswer(
  TestFlightOptions? testFlight,
  AppStoreReleaseOptions? appStoreRelease,
) {
  final fromTestFlight = testFlight?.usesNonExemptEncryption;
  final fromRelease = appStoreRelease?.usesNonExemptEncryption;
  if (fromTestFlight != null &&
      fromRelease != null &&
      fromTestFlight != fromRelease) {
    throw const ShipException(
      '`TestFlightOptions.usesNonExemptEncryption` and '
      '`AppStoreReleaseOptions.usesNonExemptEncryption` disagree; the build '
      'has one answer',
      exitCode: ExitCode.invalidFile,
    );
  }
  return fromTestFlight ?? fromRelease;
}

/// `do:` verb wrapping [uploadToAppStore].
Verb appStoreUpload(
  AppleApp app, {
  required String artifactPath,
  AppVersion? version,
  BuildNumberSource? buildNumber,
  AscApiKey? ascApiKey,
  TestFlightOptions? testFlight,
  AppStoreReleaseOptions? appStoreRelease,
  bool validateOnly = false,
  bool useUploadApp = false,
  AscConnection connection = const AscConnection(),
  ShipHost? host,
}) => shipVerb(
  'appStoreUpload',
  (context) => uploadToAppStore(
    context,
    app,
    artifactPath: artifactPath,
    version: version,
    buildNumber: buildNumber,
    ascApiKey: ascApiKey,
    testFlight: testFlight,
    appStoreRelease: appStoreRelease,
    validateOnly: validateOnly,
    useUploadApp: useUploadApp,
    connection: connection,
    host: host,
  ),
);

List<String> _buildAltoolArgv({
  required AppleApp app,
  required String artifactPath,
  required String? appleId,
  required AppVersion? version,
  required ResolvedAscApiKey key,
  required bool validateOnly,
  required bool useUploadApp,
}) {
  if (!validateOnly && !useUploadApp && appleId != null && version != null) {
    final trimmedBundleId = app.bundleId.trim();
    if (trimmedBundleId.isEmpty || trimmedBundleId.startsWith('-')) {
      throw ShipException(
        'invalid Apple bundleId `${app.bundleId}`',
        exitCode: ExitCode.invalidFile,
      );
    }
    return <String>[
      'xcrun',
      'altool',
      '--upload-package',
      artifactPath,
      // altool(1) documents `-t, --platform`; the long spelling used to be
      // `--type`. `-t` is the one both share, and what --upload-app below and
      // fastlane use.
      '-t',
      app.platform.altoolType,
      '--apple-id',
      appleId,
      '--bundle-id',
      trimmedBundleId,
      '--bundle-short-version-string',
      version.iosShortVersion,
      '--bundle-version',
      version.iosBundleVersion,
      '--apiKey',
      key.keyId,
      '--apiIssuer',
      key.issuerId,
    ];
  }
  return <String>[
    'xcrun',
    'altool',
    if (validateOnly) '--validate-app' else '--upload-app',
    '-f',
    artifactPath,
    '-t',
    app.platform.altoolType,
    '--apiKey',
    key.keyId,
    '--apiIssuer',
    key.issuerId,
  ];
}
