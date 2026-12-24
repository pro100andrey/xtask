/// What an answer of Google that is not a success says, secrets taken out.
library;

import '../common/http_transport.dart';
import '../common/redaction.dart';

const _sensitiveQueryKeys = <String>{
  'upload_id',
  'access_token',
  'token',
  'sig',
  'signature',
  'key',
};

Map<String, Object?> decodeJsonObject(
  ShipHttpResponse response, {
  required String contextLabel,
}) {
  try {
    return response.jsonMap();
  } on FormatException {
    throw ShipHttpException(
      'Google Play API returned invalid JSON for $contextLabel '
      '(HTTP ${response.statusCode})',
      statusCode: response.statusCode,
    );
  }
}

ShipHttpException buildPlayErrorException({
  required String method,
  required Uri uri,
  required ShipHttpResponse response,
  required String token,
}) {
  final pathLabel = uri.path.isEmpty ? '/' : uri.path;
  final apiError = _parseGoogleApiError(response);
  final hint = _diagnoseGooglePlayError(
    statusCode: response.statusCode,
    path: pathLabel,
    errorMessage: apiError,
  );
  final baseMessage = apiError == null
      ? 'Google Play API $method $pathLabel failed with HTTP '
            '${response.statusCode}'
      : 'Google Play API $method $pathLabel failed (HTTP '
            '${response.statusCode}): $apiError';
  final fullMessage = hint == null ? baseMessage : '$baseMessage\nHint: $hint';
  final secretsToRedact = <String>[token];
  for (final MapEntry(:key, :value) in uri.queryParametersAll.entries) {
    if (_sensitiveQueryKeys.contains(key.toLowerCase())) {
      for (final rawValue in value) {
        secretsToRedact
          ..add(rawValue)
          ..add(Uri.encodeQueryComponent(rawValue));
      }
    }
  }
  final sanitized = redactSecrets(fullMessage, secretsToRedact);
  return ShipHttpException(sanitized, statusCode: response.statusCode);
}

String? _parseGoogleApiError(ShipHttpResponse response) {
  if (response.bodyBytes.isEmpty) {
    return null;
  }
  try {
    final decoded = response.jsonMap();
    final err = decoded['error'];
    if (err is Map<String, Object?>) {
      final status = err['status'] is String
          ? (err['status']! as String).trim()
          : '';
      final message = err['message'] is String
          ? (err['message']! as String).trim()
          : '';
      // The machine-readable reason of `google.rpc.ErrorInfo`, which tells
      // apart refusals that share a status (`CHANGES_ALREADY_IN_REVIEW`).
      final details = err['details'];
      final reasons = <String>[
        if (details is List<Object?>)
          for (final detail in details)
            if (detail is Map<String, Object?> &&
                detail['reason'] is String &&
                (detail['reason']! as String).isNotEmpty)
              detail['reason']! as String,
      ];
      final reasonSuffix = reasons.isEmpty ? '' : ' (${reasons.join(', ')})';
      if (status.isNotEmpty && message.isNotEmpty) {
        return '[$status] $message$reasonSuffix';
      }
      if (message.isNotEmpty) {
        return message;
      }
      if (status.isNotEmpty) {
        return '[$status]';
      }
    }
    if (err is String && err.trim().isNotEmpty) {
      return err.trim();
    }
  } on FormatException {
    // Fall through when response is non-JSON.
  }
  return null;
}

String? parseOAuthError(ShipHttpResponse response) {
  if (response.bodyBytes.isEmpty) {
    return null;
  }
  try {
    final decoded = response.jsonMap();
    final code = decoded['error'] is String
        ? (decoded['error']! as String).trim()
        : '';
    final desc = decoded['error_description'] is String
        ? (decoded['error_description']! as String).trim()
        : '';
    if (code.isNotEmpty && desc.isNotEmpty) {
      return '[$code] $desc';
    }
    if (desc.isNotEmpty) {
      return desc;
    }
    if (code.isNotEmpty) {
      return '[$code]';
    }
  } on FormatException {
    // Non-JSON OAuth error body.
  }
  return null;
}

String? _diagnoseGooglePlayError({
  required int statusCode,
  required String path,
  required String? errorMessage,
}) {
  final lower = (errorMessage ?? '').toLowerCase();

  // Google Play's own wording for a commit it refuses over the parameter, as
  // matched by fastlane supply (`supply/lib/supply/client.rb`).
  if (lower.contains('changesnotsentforreview')) {
    final mustBeUnset = lower.contains('must not be set');
    if (!mustBeUnset) {
      return 'Google Play no longer sends changes of this app for review '
          'automatically (it rejected an update), so the commit is refused '
          'and nothing is committed. Set `retryWithoutSendingForReview: true` '
          'in the `GooglePlayTarget` to commit with '
          '`changesNotSentForReview: true` after this refusal (the release '
          'then waits for "Send for review" in Google Play Console), or '
          'set `changesNotSentForReview: true` from the start.';
    }
    return 'Google Play refuses this commit with `changesNotSentForReview` '
        'set. Set `changesNotSentForReview: false` in the `GooglePlayTarget` '
        'and run again; the release is not committed, so nothing is live yet.';
  }

  if (lower.contains('changes_already_in_review') ||
      lower.contains('already have changes in review')) {
    return 'The app already has changes in review and the target has '
        '`cancelChangesInReview: false`. Wait for that review to complete, or '
        'set `cancelChangesInReview: true` to cancel it and send it again '
        'with this release.';
  }

  if (lower.contains('only releases with status draft') ||
      (lower.contains('draft app') && lower.contains('draft'))) {
    return 'This app is still in draft state in Google Play Console. Use '
        '`status: PlayReleaseStatus.draft` until the first release is '
        'published manually in Google Play Console.';
  }

  if (lower.contains('package not found') ||
      lower.contains('no application was found') ||
      lower.contains('application was not found') ||
      lower.contains('has never been uploaded') ||
      lower.contains('first apk') ||
      lower.contains('uploaded manually') ||
      (statusCode == 404 && path.endsWith('/edits'))) {
    return 'Google Play requires the first `.aab` for a new application to be '
        'uploaded manually once via Google Play Console before the Developer '
        'Publishing API can manage releases.';
  }

  if (lower.contains('version code') &&
      (lower.contains('already been used') ||
          lower.contains('already exists') ||
          lower.contains('already uploaded') ||
          lower.contains('higher version') ||
          lower.contains('must be greater'))) {
    return 'Increment your Android `versionCode` (`buildNumber`) — Google Play '
        'permanently forbids reusing an already-uploaded version code.';
  }

  if (statusCode == 403 &&
      (lower.contains('permission') ||
          lower.contains('not authorized') ||
          lower.contains('forbidden') ||
          lower.contains('access denied'))) {
    return 'Grant the service account or OIDC principal Release Manager '
        'permissions for this app in Google Play Console (Users and '
        'permissions).';
  }

  return null;
}
