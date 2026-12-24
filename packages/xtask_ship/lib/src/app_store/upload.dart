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
/// With [skipUploadIfPresent], App Store Connect is asked first for the build
/// of this app, platform, version and build number. When it has one, nothing is
/// uploaded and the steps above are taken for that build; the file is checked
/// as before but cannot be compared with what was uploaded. A build Apple
/// marked `INVALID` or `FAILED`, and an expired one with [testFlight], is
/// refused with `ExitCode.invalidFile`. The setting has no effect with
/// [validateOnly].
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
  bool skipUploadIfPresent = false,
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
      skipUploadIfPresent: skipUploadIfPresent,
      clients: clients,
      host: host,
    );
    var present = false;
    if (skipUploadIfPresent) {
      if (validateOnly) {
        context.log(
          '`skipUploadIfPresent` has no effect with `validateOnly`, which '
          'uploads nothing',
        );
      } else {
        present = await _isUploaded(
          context,
          app,
          upload,
          forTestFlight: testFlight != null,
          clients: clients,
        );
      }
    }
    if (!present) {
      await _altoolUpload(
        context,
        app,
        upload,
        validateOnly: validateOnly,
        useUploadApp: useUploadApp,
        skipUploadIfPresent: skipUploadIfPresent,
      );
    }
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
      uploadedEarlier: present,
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
  required bool skipUploadIfPresent,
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
  // Looking the build up takes the app and the version it was uploaded as.
  final namesBuild = needsPostUpload || (skipUploadIfPresent && !validateOnly);
  final effectiveVersion = (await resolveRequestedVersion(
    context,
    directory: app.projectDir,
    version: version,
    buildNumber: buildNumber,
    required: namesBuild,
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
  if (resolvedAppleId == null && namesBuild) {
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

/// Whether App Store Connect has the build this run would upload, so that it is
/// not uploaded again. Throws a [ShipException] for one nothing more can be
/// done with.
Future<bool> _isUploaded(
  VerbContext context,
  AppleApp app,
  _Upload upload, {
  required bool forTestFlight,
  required _ReleaseClients clients,
}) async {
  final version = upload.version!;
  final build = await clients
      .open(upload.key)
      .findBuild(
        context,
        appId: upload.appleId!,
        version: version.iosShortVersion,
        buildNumber: version.iosBundleVersion,
        platform: app.platform,
      );
  final name =
      'build ${version.iosShortVersion} (${version.iosBundleVersion}) of '
      '${app.bundleId}';
  if (build == null) {
    context.log('App Store Connect does not list $name: uploading');
    return false;
  }
  final state = build.processingState.toUpperCase();
  if (state == 'INVALID' || state == 'FAILED') {
    throw ShipException(
      'App Store Connect has $name and marked it $state; Apple does not take '
      'that build number again, so build again with a higher build number. '
      'Nothing was uploaded.',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (build.expired) {
    if (forTestFlight) {
      throw ShipException(
        'App Store Connect has $name and it has expired for TestFlight; build '
        'again with a higher build number. Nothing was uploaded.',
        exitCode: ExitCode.invalidFile,
      );
    }
    context.log('$name has expired for TestFlight');
  }
  final uploadedOn = build.uploadedDate == null
      ? ''
      : ', uploaded ${build.uploadedDate!.toIso8601String()}';
  context.log(
    'App Store Connect already has $name (${build.processingState}'
    '$uploadedOn): not uploading. `${upload.artifactPath}` was checked but not '
    'compared with that build',
  );
  return true;
}

/// Runs `xcrun altool` with the key written to a scratch directory, and says
/// what its exit and an interrupt mean for the run.
Future<void> _altoolUpload(
  VerbContext context,
  AppleApp app,
  _Upload upload, {
  required bool validateOnly,
  required bool useUploadApp,
  required bool skipUploadIfPresent,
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
        'post-upload steps did not run. Do not upload this build again: check '
        'App Store Connect and finish the setup there, or run again with '
        '`skipUploadIfPresent: true`',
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
      'before re-running, or run again with `skipUploadIfPresent: true`, '
      'which looks first',
      exitCode: ExitCode.continuationFailed,
    );
  }
  // Only the exit code is seen here, so a refused duplicate looks like any
  // other failure: say what to do about one rather than guess at it.
  final duplicate = validateOnly
      ? ''
      : skipUploadIfPresent
      ? '. If altool says this build was already uploaded, App Store Connect '
            'does not list it yet: run again in a few minutes'
      : '. If altool says this build was already uploaded, run again with '
            '`skipUploadIfPresent: true`';
  throw ShipException('`xcrun altool` failed (exit $code)$duplicate');
}, prefix: 'xtask_altool_');

/// The steps after an upload that happened, in this run or, with
/// [uploadedEarlier], in one before. It cannot be repeated, so every failure
/// from here on is [ExitCode.continuationFailed].
Future<AscBuild> _postUpload(
  VerbContext context,
  AppleApp app,
  _Upload upload, {
  required TestFlightOptions? testFlight,
  required AppStoreReleaseOptions? appStoreRelease,
  required AscConnection connection,
  required _ReleaseClients clients,
  required bool uploadedEarlier,
}) async {
  final version = upload.version!;
  if (!uploadedEarlier) {
    context.log(
      'App Store Connect upload succeeded for ${app.bundleId} '
      '(${version.iosShortVersion}+'
      '${version.iosBundleVersion})',
    );
  }
  final done = uploadedEarlier
      ? 'the build is in App Store Connect, uploaded earlier'
      : 'App Store Connect upload succeeded';
  const resume =
      'Once the cause is fixed, a run with `skipUploadIfPresent: true` does '
      'the rest without uploading.';

  if (context.isInterrupted) {
    throw ShipException(
      '$done, but post-upload configuration was interrupted. $resume',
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
      '$done, but post-upload step failed: $sanitized\n$resume',
      exitCode: ExitCode.continuationFailed,
    );
  }

  if (context.isInterrupted) {
    throw ShipException(
      '$done, but post-upload step was interrupted. $resume',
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
  bool skipUploadIfPresent = false,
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
    skipUploadIfPresent: skipUploadIfPresent,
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
