/// A submission through the API: the package, the listing and the commit.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../http_transport.dart';
import '../platform.dart';
import '../polling.dart';
import '../release_notes.dart';
import '../secret.dart';
import '../ship_verb.dart';
import '../windows/msix_manifest.dart';
import '../windows_config.dart';
import '../zip.dart';
import 'azure_blob.dart';
import 'client.dart';

/// What an `.msixupload` holds; the Store also takes any of these bare.
const _packageExtensions = <String>{
  '.msix',
  '.msixbundle',
  '.appx',
  '.appxbundle',
};

const _supportedPackageExtensions = <String>{
  ..._packageExtensions,
  '.msixupload',
};

bool _isPackageName(String name) =>
    _packageExtensions.any(name.toLowerCase().endsWith);

/// Result of a completed [uploadToMicrosoftStore] submission.
final class MicrosoftStoreUploadResult {
  /// Creates a [MicrosoftStoreUploadResult].
  const MicrosoftStoreUploadResult({
    required this.applicationId,
    required this.submissionId,
    required this.packageFileName,
    required this.committed,
    this.finalStatus,
  });

  /// Partner Center application Store ID.
  final String applicationId;

  /// Created and committed submission ID.
  final String submissionId;

  /// Package filename uploaded inside the `.msixupload` archive.
  final String packageFileName;

  /// Whether `POST /submissions/{id}/commit` completed.
  final bool committed;

  /// The last status read after the commit: the certification outcome when
  /// `waitForCertification` was `true`, otherwise the first status after the
  /// Store finished taking the commit.
  final MicrosoftStoreSubmissionStatus? finalStatus;
}

/// Uploads [packagePath] (`.msix`, `.msixbundle`, `.appx`, `.appxbundle`, or
/// `.msixupload`) to Microsoft Store Partner Center according to [target].
///
/// Validates package existence, target options, and localized release notes
/// (`<= 1500` chars per locale) before mutating Partner Center state. Throws a
/// [ShipException] with [ExitCode.continuationFailed] (`4`) when the commit is
/// interrupted or its outcome cannot be read, and when a post-commit
/// certification poll fails, times out, or is interrupted: the submission has
/// been committed, or may have been, and is not deleted.
///
/// [transport], [host] and [now] build the client of this call, so passing one
/// of them with [client] throws an [ArgumentError]. [sleep] does too, and also
/// waits between the reads of the submission status, so it goes with either.
Future<MicrosoftStoreUploadResult> uploadToMicrosoftStore(
  VerbContext context, {
  required MicrosoftStoreTarget target,
  required String packagePath,
  String? version,
  MicrosoftStoreClient? client,
  ShipHttpTransport? transport,
  ShipHost? host,
  DateTime Function()? now,
  Future<void> Function(Duration delay)? sleep,
}) async {
  if (client != null) {
    for (final (name, value) in [
      ('transport', transport),
      ('host', host),
      ('now', now),
    ]) {
      if (value != null) {
        throw ArgumentError('cannot specify both `client` and `$name`');
      }
    }
  }
  final effectiveHost = host ?? ShipHost.current();
  final plan = await _planSubmission(
    context,
    target: target,
    packagePath: packagePath,
    version: version,
  );

  final ownsHttpClient = client == null && transport == null;
  final ioClient = ownsHttpClient ? DartIoShipHttpClient() : null;
  final activeClient =
      client ??
      MicrosoftStoreClient(
        auth: target.auth,
        transport: transport ?? ioClient!.call,
        now: now,
        sleep: sleep,
        host: effectiveHost,
      );

  try {
    return await _publishSubmission(context, activeClient, plan, sleep: sleep);
  } finally {
    ioClient?.close();
  }
}

/// A submission [_planSubmission] found nothing to refuse in.
typedef _SubmissionPlan = ({
  MicrosoftStoreTarget target,
  String safeAppId,
  String packagePath,
  File packageFile,

  /// The extension of [packagePath], in lower case.
  String ext,

  /// The package as the submission lists it.
  String packageFileName,
  LocalizedNotes? notes,
});

/// Refuses everything that can be refused before Partner Center is asked
/// anything: the target, the package and the release notes.
Future<_SubmissionPlan> _planSubmission(
  VerbContext context, {
  required MicrosoftStoreTarget target,
  required String packagePath,
  required String? version,
}) async {
  final safeAppId = validateResourceId(
    target.applicationId,
    'MicrosoftStoreTarget.applicationId',
  );
  _validateTargetOptions(target);

  final resolvedPackagePath = resolveAgainstRoot(
    context,
    packagePath,
    label: 'Microsoft Store package',
  );
  final packageFile = File(resolvedPackagePath);
  if (!packageFile.existsSync()) {
    throw ShipException(
      'Microsoft Store package does not exist: `$packagePath`',
      exitCode: ExitCode.invalidFile,
    );
  }
  final ext = p.extension(resolvedPackagePath).toLowerCase();
  if (!_supportedPackageExtensions.contains(ext)) {
    throw ShipException(
      'unsupported Microsoft Store package extension `$ext` for '
      '`$packagePath` (expected .msix, .msixbundle, .appx, .appxbundle, or '
      '.msixupload)',
      exitCode: ExitCode.invalidFile,
    );
  }

  LocalizedNotes? loadedNotes;
  if (target.releaseNotes case final notesSource?) {
    loadedNotes = await loadStoreReleaseNotes(
      context,
      notesSource,
      version: version ?? '',
      versionFromPubspec: true,
      maxChars: microsoftStoreReleaseNotesMaxChars,
      storeName: 'Microsoft Store',
    );
  }

  final String packageFileName;
  if (ext == '.msixupload') {
    packageFileName = _extractPrimaryPackageNameFromUploadZip(
      packageFile,
      packagePath: packagePath,
    );
  } else {
    packageFileName = p.basename(resolvedPackagePath);
  }

  return (
    target: target,
    safeAppId: safeAppId,
    packagePath: packagePath,
    packageFile: packageFile,
    ext: ext,
    packageFileName: packageFileName,
    notes: loadedNotes,
  );
}

/// Carries out [plan]: a submission is created, filled and committed, and the
/// Store is asked until it has taken the commit or certified the submission.
Future<MicrosoftStoreUploadResult> _publishSubmission(
  VerbContext context,
  MicrosoftStoreClient client,
  _SubmissionPlan plan, {
  required Future<void> Function(Duration delay)? sleep,
}) async {
  final created = await _createSubmission(context, client, plan);
  final submissionId = created.id;
  // From here to the commit this run owns a pending submission; leaving it
  // behind blocks the next run, so every failure deletes it.
  await _fillSubmission(context, client, plan, submissionId, created.clone);
  await _commitSubmission(context, client, plan.safeAppId, submissionId);
  return _awaitSubmission(context, client, plan, submissionId, sleep: sleep);
}

/// Creates the submission of this run, first deleting a pending one if the
/// target allows it.
Future<({String id, Map<String, Object?> clone})> _createSubmission(
  VerbContext context,
  MicrosoftStoreClient client,
  _SubmissionPlan plan,
) async {
  final target = plan.target;
  final safeAppId = plan.safeAppId;
  // A pending submission blocks creating a new one.
  final app = await client.getApplication(context, safeAppId);
  final pending = app['pendingApplicationSubmission'];
  if (pending is Map<String, Object?>) {
    final pendingId = pending['id'];
    if (pendingId is String && pendingId.trim().isNotEmpty) {
      if (!target.deletePendingSubmission) {
        throw ShipException(
          'Microsoft Store application `$safeAppId` already has a pending '
          'submission (`${pendingId.trim()}`); complete or delete it in '
          'Partner Center, or set `deletePendingSubmission: true`',
          exitCode: ExitCode.invalidFile,
        );
      }
      context.log(
        'deleting existing pending Microsoft Store submission '
        '`${pendingId.trim()}`',
      );
      await client.deleteSubmission(
        context,
        safeAppId,
        pendingId.trim(),
      );
    }
  }

  // The clone carries the listings and the existing packages.
  final created = await client.createSubmission(context, safeAppId);
  final rawSubId = created['id'];
  if (rawSubId is! String || rawSubId.trim().isEmpty) {
    throw const ShipException(
      'Microsoft Store createSubmission response is missing `id`',
    );
  }
  final submissionId = rawSubId.trim();

  return (id: submissionId, clone: created);
}

/// Writes the package and the listing into the submission [submissionId], a
/// clone of the last published one, and uploads the package.
Future<void> _fillSubmission(
  VerbContext context,
  MicrosoftStoreClient client,
  _SubmissionPlan plan,
  String submissionId,
  Map<String, Object?> created,
) async {
  final (
    :target,
    :safeAppId,
    :packagePath,
    :packageFile,
    :ext,
    :packageFileName,
    :notes,
  ) = plan;
  try {
    final rawUploadUrl = created['fileUploadUrl'];
    if (rawUploadUrl is! String || rawUploadUrl.trim().isEmpty) {
      throw ShipException(
        'Microsoft Store submission `$submissionId` is missing '
        '`fileUploadUrl`',
      );
    }
    final parsedUploadUri = Uri.tryParse(rawUploadUrl.trim());
    if (parsedUploadUri == null ||
        parsedUploadUri.scheme != 'https' ||
        parsedUploadUri.host.isEmpty) {
      throw const ShipException(
        'refusing to upload Microsoft Store package to non-HTTPS SAS URL',
        exitCode: ExitCode.invalidFile,
      );
    }
    final uploadUri = normalizeAzureSasUri(parsedUploadUri);

    // The Store rejects a package whose version and architecture are
    // already in the submission only after the upload; the clone already
    // lists those versions.
    _requireUnusedPackageVersion(
      created,
      ownVersion: _readPackageVersion(packageFile, ext),
    );

    final updatedPayload = _buildUpdatedSubmissionPayload(
      created,
      packageFileName: packageFileName,
      target: target,
      releaseNotes: notes,
      log: context.log,
    );
    await client.updateSubmission(
      context,
      safeAppId,
      submissionId,
      updatedPayload,
    );

    // The Store takes `.msixupload`; a bare package is wrapped first.
    if (ext == '.msixupload') {
      await client.uploadPackageBlob(context, uploadUri, packageFile);
    } else {
      await context.withScratchDir((scratchDir) async {
        final uploadZip = File(
          p.join(
            scratchDir.path,
            '${p.basenameWithoutExtension(packageFileName)}.msixupload',
          ),
        );
        try {
          ZipWriter.writeSingleStoredFile(
            packageFile,
            packageFileName,
            uploadZip,
          );
        } on ZipException catch (error) {
          throw ShipException(
            'failed to package `$packagePath` into `.msixupload`: '
            '${error.message}',
            exitCode: ExitCode.invalidFile,
          );
        }
        await client.uploadPackageBlob(context, uploadUri, uploadZip);
      }, prefix: 'xtask_msstore_');
    }
  } on Object catch (error, stackTrace) {
    // Only the returned exception names a submission that stayed behind.
    Error.throwWithStackTrace(
      await _abandonSubmission(
        context,
        client,
        safeAppId,
        submissionId,
        error,
      ),
      stackTrace,
    );
  }
}

/// Commits the submission [submissionId]. Returns when the Store accepted the
/// commit or may have; throws when it did not or nothing tells.
Future<void> _commitSubmission(
  VerbContext context,
  MicrosoftStoreClient client,
  String safeAppId,
  String submissionId,
) async {
  // Commit is the point of no return. A commit that fails without an
  // answer may still have gone through, so the status decides.
  try {
    await client.commitSubmission(context, safeAppId, submissionId);
  } on ShipHttpException catch (error) {
    final status = error.statusCode;
    if (status != null && status < 500) {
      throw await _abandonSubmission(
        context,
        client,
        safeAppId,
        submissionId,
        error,
      );
    }
    if (context.isInterrupted) {
      throw ShipException(
        'Microsoft Store submission `$submissionId` commit was interrupted; '
        'it may or may not have been accepted, so it was not deleted: check '
        'Partner Center before re-running',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    final MicrosoftStoreSubmissionStatus current;
    try {
      current = await client.getSubmissionStatus(
        context,
        safeAppId,
        submissionId,
      );
    } on ShipException catch (statusError) {
      throw ShipException(
        'committing Microsoft Store submission `$submissionId` failed '
        '(${error.message}) and its status could not be read '
        '(${statusError.message}); check Partner Center before re-running, '
        'the submission was not deleted',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    if (current.isPendingCommit || current.isCommitRejected) {
      throw await _abandonSubmission(
        context,
        client,
        safeAppId,
        submissionId,
        ShipException(
          'committing Microsoft Store submission `$submissionId` failed '
          '(${error.message}) and it was not accepted (status '
          '`${current.status}`)',
        ),
      );
    }
    if (current.isFailed) {
      throw ShipException(
        'Microsoft Store submission `$submissionId` was accepted after an '
        'ambiguous commit error (${error.message}) and later failed with '
        'status `${current.status}`',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
    context.log(
      'commit of Microsoft Store submission `$submissionId` gave no answer '
      'but its status is `${current.status}`; treating it as committed',
    );
  }
  context.log(
    '✓ committed Microsoft Store submission `$submissionId` for `$safeAppId`',
  );
}

/// Polls the committed submission [submissionId] until the Store has taken the
/// commit, or has certified it when the target waits for that.
Future<MicrosoftStoreUploadResult> _awaitSubmission(
  VerbContext context,
  MicrosoftStoreClient client,
  _SubmissionPlan plan,
  String submissionId, {
  required Future<void> Function(Duration delay)? sleep,
}) async {
  final target = plan.target;
  final safeAppId = plan.safeAppId;
  final packageFileName = plan.packageFileName;
  // The commit call answers before the Store has taken the commit:
  // `CommitFailed` comes later, from `CommitStarted` (submission status
  // docs; msstore-cli polls out of `CommitStarted` the same way). Without
  // waiting for certification, the poll ends once the commit is taken.
  final commitOnly = !target.waitForCertification;

  // The commit was accepted, so a failure from here on is exit 4, except
  // a commit the Store refuses afterwards.
  var commitRejected = false;
  final PollResult<MicrosoftStoreSubmissionStatus> pollResult;
  try {
    pollResult = await pollUntil<MicrosoftStoreSubmissionStatus>(
      context,
      waits: target.waits,
      sleep: sleep,
      label: 'Microsoft Store submission $submissionId',
      check: (_) async {
        final status = await client.getSubmissionStatus(
          context,
          safeAppId,
          submissionId,
        );
        if (status.isPublished ||
            (status.isPendingPublication &&
                target.publishMode != MicrosoftStorePublishMode.immediate)) {
          return PollResult.succeeded(status, message: status.status);
        }
        if (status.isCommitRejected) {
          commitRejected = true;
          return PollResult.failed(
            message: status.errors.isEmpty
                ? status.status
                : '${status.status}: ${status.errors.join('; ')}',
          );
        }
        if (status.isFailed) {
          final details = status.errors.isEmpty
              ? status.status
              : '${status.status}: ${status.errors.join('; ')}';
          return PollResult.failed(message: details);
        }
        if (commitOnly && !status.isCommitInProgress) {
          return PollResult.succeeded(status, message: status.status);
        }
        return PollResult.pending(message: 'status: ${status.status}');
      },
    );
  } on ShipException catch (error) {
    throw ShipException(
      'Microsoft Store submission `$submissionId` was committed, but status '
      'polling failed: ${error.message}',
      exitCode: ExitCode.continuationFailed,
    );
  }

  if (commitRejected) {
    throw await _abandonSubmission(
      context,
      client,
      safeAppId,
      submissionId,
      ShipException(
        'Microsoft Store refused the commit of submission `$submissionId`: '
        '${pollResult.message ?? 'unknown failure'}',
      ),
    );
  }

  if (pollResult.isSucceeded && pollResult.value != null) {
    return MicrosoftStoreUploadResult(
      applicationId: safeAppId,
      submissionId: submissionId,
      packageFileName: packageFileName,
      committed: true,
      finalStatus: pollResult.value,
    );
  }

  if (pollResult.interrupted) {
    throw ShipException(
      'Microsoft Store submission `$submissionId` was committed, but '
      'certification polling was interrupted',
      exitCode: ExitCode.continuationFailed,
    );
  }
  if (pollResult.timedOut) {
    final unfinished = commitOnly
        ? 'the Store did not finish taking the commit'
        : 'certification did not finish';
    throw ShipException(
      'Microsoft Store submission `$submissionId` was committed, but '
      '$unfinished within the polling budget '
      '(${pollResult.message ?? 'pending'})',
      exitCode: ExitCode.continuationFailed,
    );
  }

  throw ShipException(
    'Microsoft Store submission `$submissionId` was committed, but '
    'certification/publishing failed: '
    '${pollResult.message ?? 'unknown failure'}',
    exitCode: ExitCode.continuationFailed,
  );
}

/// Returns an `xtask` [Verb] wrapping [uploadToMicrosoftStore].
Verb microsoftStoreUpload({
  required MicrosoftStoreTarget target,
  required String packagePath,
  String? version,
  MicrosoftStoreClient? client,
  ShipHttpTransport? transport,
  ShipHost? host,
  DateTime Function()? now,
  Future<void> Function(Duration delay)? sleep,
}) => shipVerb('microsoftStoreUpload', (context) async {
  await uploadToMicrosoftStore(
    context,
    target: target,
    packagePath: packagePath,
    version: version,
    client: client,
    transport: transport,
    host: host,
    now: now,
    sleep: sleep,
  );
});

Map<String, Object?> _buildUpdatedSubmissionPayload(
  Map<String, Object?> created, {
  required String packageFileName,
  required MicrosoftStoreTarget target,
  required LocalizedNotes? releaseNotes,
  required void Function(String message) log,
}) {
  final payload = _deepCloneMap(created);

  // Update applicationPackages.
  final existingPackages = payload['applicationPackages'];
  final nextPackages = <Map<String, Object?>>[];
  if (existingPackages is List<Object?>) {
    for (final item in existingPackages) {
      if (item is Map<String, Object?>) {
        final copy = _deepCloneMap(item);
        if (target.deleteOldPackages) {
          copy['fileStatus'] = 'PendingDelete';
        }
        nextPackages.add(copy);
      }
    }
  }
  nextPackages.add(<String, Object?>{
    'fileName': packageFileName,
    'fileStatus': 'PendingUpload',
    'minimumDirectXVersion': 'None',
    'minimumSystemRam': 'None',
  });
  payload['applicationPackages'] = nextPackages;

  // Update targetPublishMode & targetPublishDate.
  payload['targetPublishMode'] = target.publishMode.apiValue;
  if (target.publishMode == MicrosoftStorePublishMode.specificDate &&
      target.targetPublishDate != null) {
    payload['targetPublishDate'] = target.targetPublishDate!
        .toUtc()
        .toIso8601String();
  } else {
    payload['targetPublishDate'] = null;
  }

  // Update gradual package rollout nested under packageDeliveryOptions.
  if (target.gradualRolloutPercentage case final pct?) {
    final existingDelivery = payload['packageDeliveryOptions'];
    final deliveryOptions = existingDelivery is Map<String, Object?>
        ? _deepCloneMap(existingDelivery)
        : <String, Object?>{};
    final existingRollout = deliveryOptions['packageRollout'];
    final rollout = existingRollout is Map<String, Object?>
        ? _deepCloneMap(existingRollout)
        : <String, Object?>{};
    rollout['isPackageRollout'] = true;
    rollout['packageRolloutPercentage'] = pct;
    deliveryOptions['packageRollout'] = rollout;
    payload['packageDeliveryOptions'] = deliveryOptions;
  }

  // Update localized listings.<locale>.baseListing.releaseNotes ONLY on
  // locales that already exist in the cloned submission.
  if (releaseNotes != null && releaseNotes.isNotEmpty) {
    final rawListings = payload['listings'];
    if (rawListings is Map<String, Object?> && rawListings.isNotEmpty) {
      final listings = _deepCloneMap(rawListings);
      var matchedCount = 0;

      for (final MapEntry(key: locale, value: text)
          in releaseNotes.byLocale.entries) {
        final matchedKey = _findKeyCaseInsensitive(listings, locale);
        if (matchedKey == null) {
          log(
            'warning: Microsoft Store submission has no existing listing for '
            'locale `$locale`; skipping release notes for `$locale`',
          );
          continue;
        }
        matchedCount++;
        final existingListing = listings[matchedKey];
        final listingMap = existingListing is Map<String, Object?>
            ? _deepCloneMap(existingListing)
            : <String, Object?>{};
        final existingBase = listingMap['baseListing'];
        final baseListing = existingBase is Map<String, Object?>
            ? _deepCloneMap(existingBase)
            : <String, Object?>{};
        baseListing['releaseNotes'] = text;
        listingMap['baseListing'] = baseListing;
        listings[matchedKey] = listingMap;
      }

      if (matchedCount == 0) {
        final provided = releaseNotes.byLocale.keys.join(', ');
        final available = listings.keys.join(', ');
        throw ShipException(
          'none of the provided Microsoft Store release notes locales '
          '($provided) matched existing submission listings ($available)',
          exitCode: ExitCode.invalidFile,
        );
      }
      payload['listings'] = listings;
    } else {
      final provided = releaseNotes.byLocale.keys.join(', ');
      log(
        'warning: Microsoft Store submission has no existing listings; '
        'skipping release notes for $provided',
      );
    }
  }

  return payload;
}

String _extractPrimaryPackageNameFromUploadZip(
  File file, {
  required String packagePath,
}) {
  final ZipReader reader;
  try {
    reader = ZipReader.fromFile(file);
  } on ZipException catch (error) {
    throw ShipException(
      'invalid `.msixupload` archive `$packagePath`: ${error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  for (final header in reader.listEntries()) {
    if (header.isDirectory) {
      continue;
    }
    if (_isPackageName(header.name)) {
      return header.name;
    }
  }
  throw ShipException(
    '`.msixupload` archive `$packagePath` contains no `.msix`, `.msixbundle`, '
    '`.appx`, or `.appxbundle` package',
    exitCode: ExitCode.invalidFile,
  );
}

void _validateTargetOptions(MicrosoftStoreTarget target) {
  if (target.publishMode == MicrosoftStorePublishMode.specificDate &&
      target.targetPublishDate == null) {
    throw const ShipException(
      'MicrosoftStoreTarget.targetPublishDate is required when publishMode is '
      'MicrosoftStorePublishMode.specificDate',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (target.gradualRolloutPercentage case final pct?) {
    if (!pct.isFinite || pct <= 0 || pct > 100) {
      throw ShipException(
        'MicrosoftStoreTarget.gradualRolloutPercentage must be > 0 and <= 100, '
        'got $pct',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

String? _findKeyCaseInsensitive(Map<String, Object?> map, String target) {
  if (map.containsKey(target)) {
    return target;
  }
  final lower = target.toLowerCase();
  for (final key in map.keys) {
    if (key.toLowerCase() == lower) {
      return key;
    }
  }
  return null;
}

/// Deletes the submission this run created and returns the error to throw.
///
/// Best effort: when the delete fails too, the message names the submission
/// so the person can remove it in Partner Center. The exit code of [error] is
/// kept for a [ShipException].
Future<ShipException> _abandonSubmission(
  VerbContext context,
  MicrosoftStoreClient client,
  String applicationId,
  String submissionId,
  Object error,
) async {
  final reason = error is ShipException ? error.message : '$error';
  final code = error is ShipException ? error.exitCode : ExitCode.taskFailed;
  try {
    await client.deleteSubmission(context, applicationId, submissionId);
    context.log(
      'deleted unfinished Microsoft Store submission `$submissionId`',
    );
    return ShipException(reason, exitCode: code, cause: error);
  } on Object catch (deleteError) {
    final detail = deleteError is ShipException
        ? deleteError.message
        : '$deleteError';
    return ShipException(
      '$reason; deleting the unfinished submission `$submissionId` also '
      'failed ($detail), remove it in Partner Center before the next run',
      exitCode: code,
      cause: error,
    );
  }
}

final _packageVersionPattern = RegExp(r'^\d+(?:\.\d+){1,3}$');

/// Reads `Identity/@Version` and architecture from the manifest of
/// [packageFile], or `null` when it cannot be read (the check is then
/// skipped, the Store still enforces it).
({String version, String? architecture})? _readPackageVersion(
  File packageFile,
  String ext,
) {
  Directory? tempDir;
  try {
    var reader = ZipReader.fromFile(packageFile);
    if (ext == '.msixupload') {
      final inner = reader.listEntries().where(
        (header) => !header.isDirectory && _isPackageName(header.name),
      );
      if (inner.isEmpty) {
        return null;
      }
      final bytes = reader.readEntry(inner.first.name)?.bytes;
      if (bytes == null) {
        return null;
      }
      // Stage inner archive to disk so ZipReader.fromFile avoids a second
      // full-buffer copy via ZipReader.fromBytes.
      tempDir = Directory.systemTemp.createTempSync('xtask_msix_ver_');
      final staged = File(p.join(tempDir.path, 'inner.zip'))
        ..writeAsBytesSync(bytes, flush: true);
      reader = ZipReader.fromFile(staged);
    }
    const manifestTargets = {
      'appxmanifest.xml',
      'appxmetadata/appxbundlemanifest.xml',
      'appxbundlemanifest.xml',
    };
    for (final header in reader.listEntries()) {
      if (header.isDirectory) {
        continue;
      }
      if (!manifestTargets.contains(header.name.toLowerCase())) {
        continue;
      }
      final manifest = reader.readEntry(header.name)?.bytes;
      if (manifest == null) {
        continue;
      }
      final identity = readMsixIdentity(
        utf8.decode(manifest, allowMalformed: true),
        ignoreCase: true,
      );
      final version = identity?['Version'];
      if (version != null && _packageVersionPattern.hasMatch(version)) {
        final architecture = identity?['ProcessorArchitecture'];
        return (
          version: version,
          architecture: (architecture?.isEmpty ?? true) ? null : architecture,
        );
      }
    }
  } on Object {
    return null;
  } finally {
    if (tempDir != null && tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of temp inspection directory.
      }
    }
  }
  return null;
}

List<int>? _parseDottedVersion(String? text) {
  if (text == null) {
    return null;
  }
  final parts = text.trim().split('.');
  final out = <int>[];
  for (final part in parts) {
    final value = int.tryParse(part);
    if (value == null || value < 0) {
      return null;
    }
    out.add(value);
  }
  return out.isEmpty ? null : out;
}

int _compareVersions(List<int> a, List<int> b) {
  for (var i = 0; i < 4; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) {
      return x.compareTo(y);
    }
  }
  return 0;
}

/// Refuses with [ExitCode.invalidFile] when the cloned submission [created]
/// already holds a package with [ownVersion] and the same architecture: the
/// Store identifies a package by name, version and architecture, which must be
/// unique. A lower or higher version is fine; the Store accepts packages in any
/// order (Package version numbering, "you can submit these packages in any
/// order"). Skips the check when either side has no readable version.
void _requireUnusedPackageVersion(
  Map<String, Object?> created, {
  required ({String version, String? architecture})? ownVersion,
}) {
  final existing = created['applicationPackages'];
  final own = _parseDottedVersion(ownVersion?.version);
  if (ownVersion == null || own == null || existing is! List<Object?>) {
    return;
  }
  final ownArch = ownVersion.architecture?.trim().toLowerCase();
  bool comparable(String? other) =>
      ownArch == null ||
      other == null ||
      ownArch == 'neutral' ||
      other.trim().toLowerCase() == 'neutral' ||
      other.trim().toLowerCase() == ownArch;
  for (final item in existing) {
    if (item is! Map<String, Object?>) {
      continue;
    }
    final raw = item['version'];
    final other = _parseDottedVersion(raw is String ? raw : null);
    final arch = item['architecture'];
    if (other == null || !comparable(arch is String ? arch : null)) {
      continue;
    }
    if (_compareVersions(own, other) == 0) {
      throw ShipException(
        'package version ${ownVersion.version} is already in the Microsoft '
        'Store submission (version $raw, same architecture); raise the '
        'version (the Store requires the 4th part to be 0, so bump '
        'major.minor.patch, a new build number is not enough)',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
}

Map<String, Object?> _deepCloneMap(Map<String, Object?> source) => {
  for (final MapEntry(:key, :value) in source.entries) key: _deepClone(value),
};

Object? _deepClone(Object? value) {
  if (value is Map<String, Object?>) {
    return _deepCloneMap(value);
  }
  if (value is List<Object?>) {
    return [for (final item in value) _deepClone(item)];
  }
  return value;
}
