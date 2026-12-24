/// Reading a changelog, and naming one, for every verb that has a version to
/// look up in it.
library;

import 'markdown.dart';
import 'paths.dart';

/// [raw], a changelog's path in its package, normalised — or null where it
/// does not stay inside the package or names the package itself.
String? changelogPath(String raw) =>
    normalizeRelativePosixPath(raw, allowDot: false);

/// Why [raw] is no changelog path ([changelogPath]).
String changelogPathRefusal(String raw) =>
    'invalid changelog path `$raw`: must stay inside the package';

/// Whether [text], a changelog, names [version] in a heading — `## 1.2.0`,
/// `## [1.2.0] - 2026-10-23`, `# v1.2.0`.
///
/// In a heading only, and only as a whole: a line mentioning the version in
/// passing is not the entry for it, and `1.2.0-dev.1` is another version.
bool changelogNames(String text, String version) => markdownHeadings(
  text,
).any((heading) => headingNamesVersion(heading.line, version));

/// What [text], a changelog, says under its heading of [version] — the lines
/// after it, up to the next heading of its level or above, trimmed — or null
/// where no heading names [version] as [changelogNames] reads one.
String? changelogEntry(String text, String version) {
  final lines = markdownLines(text);
  int? startLine;
  int? startLevel;
  int? endLine;
  for (final (:lineIndex, :level, :line) in markdownHeadingsInLines(lines)) {
    if (startLine == null) {
      if (headingNamesVersion(line, version)) {
        startLine = lineIndex;
        startLevel = level;
      }
    } else if (level <= startLevel!) {
      endLine = lineIndex;
      break;
    }
  }
  if (startLine == null) {
    return null;
  }
  return lines
      .sublist(startLine + 1, endLine ?? lines.length)
      .join('\n')
      .trim();
}

/// Whether ATX [headingLine] contains [version] (or `v$version`) as a whole
/// version token after stripping CommonMark opening and optional closing `#`s.
bool headingNamesVersion(String headingLine, String version) {
  if (version.isEmpty) {
    return false;
  }
  final content = headingLine
      .replaceFirst(RegExp(r'^ {0,3}#{1,6}(?:[ \t]+|$)'), '')
      .replaceFirst(RegExp(r'(?:^|[ \t]+)#+[ \t]*$'), '');
  final escaped = RegExp.escape(version);
  return RegExp(
    '(?<![0-9A-Za-z_.+\\-#])v?$escaped'
    r'(?:(?![0-9A-Za-z_.+\-#])|(?=\.(?:\s|$)))',
  ).hasMatch(content);
}
