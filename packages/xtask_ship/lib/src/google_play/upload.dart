/// The `googlePlayUpload` verb and what an upload answers.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '../_internal.dart';
import '../android_artifact.dart';
import '../android_config.dart';
import '../http_transport.dart';
import '../platform.dart';
import '../release_notes.dart';
import '../secret.dart';
import '../ship_verb.dart';
import '../version.dart';
import '../zip.dart';
import 'auth.dart';
import 'client.dart';
import 'errors.dart';

/// Result of a completed or validated-only Google Play upload transaction.
final class GooglePlayUploadResult {
  /// Creates a [GooglePlayUploadResult].
  const GooglePlayUploadResult({
    required this.packageName,
    required this.editId,
    required this.versionCode,
    required this.track,
    required this.status,
    required this.validatedOnly,
    this.uploadedMappingFile = false,
    this.uploadedNativeDebugSymbols = false,
    this.sentForReview = true,
    this.userFraction,
    this.releaseName,
  });

  /// Android application ID that was updated.
  final String packageName;

  /// Google Play edit identifier created for this transaction.
  final String editId;

  /// `versionCode` reported by Google Play for the uploaded `.aab`.
  final int versionCode;

  /// Track updated by this release.
  final PlayTrack track;

  /// Release status applied to [track].
  final PlayReleaseStatus status;

  /// Whether the transaction stopped after `:validate` and deleted the edit
  /// without committing.
  final bool validatedOnly;

  /// Whether a ProGuard/R8 `mapping.txt` deobfuscation file was uploaded.
  final bool uploadedMappingFile;

  /// Whether a native debug symbols `.zip` deobfuscation file was uploaded.
  final bool uploadedNativeDebugSymbols;

  /// Whether the commit let Google Play send the app's changes for review.
  ///
  /// `false` when the commit carried `changesNotSentForReview=true` (set in
  /// the target, or by `retryWithoutSendingForReview` after Google Play
  /// refused): the release is committed but waits for "Send for review" in
  /// Play Console. Always `false` for a [validatedOnly] result.
  final bool sentForReview;

  /// Optional staged-rollout user fraction sent to Google Play.
  final double? userFraction;

  /// Optional release name sent to Google Play.
  final String? releaseName;

  @override
  String toString() =>
      'GooglePlayUploadResult('
      'packageName: $packageName, '
      'editId: $editId, '
      'versionCode: $versionCode, '
      'track: ${track.name}, '
      'status: ${status.apiValue}, '
      'validatedOnly: $validatedOnly, '
      'sentForReview: $sentForReview)';
}

/// Uploads an Android App Bundle at [bundlePath] to Google Play using [target]
/// and optionally runs [onCommitted] after the edit has been committed.
///
/// If [onCommitted] throws AFTER Google Play committed the edit, throws a
/// [ShipException] with [ExitCode.continuationFailed] (`4`) so CI callers know
/// the release is already live/committed on Google Play and cannot be retried
/// with the same `versionCode`.
///
/// [onCommitted] is not called when [GooglePlayTarget.validateOnly] is `true`.
Future<GooglePlayUploadResult> uploadToGooglePlay(
  VerbContext context, {
  required GooglePlayTarget target,
  required String bundlePath,
  String? version,
  GooglePlayClient? client,
  ShipHttpTransport? transport,
  Future<void> Function(GooglePlayUploadResult result)? onCommitted,
  ShipHost? host,
}) async {
  if (client != null && transport != null) {
    throw ArgumentError('cannot specify both `client` and `transport`');
  }
  final ownedHttpClient = client == null && transport == null
      ? DartIoShipHttpClient()
      : null;
  final effectiveClient =
      client ?? GooglePlayClient(transport: transport ?? ownedHttpClient!.call);

  final GooglePlayUploadResult result;
  try {
    result = await effectiveClient.upload(
      context,
      target: target,
      bundlePath: bundlePath,
      version: version,
      host: host,
    );
  } finally {
    ownedHttpClient?.close();
  }

  if (onCommitted != null && !result.validatedOnly) {
    try {
      await onCommitted(result);
    } on Object catch (error) {
      throw ShipException(
        'Google Play edit `${result.editId}` (versionCode '
        '${result.versionCode}) was committed to track '
        '`${result.track.name}`, but post-commit step failed: $error',
        exitCode: ExitCode.continuationFailed,
        cause: error,
      );
    }
  }
  return result;
}

/// `do:` verb wrapping [uploadToGooglePlay].
///
/// When [bundlePath] is omitted, expects the `.aab` path as the single
/// positional argument in [VerbContext.args]. Preserves
/// [ExitCode.continuationFailed] (`4`) if [onCommitted] fails after commit.
Verb googlePlayUpload({
  required GooglePlayTarget target,
  String? bundlePath,
  String? version,
  GooglePlayClient? client,
  ShipHttpTransport? transport,
  Future<void> Function(GooglePlayUploadResult result)? onCommitted,
  ShipHost? host,
}) => shipVerb(
  'googlePlayUpload',
  maxArguments: bundlePath == null ? 1 : 0,
  (context) async {
    final bundle =
        bundlePath ?? (context.args.isEmpty ? null : context.args.first);
    if (bundle == null) {
      throw const ShipException(
        'give the path to the `.aab` Android App Bundle to upload',
        exitCode: ExitCode.invalidFile,
      );
    }
    final result = await uploadToGooglePlay(
      context,
      target: target,
      bundlePath: bundle,
      version: version,
      client: client,
      transport: transport,
      onCommitted: onCommitted,
      host: host,
    );
    final action = result.validatedOnly
        ? 'validated (not committed)'
        : result.sentForReview
        ? 'committed'
        : 'committed, NOT sent for review (press "Send for review" in '
              'Google Play Console)';
    context.log(
      'Google Play $action: ${result.packageName} versionCode '
      '${result.versionCode} on track `${result.track.name}` '
      '(status: ${result.status.apiValue}, edit: ${result.editId})',
    );
  },
);

/// An upload [planPlayUpload] found nothing to refuse in.
typedef PlayUploadPlan = ({
  GooglePlayTarget target,
  File bundleFile,
  File? mappingFile,
  File? nativeSymbolsFile,
  LocalizedNotes? notes,

  /// Answers the bearer token of each request.
  Future<String> Function() getToken,
});

/// Refuses everything that can be refused before an edit is opened: the target,
/// the files, the release notes and the secret. No request is sent.
Future<PlayUploadPlan> planPlayUpload(
  VerbContext context,
  PlayAccess access, {
  required GooglePlayTarget target,
  required String bundlePath,
  String? version,
  ShipHost? host,
}) async {
  if (context.isInterrupted) {
    throw const ShipException('interrupted before Google Play upload');
  }

  final effectiveHost = host ?? ShipHost.current();

  // Everything that can be refused is refused before an edit is opened.
  target.validate();

  final resolvedBundlePath = _resolveExistingFilePath(
    context,
    bundlePath,
    label: 'Android App Bundle',
  );
  if (p.extension(resolvedBundlePath).toLowerCase() != '.aab') {
    throw ShipException(
      'Google Play upload requires an `.aab` Android App Bundle, got '
      '`$bundlePath`',
      exitCode: ExitCode.invalidFile,
    );
  }
  await verifyAndroidArtifact(context, resolvedBundlePath);
  final bundleFile = File(resolvedBundlePath);

  File? mappingFile;
  if (target.mappingFile case final rawMapping?) {
    final resolved = _resolveExistingFilePath(
      context,
      rawMapping,
      label: 'ProGuard/R8 mapping file',
    );
    final file = File(resolved);
    if (file.lengthSync() == 0) {
      throw ShipException(
        'ProGuard/R8 mapping file `$rawMapping` is empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    mappingFile = file;
  }

  File? nativeSymbolsFile;
  if (target.nativeDebugSymbols case final rawSymbols?) {
    final resolved = _resolveExistingFilePath(
      context,
      rawSymbols,
      label: 'native debug symbols archive',
    );
    final file = File(resolved);
    if (file.lengthSync() == 0) {
      throw ShipException(
        'native debug symbols archive `$rawSymbols` is empty',
        exitCode: ExitCode.invalidFile,
      );
    }
    try {
      final reader = ZipReader.fromFile(file);
      if (reader.listEntries().isEmpty) {
        throw ShipException(
          'native debug symbols archive `$rawSymbols` contains no ZIP '
          'entries',
          exitCode: ExitCode.invalidFile,
        );
      }
    } on ZipException catch (error) {
      throw ShipException(
        'native debug symbols archive `$rawSymbols` is not a valid ZIP: '
        '${error.message}',
        exitCode: ExitCode.invalidFile,
      );
    } on FileSystemException catch (error) {
      throw ShipException(
        'cannot read native debug symbols archive `$rawSymbols`: '
        '${error.osError?.message ?? error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
    nativeSymbolsFile = file;
  }

  LocalizedNotes? notes;
  if (target.releaseNotes case final notesSource?) {
    final notesVersion = _resolveNotesVersion(
      context,
      source: notesSource,
      version: version,
    );
    notes = await loadReleaseNotes(
      context,
      notesSource,
      version: notesVersion,
    );
    assertValidReleaseNotes(
      notes,
      maxChars: googlePlayReleaseNotesMaxChars,
      storeName: 'Google Play',
    );
  }

  return (
    target: target,
    bundleFile: bundleFile,
    mappingFile: mappingFile,
    nativeSymbolsFile: nativeSymbolsFile,
    notes: notes,
    getToken: await access.tokenGetter(context, target.auth, effectiveHost),
  );
}

/// Carries out [plan]: one edit that is opened, filled, validated and
/// committed, and deleted when anything fails before the commit.
Future<GooglePlayUploadResult> publishPlayUpload(
  VerbContext context,
  PlayApi api,
  PlayUploadPlan plan,
) async {
  final target = plan.target;
  final getToken = plan.getToken;
  final encodedPkg = Uri.encodeComponent(target.packageName);

  // An orphaned edit expires on its own, so this POST keeps the default of
  // not being repeated.
  final editResponse = await api.sendJson(
    context,
    method: 'POST',
    apiPath: '/androidpublisher/v3/applications/$encodedPkg/edits',
    getToken: getToken,
    body: const <String, Object?>{},
  );
  final rawEditId = editResponse['id'];
  if (rawEditId is! String ||
      rawEditId.trim() != rawEditId ||
      rawEditId.contains('..')) {
    throw const ShipHttpException(
      'Google Play API returned an invalid or missing edit `id`',
    );
  }
  final String editId;
  try {
    editId = validateResourceId(rawEditId, 'Google Play edit `id`');
  } on ShipException {
    throw const ShipHttpException(
      'Google Play API returned an invalid or missing edit `id`',
    );
  }
  final encodedEditId = Uri.encodeComponent(editId);

  var committed = false;
  var deleted = false;

  try {
    final (:versionCode, :uploadedMapping, :uploadedSymbols) = await _fillEdit(
      context,
      api,
      plan,
      encodedPkg: encodedPkg,
      encodedEditId: encodedEditId,
    );

    if (target.validateOnly) {
      deleted = true;
      await api.deleteEdit(
        context,
        encodedPkg: encodedPkg,
        encodedEditId: encodedEditId,
        getToken: getToken,
      );
      return GooglePlayUploadResult(
        packageName: target.packageName,
        editId: editId,
        versionCode: versionCode,
        track: target.track,
        status: target.status,
        validatedOnly: true,
        sentForReview: false,
        uploadedMappingFile: uploadedMapping,
        uploadedNativeDebugSymbols: uploadedSymbols,
        userFraction: target.userFraction,
        releaseName: target.releaseName,
      );
    }

    // A lost answer is never repeated: it may hide a commit that landed,
    // which would come back as 404 and read as a failure, and a CI re-run
    // would upload the same versionCode again. The one recommit below is
    // only for a 400 that says the commit was refused.
    var notSentForReview = target.changesNotSentForReview;
    // The answer's body is not read: a 2xx means Play took the commit, and
    // failing on the body would report a live release as safe to repeat.
    Future<void> sendCommit() => api.send(
      context,
      method: 'POST',
      apiPath:
          '/androidpublisher/v3/applications/$encodedPkg/edits/'
          '$encodedEditId:commit',
      query: {
        if (notSentForReview) 'changesNotSentForReview': 'true',
        if (!target.cancelChangesInReview)
          'changesInReviewBehavior': 'ERROR_IF_IN_REVIEW',
      },
      getToken: getToken,
    );
    try {
      try {
        await sendCommit();
      } on ShipHttpException catch (refusal) {
        final retry = context.isInterrupted
            ? null
            : _commitRetryDecision(
                refusal,
                flagSent: notSentForReview,
                allowNotSent: target.retryWithoutSendingForReview,
              );
        if (retry == null) {
          rethrow;
        }
        notSentForReview = retry;
        context.log(
          retry
              ? 'WARNING: Google Play will not send changes of this app for '
                    'review automatically; committing edit `$editId` again '
                    'with changesNotSentForReview=true '
                    '(retryWithoutSendingForReview). The release is '
                    'committed but NOT sent for review: press "Send for '
                    'review" in Google Play Console.'
              : 'Google Play sends changes of this app for review '
                    'automatically, so changesNotSentForReview is not '
                    'accepted; committing edit `$editId` again without it.',
        );
        await sendCommit();
      }
    } on ShipHttpException catch (error) {
      if (!_commitOutcomeUnknown(error)) {
        rethrow;
      }
      // The edit may have been committed, so it is never deleted.
      committed = true;
      if (context.isInterrupted) {
        throw ShipException(
          'interrupted while committing Google Play edit `$editId`; the '
          'commit may or may not have landed. Before re-running, check in '
          'Google Play Console whether versionCode $versionCode is on track '
          '`${target.track.name}`',
          exitCode: ExitCode.continuationFailed,
          cause: error,
        );
      }
      await _reportUnknownCommit(
        context,
        api,
        error: error,
        encodedPkg: encodedPkg,
        editId: editId,
        target: target,
        versionCode: versionCode,
        notSentForReview: notSentForReview,
        getToken: getToken,
      );
    }
    committed = true;

    return GooglePlayUploadResult(
      packageName: target.packageName,
      editId: editId,
      versionCode: versionCode,
      track: target.track,
      status: target.status,
      validatedOnly: false,
      sentForReview: !notSentForReview,
      uploadedMappingFile: uploadedMapping,
      uploadedNativeDebugSymbols: uploadedSymbols,
      userFraction: target.userFraction,
      releaseName: target.releaseName,
    );
  } on Object {
    if (!committed && !deleted) {
      await api.deleteEditBestEffort(
        context,
        encodedPkg: encodedPkg,
        encodedEditId: encodedEditId,
        getToken: getToken,
      );
    }
    rethrow;
  }
}

/// Uploads the files of [plan] into the edit, sets the track release and has
/// Google Play validate the edit.
Future<({int versionCode, bool uploadedMapping, bool uploadedSymbols})>
_fillEdit(
  VerbContext context,
  PlayApi api,
  PlayUploadPlan plan, {
  required String encodedPkg,
  required String encodedEditId,
}) async {
  final (
    :target,
    :bundleFile,
    :mappingFile,
    :nativeSymbolsFile,
    :notes,
    :getToken,
  ) = plan;
  // No `timeout` on the upload: the transport applies an idle timeout to
  // streamed bodies, which does not cut off a slow but moving uplink.
  final uploadResponse = await api.uploadResumable(
    context,
    apiPath:
        '/upload/androidpublisher/v3/applications/$encodedPkg/edits/'
        '$encodedEditId/bundles',
    file: bundleFile,
    getToken: getToken,
  );
  final bundleJson = decodeJsonObject(
    uploadResponse,
    contextLabel: 'bundle upload',
  );
  final versionCode = _parseVersionCode(bundleJson['versionCode']);

  var uploadedMapping = false;
  if (mappingFile != null) {
    await api.uploadDeobfuscationFile(
      context,
      encodedPkg: encodedPkg,
      encodedEditId: encodedEditId,
      versionCode: versionCode,
      deobfuscationType: 'proguard',
      file: mappingFile,
      getToken: getToken,
    );
    uploadedMapping = true;
  }

  var uploadedSymbols = false;
  if (nativeSymbolsFile != null) {
    await api.uploadDeobfuscationFile(
      context,
      encodedPkg: encodedPkg,
      encodedEditId: encodedEditId,
      versionCode: versionCode,
      deobfuscationType: 'nativeCode',
      file: nativeSymbolsFile,
      getToken: getToken,
    );
    uploadedSymbols = true;
  }

  // `target.track.name` is already validated by `target.validate()` and may
  // contain a single `:` form-factor prefix (e.g. `wear:production`); pass
  // it directly to `_apiUri` (`Uri.replace(path: ...)`) so `:` is never
  // double-encoded to `%253A`.
  final releasePayload = <String, Object?>{
    'versionCodes': <String>['$versionCode'],
    'status': target.status.apiValue,
    'userFraction': ?target.userFraction,
    'inAppUpdatePriority': ?target.inAppUpdatePriority,
    'name': ?target.releaseName,
    if (notes != null && notes.isNotEmpty)
      'releaseNotes': _formatPlayReleaseNotes(notes),
  };
  await api.sendJson(
    context,
    method: 'PUT',
    apiPath:
        '/androidpublisher/v3/applications/$encodedPkg/edits/'
        '$encodedEditId/tracks/${target.track.name}',
    getToken: getToken,
    body: <String, Object?>{
      'track': target.track.name,
      'releases': <Map<String, Object?>>[releasePayload],
    },
  );

  await api.sendJson(
    context,
    method: 'POST',
    apiPath:
        '/androidpublisher/v3/applications/$encodedPkg/edits/'
        '$encodedEditId:validate',
    getToken: getToken,
  );

  return (
    versionCode: versionCode,
    uploadedMapping: uploadedMapping,
    uploadedSymbols: uploadedSymbols,
  );
}

/// The `changesNotSentForReview` value for the one recommit that follows
/// [refusal], or `null` when [refusal] is not a refusal over the parameter.
///
/// Only a `400` is looked at, and only the two wordings known from fastlane
/// `supply`, Bitrise and Codemagic (not from Google): "must not be set"
/// (recommit without the flag, only if it was sent) and "set the query
/// parameter changesNotSentForReview to true" (recommit with it, only when
/// [allowNotSent]).
bool? _commitRetryDecision(
  ShipHttpException refusal, {
  required bool flagSent,
  required bool allowNotSent,
}) {
  if (refusal.statusCode != 400) {
    return null;
  }
  final text = refusal.message.toLowerCase();
  if (!text.contains('changesnotsentforreview')) {
    return null;
  }
  if (text.contains('must not be set')) {
    return flagSent ? false : null;
  }
  if (text.contains(
    'set the query parameter changesnotsentforreview to true',
  )) {
    return !flagSent && allowNotSent ? true : null;
  }
  return null;
}

/// Whether a failed `:commit` may still have been carried out: no answer
/// (timeout, transport error) or a `5xx`. A `4xx` is a
/// refusal and `429` an unprocessed request.
bool _commitOutcomeUnknown(ShipHttpException error) {
  final status = error.statusCode;
  return status == null || status >= 500;
}

/// Always throws: reads the target track on a fresh edit to learn whether
/// the commit that [error] left unclear landed.
Future<Never> _reportUnknownCommit(
  VerbContext context,
  PlayApi api, {
  required ShipHttpException error,
  required String encodedPkg,
  required String editId,
  required GooglePlayTarget target,
  required int versionCode,
  required bool notSentForReview,
  required Future<String> Function() getToken,
}) async {
  final bool? live;
  try {
    live = await _isVersionLiveOnTrack(
      context,
      api,
      encodedPkg: encodedPkg,
      target: target,
      versionCode: versionCode,
      getToken: getToken,
    );
  } on Object catch (checkError) {
    throw ShipHttpException(
      'Google Play commit of edit `$editId` (versionCode $versionCode) '
      'failed (${error.message}) and the track `${target.track.name}` '
      'could not be read to tell whether it landed ($checkError); check '
      'Google Play Console before re-running',
      statusCode: error.statusCode,
      exitCode: ExitCode.continuationFailed,
      cause: error,
    );
  }
  if (live == null) {
    throw ShipHttpException(
      'Google Play commit of edit `$editId` (versionCode $versionCode) '
      'failed (${error.message}) and the track `${target.track.name}` '
      'could not be read to tell whether it landed; check Google Play '
      'Console before re-running',
      statusCode: error.statusCode,
      exitCode: ExitCode.continuationFailed,
      cause: error,
    );
  }
  if (live) {
    const sentNote =
        '; it was committed WITHOUT being sent for review: press "Send for '
        'review" in Google Play Console';
    throw ShipException(
      'Google Play commit of edit `$editId` reported a failure '
      '(${error.message}), but versionCode $versionCode is live on track '
      '`${target.track.name}`: the commit landed; do not upload it again'
      '${notSentForReview ? sentNote : ''}',
      exitCode: ExitCode.continuationFailed,
      cause: error,
    );
  }
  throw ShipHttpException(
    'Google Play commit of edit `$editId` failed (${error.message}) and '
    'versionCode $versionCode is not on track `${target.track.name}`',
    statusCode: error.statusCode,
    cause: error,
  );
}

Future<bool?> _isVersionLiveOnTrack(
  VerbContext context,
  PlayApi api, {
  required String encodedPkg,
  required GooglePlayTarget target,
  required int versionCode,
  required Future<String> Function() getToken,
}) async {
  final opened = await api.sendJson(
    context,
    method: 'POST',
    apiPath: '/androidpublisher/v3/applications/$encodedPkg/edits',
    getToken: getToken,
    body: const <String, Object?>{},
  );
  final id = opened['id'];
  if (id is! String) {
    return null;
  }
  final String safeId;
  try {
    safeId = validateResourceId(id, 'edit id');
  } on ShipException {
    return null;
  }
  final encodedId = Uri.encodeComponent(safeId);
  try {
    final track = await api.sendJson(
      context,
      method: 'GET',
      apiPath:
          '/androidpublisher/v3/applications/$encodedPkg/edits/$encodedId/'
          'tracks/${target.track.name}',
      getToken: getToken,
    );
    final releases = track['releases'];
    if (releases is! List) {
      return false;
    }
    return releases.any(
      (release) =>
          release is Map &&
          release['versionCodes'] is List &&
          (release['versionCodes'] as List).any(
            (code) => '$code' == '$versionCode',
          ),
    );
  } finally {
    await api.deleteEditBestEffort(
      context,
      encodedPkg: encodedPkg,
      encodedEditId: encodedId,
      getToken: getToken,
    );
  }
}

int _parseVersionCode(Object? raw) {
  final parsed = switch (raw) {
    final int value => value,
    final String text => int.tryParse(text.trim(), radix: 10),
    _ => null,
  };
  if (parsed == null || parsed < 1) {
    throw ShipHttpException(
      'Google Play bundle upload response returned invalid `versionCode`: '
      '`$raw`',
    );
  }
  return parsed;
}

List<Map<String, String>> _formatPlayReleaseNotes(LocalizedNotes notes) {
  final locales = notes.locales.toList()..sort();
  return <Map<String, String>>[
    for (final locale in locales)
      <String, String>{'language': locale, 'text': notes[locale]!},
  ];
}

String _resolveExistingFilePath(
  VerbContext context,
  String path, {
  required String label,
}) {
  final resolved = resolveAgainstRoot(context, path, label: '$label path');
  if (!File(resolved).existsSync() || !FileSystemEntity.isFileSync(resolved)) {
    throw ShipException(
      '$label `$path` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return resolved;
}

String _resolveNotesVersion(
  VerbContext context, {
  required ReleaseNotesSource source,
  required String? version,
}) {
  if (version != null && version.trim().isNotEmpty) {
    return version.trim();
  }
  if (source is ChangelogReleaseNotes) {
    try {
      return AppVersion.fromPubspec(context).versionName;
    } on ShipException {
      throw const ShipException(
        'ChangelogReleaseNotes requires `version` (or a valid `pubspec.yaml` '
        'in the repository root)',
        exitCode: ExitCode.invalidFile,
      );
    }
  }
  return '';
}
