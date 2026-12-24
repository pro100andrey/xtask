/// The `googlePlayUpload` verb and what an upload answers.
library;

import 'package:xtask/xtask.dart';

import '../android_config.dart';
import '../http_transport.dart';
import '../platform.dart';
import '../secret.dart';
import '../ship_verb.dart';
import 'client.dart';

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
