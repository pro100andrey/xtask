/// What an answer of Partner Center, Azure AD or Azure Blob that is not a
/// success says, secrets taken out.
library;

import '../common/http_transport.dart';
import '../common/redaction.dart';

/// The error of an answer that is not a success, with [secrets] taken out.
ShipHttpException buildError({
  required String service,
  required String method,
  required Uri uri,
  required ShipHttpResponse response,
  required List<String> secrets,
}) {
  final authority = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  final pathLabel = uri.path.isEmpty ? '/' : uri.path;
  final target = '${uri.scheme}://$authority$pathLabel';
  final summary = _extractApiErrorSummary(response, secrets);
  final message = redactSecrets(
    summary == null
        ? '$service $method $target failed with HTTP ${response.statusCode}'
        : '$service $method $target failed (HTTP ${response.statusCode}): '
              '$summary',
    secrets,
  );
  return ShipHttpException(message, statusCode: response.statusCode);
}

String? _extractApiErrorSummary(
  ShipHttpResponse response,
  List<String> secrets,
) {
  if (response.bodyBytes.isEmpty) {
    return null;
  }
  try {
    final json = response.jsonMap();
    final parts = <String>[];
    for (final key in const [
      'code',
      'error',
      'message',
      'error_description',
    ]) {
      final value = json[key];
      if (value is String && value.trim().isNotEmpty) {
        parts.add(value.trim());
      }
    }
    if (parts.isNotEmpty) {
      return parts.join(': ');
    }
  } on FormatException {
    // Non-JSON response body (for example Azure Blob XML error).
  }
  // Redacted before the cut, which could leave the start of a secret.
  final text = redactSecrets(response.bodyText, secrets).trim();
  if (text.isEmpty) {
    return null;
  }
  return text.length > 300 ? '${text.substring(0, 300)}...' : text;
}
