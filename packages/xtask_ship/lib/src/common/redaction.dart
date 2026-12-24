/// Keeping secrets out of text that is printed.
library;

/// Minimum length for a value passed to GitHub Actions `::add-mask::`.
///
/// Matches `xtask`'s own `secretMinimumLength`: masking 1–3 character strings
/// would corrupt logs while hiding nothing meaningful.
const ciMaskMinimumLength = 4;

final _lineBreakPattern = RegExp(r'\r?\n');

/// Redacts all [secrets] of length `>= ciMaskMinimumLength` (longest first)
/// from [text], including each non-trivial line (`>= ciMaskMinimumLength`) of
/// multi-line secrets such as PEM private keys.
String redactSecrets(String text, Iterable<String> secrets) {
  if (text.isEmpty) {
    return text;
  }
  final candidates = <String>{};
  for (final raw in secrets) {
    if (raw.length >= ciMaskMinimumLength && raw != '<redacted>') {
      candidates.add(raw);
    }
    final trimmed = raw.trim();
    if (trimmed.length >= ciMaskMinimumLength && trimmed != '<redacted>') {
      candidates.add(trimmed);
    }
    if (raw.contains('\n') || raw.contains('\r')) {
      for (final line in raw.split(_lineBreakPattern)) {
        if (line.length >= ciMaskMinimumLength && line != '<redacted>') {
          candidates.add(line);
        }
        final trimmedLine = line.trim();
        if (trimmedLine.length >= ciMaskMinimumLength &&
            trimmedLine != '<redacted>') {
          candidates.add(trimmedLine);
        }
      }
    }
  }
  if (candidates.isEmpty) {
    return text;
  }
  final ordered = candidates.toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  var sanitized = text;
  for (final secret in ordered) {
    if (sanitized.contains(secret)) {
      sanitized = sanitized.replaceAll(secret, '<redacted>');
    }
  }
  return sanitized;
}
