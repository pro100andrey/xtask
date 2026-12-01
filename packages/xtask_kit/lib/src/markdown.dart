/// Scanning Markdown headings without being fooled by `#` comments inside
/// fenced code blocks or `#word` tokens without separating whitespace.
library;

import 'dart:convert';

/// One ATX heading found outside any fenced code block.
typedef MarkdownHeading = ({int lineIndex, int level, String line});

/// Yields every ATX heading in [markdown], ignoring lines inside backtick or
/// tilde fenced code blocks.
Iterable<MarkdownHeading> markdownHeadings(String markdown) =>
    markdownHeadingsInLines(_linesOf(markdown));

/// Splits [markdown] into lines after stripping any leading UTF-8 BOM.
List<String> markdownLines(String markdown) => _linesOf(markdown);

List<String> _linesOf(String markdown) {
  final clean = markdown.startsWith('\uFEFF')
      ? markdown.substring(1)
      : markdown;
  return const LineSplitter().convert(clean);
}

/// Yields every ATX heading across pre-split [lines], ignoring fenced blocks.
Iterable<MarkdownHeading> markdownHeadingsInLines(List<String> lines) sync* {
  String? fenceChar;
  var fenceLength = 0;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (fenceChar != null) {
      if (_closesFence(line, fenceChar, fenceLength)) {
        fenceChar = null;
        fenceLength = 0;
      }
      continue;
    }
    if (_opensFence(line) case (:final char, :final length)) {
      fenceChar = char;
      fenceLength = length;
      continue;
    }
    if (_headingLevel(line) case final level?) {
      yield (lineIndex: i, level: level, line: line);
    }
  }
}

/// Returns `(char, length)` if [line] opens a CommonMark fenced code block.
({String char, int length})? _opensFence(String line) {
  final indent = _leadingSpaces(line);
  if (indent > 3 || indent >= line.length) {
    return null;
  }
  final first = line[indent];
  if (first != '`' && first != '~') {
    return null;
  }
  var end = indent;
  while (end < line.length && line[end] == first) {
    end++;
  }
  final count = end - indent;
  if (count < 3) {
    return null;
  }
  // Backtick info strings cannot contain backticks (CommonMark §4.5).
  if (first == '`' && line.indexOf('`', end) >= 0) {
    return null;
  }
  return (char: first, length: count);
}

/// Whether [line] closes an open fenced code block of [char] with at least
/// [minLength] markers.
bool _closesFence(String line, String char, int minLength) {
  final indent = _leadingSpaces(line);
  if (indent > 3 || indent >= line.length) {
    return false;
  }
  var end = indent;
  while (end < line.length && line[end] == char) {
    end++;
  }
  if (end - indent < minLength) {
    return false;
  }
  for (var i = end; i < line.length; i++) {
    if (line[i] != ' ' && line[i] != '\t') {
      return false;
    }
  }
  return true;
}

/// The heading level (1–6) if [line] is an ATX heading, or null.
int? _headingLevel(String line) {
  final indent = _leadingSpaces(line);
  if (indent > 3 || indent >= line.length || line[indent] != '#') {
    return null;
  }
  var end = indent;
  while (end < line.length && line[end] == '#') {
    end++;
  }
  final level = end - indent;
  if (level > 6) {
    return null;
  }
  if (end < line.length && line[end] != ' ' && line[end] != '\t') {
    return null;
  }
  return level;
}

int _leadingSpaces(String line) {
  var i = 0;
  while (i < line.length && line[i] == ' ') {
    i++;
  }
  return i;
}

/// Whether ATX [headingLine] contains [version] (or `v$version`) as a whole
/// version token after stripping CommonMark opening and optional closing `#`s.
bool headingNamesVersion(String headingLine, String version) {
  final content = headingLine
      .replaceFirst(RegExp(r'^ {0,3}#{1,6}(?:[ \t]+|$)'), '')
      .replaceFirst(RegExp(r'(?:^|[ \t]+)#+[ \t]*$'), '');
  final escaped = RegExp.escape(version);
  return RegExp(
    '(?<![0-9A-Za-z_.+\\-#])v?$escaped'
    r'(?:(?![0-9A-Za-z_.+\-#])|(?=\.(?:\s|$)))',
  ).hasMatch(content);
}
