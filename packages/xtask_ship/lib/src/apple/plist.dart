/// Pure-Dart Apple property list (`.plist`) parser supporting both UTF-8 XML
/// plists and binary `bplist00` archives.
library;

import 'dart:convert';
import 'dart:typed_data';

const _bplistMagic = <int>[
  0x62, // b
  0x70, // p
  0x6c, // l
  0x69, // i
  0x73, // s
  0x74, // t
];
const _bplist00Magic = <int>[..._bplistMagic, 0x30, 0x30]; // bplist00

/// Apple Core Foundation / Cocoa epoch: `2001-01-01T00:00:00Z`.
final _appleEpochUtc = DateTime.utc(2001);
final int _appleEpochMicros = _appleEpochUtc.microsecondsSinceEpoch;

/// Maximum container nesting depth permitted in XML or binary plists.
const _maxNestingDepth = 128;

/// Maximum total object evaluations permitted while decoding a binary plist
/// (guards against DAG exponential-expansion bombs).
const _maxBinaryObjectVisits = 1000000;

/// Maximum cumulative decoded byte budget permitted while decoding a binary
/// plist (guards against DAG memory-amplification bombs).
const int _maxBinaryDecodedBytes = 64 * 1024 * 1024;

/// Maximum safe Dart `DateTime` magnitude in seconds around Unix epoch.
const _maxDateSecondsFromAppleEpoch = 8600000000000;

/// Parses an Apple property list from raw [bytes], auto-detecting binary
/// `bplist00` vs UTF-8 XML plist payloads.
///
/// Returns Dart values corresponding to plist types:
/// - `<dict>` -> `Map<String, Object?>`
/// - `<array>` -> `List<Object?>`
/// - `<string>` -> `String`
/// - `<integer>` -> `int`
/// - `<real>` -> `double`
/// - `<true/>` / `<false/>` -> `bool`
/// - `<date>` -> UTC `DateTime`
/// - `<data>` -> `Uint8List`
/// - binary `null` singleton (`0x00`) -> `null`
///
/// Throws a [FormatException] on malformed, truncated, unsupported, or cyclic
/// plist inputs.
Object? parsePlistBytes(
  Uint8List bytes, {
  int maxDecodedBytes = _maxBinaryDecodedBytes,
}) {
  if (bytes.isEmpty) {
    throw const FormatException('plist input is empty');
  }
  if (_startsWithBytes(bytes, _bplist00Magic)) {
    return parseBinaryPlist(bytes, maxDecodedBytes: maxDecodedBytes);
  }
  if (_startsWithBytes(bytes, _bplistMagic)) {
    final version = bytes.length >= 8
        ? _sanitizePrintable(
            ascii.decode(
              Uint8List.sublistView(bytes, 6, 8),
              allowInvalid: true,
            ),
          )
        : '';
    throw FormatException('unsupported binary plist version `bplist$version`');
  }
  var start = 0;
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    start = 3;
  }
  final String text;
  try {
    text = utf8.decode(
      start == 0 ? bytes : Uint8List.sublistView(bytes, start),
    );
  } on FormatException catch (error) {
    throw FormatException('plist is not valid UTF-8 XML: ${error.message}');
  }
  return parsePlistXml(text);
}

/// Parses a UTF-8 XML Apple property list document [xml].
///
/// Handles XML declarations, `<!DOCTYPE ...>` declarations, XML comments
/// (`<!-- ... -->`), CDATA sections, XML entities (`&amp;`, `&lt;`, `&gt;`,
/// `&quot;`, `&apos;`, `&#...;`, `&#x...;`), self-closing tags, and nested
/// `<dict>`/`<array>` structures.
///
/// Throws a [FormatException] on malformed syntax, invalid entity references,
/// mismatched/unclosed tags, or invalid typed literals.
Object? parsePlistXml(String xml) {
  final source = xml.startsWith('\uFEFF') ? xml.substring(1) : xml;
  return _XmlPlistParser(source).parseDocument();
}

/// Writes [value], of the types [parsePlistBytes] returns, as an XML plist.
///
/// Throws an [ArgumentError] on a value no plist can hold.
String encodePlistXml(Object? value) {
  final out = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln(
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
      '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    )
    ..writeln('<plist version="1.0">');
  _writePlistValue(out, value);
  out.writeln('</plist>');
  return out.toString();
}

String _escapeXml(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('\r', '&#13;');

void _writePlistValue(StringSink out, Object? value) {
  switch (value) {
    case final Map<String, Object?> map:
      out.writeln('<dict>');
      for (final MapEntry(:key, :value) in map.entries) {
        out.writeln('<key>${_escapeXml(key)}</key>');
        _writePlistValue(out, value);
      }
      out.writeln('</dict>');
    // Before lists: a byte list is one too.
    case final Uint8List data:
      out.writeln('<data>${base64.encode(data)}</data>');
    case final List<Object?> list:
      out.writeln('<array>');
      for (final item in list) {
        _writePlistValue(out, item);
      }
      out.writeln('</array>');
    case final String text:
      out.writeln('<string>${_escapeXml(text)}</string>');
    case final bool flag:
      out.writeln(flag ? '<true/>' : '<false/>');
    case final int number:
      out.writeln('<integer>$number</integer>');
    case final double number:
      out.writeln('<real>$number</real>');
    case final DateTime date:
      final iso = date.toUtc().toIso8601String();
      out.writeln('<date>${iso.substring(0, 19)}Z</date>');
    default:
      throw ArgumentError.value(value, 'value', 'not a plist value');
  }
}

/// Parses an Apple binary `bplist00` property list from [bytes].
///
/// Enforces header/trailer bounds checks, offset-table bounds checks, cycle
/// detection, nesting-depth limits, DAG object-visit limits, and cumulative
/// decoded byte limits ([maxDecodedBytes]).
///
/// Throws a [FormatException] on malformed, truncated, cyclic, or unsupported
/// binary plists.
Object? parseBinaryPlist(
  Uint8List bytes, {
  int maxDecodedBytes = _maxBinaryDecodedBytes,
}) => _BinaryPlistParser(bytes, maxDecodedBytes: maxDecodedBytes).parse();

String _sanitizePrintable(String input) => input.replaceAll(
  RegExp(r'[^\x20-\x7e]'),
  '?',
);

bool _startsWithBytes(Uint8List data, List<int> prefix) {
  if (data.length < prefix.length) {
    return false;
  }
  for (var i = 0; i < prefix.length; i++) {
    if (data[i] != prefix[i]) {
      return false;
    }
  }
  return true;
}

// ---------------------------------------------------------------------------
// XML Plist Parser
// ---------------------------------------------------------------------------

final class _XmlTag {
  const _XmlTag({
    required this.name,
    required this.isClosing,
    required this.isSelfClosing,
  });

  final String name;
  final bool isClosing;
  final bool isSelfClosing;
}

final class _XmlPlistParser {
  _XmlPlistParser(this._source);

  final String _source;
  var _pos = 0;

  int get _length => _source.length;

  Object? parseDocument() {
    _skipProlog();
    if (_pos >= _length) {
      throw const FormatException('XML plist document has no <plist> root');
    }
    final rootTag = _readTag();
    if (rootTag.isClosing || rootTag.name != 'plist') {
      throw FormatException(
        'expected <plist> root element, found '
        '${rootTag.isClosing ? '</${rootTag.name}>' : '<${rootTag.name}>'}',
      );
    }
    if (rootTag.isSelfClosing) {
      throw const FormatException('<plist/> root element contains no value');
    }

    _skipWhitespaceAndComments();
    if (_peekClosingTag('plist')) {
      throw const FormatException('<plist> root element contains no value');
    }
    final value = _parseValue(depth: 0);
    _skipWhitespaceAndComments();
    final endTag = _readTag();
    if (!endTag.isClosing || endTag.name != 'plist') {
      throw FormatException(
        'expected </plist>, found '
        '${endTag.isClosing ? '</${endTag.name}>' : '<${endTag.name}>'}',
      );
    }
    _skipWhitespaceAndComments();
    if (_pos != _length) {
      throw FormatException(
        'unexpected trailing content after </plist> at offset $_pos',
      );
    }
    return value;
  }

  void _skipProlog() {
    while (_pos < _length) {
      _skipWhitespace();
      if (_startsWith('<?')) {
        _skipProcessingInstruction();
      } else if (_startsWith('<!--')) {
        _skipComment();
      } else if (_startsWith('<!DOCTYPE')) {
        _skipDoctype();
      } else {
        break;
      }
    }
  }

  void _skipWhitespace() {
    while (_pos < _length) {
      final c = _source.codeUnitAt(_pos);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        _pos++;
      } else {
        break;
      }
    }
  }

  void _skipWhitespaceAndComments() {
    while (_pos < _length) {
      _skipWhitespace();
      if (_startsWith('<!--')) {
        _skipComment();
      } else if (_startsWith('<?')) {
        _skipProcessingInstruction();
      } else {
        break;
      }
    }
  }

  void _skipProcessingInstruction() {
    final end = _source.indexOf('?>', _pos + 2);
    if (end < 0) {
      throw FormatException('unclosed XML processing instruction at $_pos');
    }
    _pos = end + 2;
  }

  void _skipComment() {
    final end = _source.indexOf('-->', _pos + 4);
    if (end < 0) {
      throw FormatException('unclosed XML comment at $_pos');
    }
    _pos = end + 3;
  }

  void _skipDoctype() {
    final start = _pos;
    _pos += 9; // '<!DOCTYPE'
    var bracketDepth = 0;
    while (_pos < _length) {
      if (_startsWith('<!--')) {
        _skipComment();
        continue;
      }
      final c = _source.codeUnitAt(_pos);
      if (c == 0x22 || c == 0x27) {
        // Quoted string inside DOCTYPE.
        final quote = c;
        _pos++;
        final close = _source.indexOf(String.fromCharCode(quote), _pos);
        if (close < 0) {
          throw FormatException('unclosed quote inside <!DOCTYPE> at $start');
        }
        _pos = close + 1;
      } else if (c == 0x5B) {
        // '['
        bracketDepth++;
        _pos++;
      } else if (c == 0x5D) {
        // ']'
        if (bracketDepth == 0) {
          throw FormatException('unexpected `]` inside <!DOCTYPE> at $_pos');
        }
        bracketDepth--;
        _pos++;
      } else if (c == 0x3E && bracketDepth == 0) {
        // '>'
        _pos++;
        return;
      } else {
        _pos++;
      }
    }
    throw FormatException('unclosed <!DOCTYPE> declaration at $start');
  }

  bool _startsWith(String token) => _source.startsWith(token, _pos);

  bool _peekClosingTag(String tagName) {
    if (!_startsWith('</$tagName')) {
      return false;
    }
    final after = _pos + 2 + tagName.length;
    if (after >= _length) {
      return false;
    }
    final c = _source.codeUnitAt(after);
    return c == 0x3E || c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;
  }

  _XmlTag _readTag() {
    if (_pos >= _length || _source.codeUnitAt(_pos) != 0x3C) {
      throw FormatException('expected `<` at offset $_pos');
    }
    final start = _pos;
    _pos++; // consume '<'
    if (_pos >= _length) {
      throw FormatException('truncated XML tag at offset $start');
    }

    var isClosing = false;
    if (_source.codeUnitAt(_pos) == 0x2F) {
      // '/'
      isClosing = true;
      _pos++;
    }

    final name = _readTagName();
    if (name.isEmpty) {
      throw FormatException('empty XML tag name at offset $start');
    }

    if (isClosing) {
      _skipWhitespace();
      if (_pos >= _length || _source.codeUnitAt(_pos) != 0x3E) {
        throw FormatException('expected `>` to close </$name> at $_pos');
      }
      _pos++;
      return _XmlTag(name: name, isClosing: true, isSelfClosing: false);
    }

    // Parse optional attributes until '>' or '/>'.
    while (_pos < _length) {
      final beforeWs = _pos;
      _skipWhitespace();
      if (_pos >= _length) {
        throw FormatException('unclosed start tag <$name> at offset $start');
      }
      final c = _source.codeUnitAt(_pos);
      if (c == 0x3E) {
        // '>'
        _pos++;
        return _XmlTag(name: name, isClosing: false, isSelfClosing: false);
      }
      if (c == 0x2F) {
        // '/>'
        if (_pos + 1 >= _length || _source.codeUnitAt(_pos + 1) != 0x3E) {
          throw FormatException(
            'expected `/>` in self-closing <$name/> at $_pos',
          );
        }
        _pos += 2;
        return _XmlTag(name: name, isClosing: false, isSelfClosing: true);
      }
      if (_pos == beforeWs) {
        throw FormatException(
          'expected whitespace before attribute in <$name> at $_pos',
        );
      }
      final attrName = _readTagName();
      if (attrName.isEmpty) {
        throw FormatException('invalid attribute name in <$name> at $_pos');
      }
      _skipWhitespace();
      if (_pos >= _length || _source.codeUnitAt(_pos) != 0x3D) {
        // '='
        throw FormatException(
          'expected `=` after attribute `$attrName` in <$name> at $_pos',
        );
      }
      _pos++;
      _skipWhitespace();
      if (_pos >= _length) {
        throw FormatException(
          'missing value for attribute `$attrName` in <$name>',
        );
      }
      final quote = _source.codeUnitAt(_pos);
      if (quote != 0x22 && quote != 0x27) {
        throw FormatException(
          'attribute `$attrName` in <$name> must be quoted at $_pos',
        );
      }
      _pos++;
      final endQuote = _source.indexOf(String.fromCharCode(quote), _pos);
      if (endQuote < 0) {
        throw FormatException(
          'unclosed quote for attribute `$attrName` in <$name>',
        );
      }
      _pos = endQuote + 1;
    }

    throw FormatException('unclosed XML tag <$name> at offset $start');
  }

  String _readTagName() {
    final start = _pos;
    if (_pos < _length && _isNameStartChar(_source.codeUnitAt(_pos))) {
      _pos++;
      while (_pos < _length && _isNameChar(_source.codeUnitAt(_pos))) {
        _pos++;
      }
    }
    return _source.substring(start, _pos);
  }

  static bool _isNameStartChar(int c) =>
      (c >= 0x41 && c <= 0x5A) || // A-Z
      (c >= 0x61 && c <= 0x7A) || // a-z
      c == 0x5F || // _
      c == 0x3A; // :

  static bool _isNameChar(int c) =>
      _isNameStartChar(c) ||
      (c >= 0x30 && c <= 0x39) || // 0-9
      c == 0x2D || // -
      c == 0x2E; // .

  Object? _parseValue({required int depth}) {
    if (depth > _maxNestingDepth) {
      throw const FormatException(
        'XML plist nesting exceeds maximum depth ($_maxNestingDepth)',
      );
    }
    _skipWhitespaceAndComments();
    if (_pos >= _length) {
      throw const FormatException('unexpected end of XML plist');
    }
    final tag = _readTag();
    if (tag.isClosing) {
      throw FormatException(
        'unexpected closing tag </${tag.name}> while expecting plist value',
      );
    }

    switch (tag.name) {
      case 'dict':
        return _parseDict(tag, depth: depth + 1);
      case 'array':
        return _parseArray(tag, depth: depth + 1);
      case 'string':
        return tag.isSelfClosing ? '' : _readLeafText('string');
      case 'integer':
        if (tag.isSelfClosing) {
          throw const FormatException('empty <integer/> element in XML plist');
        }
        return _parseInteger(_readLeafText('integer'));
      case 'real':
        if (tag.isSelfClosing) {
          throw const FormatException('empty <real/> element in XML plist');
        }
        return _parseReal(_readLeafText('real'));
      case 'true':
        if (!tag.isSelfClosing) {
          _expectEmptyElementClose('true');
        }
        return true;
      case 'false':
        if (!tag.isSelfClosing) {
          _expectEmptyElementClose('false');
        }
        return false;
      case 'date':
        if (tag.isSelfClosing) {
          throw const FormatException('empty <date/> element in XML plist');
        }
        return _parseDate(_readLeafText('date'));
      case 'data':
        if (tag.isSelfClosing) {
          return Uint8List(0);
        }
        return _parseData(_readLeafText('data'));
      case 'key':
        throw const FormatException('unexpected <key> element outside <dict>');
      default:
        throw FormatException('unsupported XML plist element <${tag.name}>');
    }
  }

  Map<String, Object?> _parseDict(_XmlTag openTag, {required int depth}) {
    if (openTag.isSelfClosing) {
      return <String, Object?>{};
    }
    final map = <String, Object?>{};
    while (true) {
      _skipWhitespaceAndComments();
      if (_pos >= _length) {
        throw const FormatException('unclosed <dict> element in XML plist');
      }
      final nextTag = _readTag();
      if (nextTag.isClosing) {
        if (nextTag.name != 'dict') {
          throw FormatException(
            'mismatched closing tag </${nextTag.name}> inside <dict>',
          );
        }
        return map;
      }
      if (nextTag.name != 'key') {
        throw FormatException(
          'expected <key> inside <dict>, found <${nextTag.name}>',
        );
      }
      final key = nextTag.isSelfClosing ? '' : _readLeafText('key');
      _skipWhitespaceAndComments();
      if (_pos >= _length || _peekClosingTag('dict')) {
        throw FormatException(
          'missing value for <key>$key</key> inside <dict>',
        );
      }
      final value = _parseValue(depth: depth);
      map[key] = value;
    }
  }

  List<Object?> _parseArray(_XmlTag openTag, {required int depth}) {
    if (openTag.isSelfClosing) {
      return <Object?>[];
    }
    final list = <Object?>[];
    while (true) {
      _skipWhitespaceAndComments();
      if (_pos >= _length) {
        throw const FormatException('unclosed <array> element in XML plist');
      }
      if (_peekClosingTag('array')) {
        _readTag();
        return list;
      }
      list.add(_parseValue(depth: depth));
    }
  }

  void _expectEmptyElementClose(String tagName) {
    _skipWhitespaceAndComments();
    if (_pos >= _length) {
      throw FormatException('unclosed <$tagName> element in XML plist');
    }
    final close = _readTag();
    if (!close.isClosing || close.name != tagName) {
      throw FormatException(
        'expected </$tagName>, found '
        '${close.isClosing ? '</${close.name}>' : '<${close.name}>'}',
      );
    }
  }

  String _readLeafText(String tagName) {
    final buf = StringBuffer();
    while (_pos < _length) {
      final lt = _source.indexOf('<', _pos);
      if (lt < 0) {
        throw FormatException('unclosed <$tagName> element in XML plist');
      }
      if (lt > _pos) {
        buf.write(_decodeXmlEntities(_source.substring(_pos, lt)));
        _pos = lt;
      }
      if (_startsWith('<!--')) {
        _skipComment();
        continue;
      }
      if (_startsWith('<![CDATA[')) {
        final end = _source.indexOf(']]>', _pos + 9);
        if (end < 0) {
          throw FormatException('unclosed CDATA section inside <$tagName>');
        }
        buf.write(_source.substring(_pos + 9, end));
        _pos = end + 3;
        continue;
      }
      if (_startsWith('</')) {
        final close = _readTag();
        if (!close.isClosing || close.name != tagName) {
          throw FormatException(
            'mismatched closing tag </${close.name}> for <$tagName>',
          );
        }
        return buf.toString();
      }
      throw FormatException(
        'unexpected nested element inside <$tagName> at offset $_pos',
      );
    }
    throw FormatException('unclosed <$tagName> element in XML plist');
  }

  static int _parseInteger(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('empty <integer> value in XML plist');
    }
    final negative = trimmed.startsWith('-');
    final body = (negative || trimmed.startsWith('+'))
        ? trimmed.substring(1)
        : trimmed;
    if (body.isEmpty) {
      throw FormatException('invalid <integer> `$trimmed` in XML plist');
    }
    int? parsed;
    if (body.startsWith('0x') || body.startsWith('0X')) {
      final hex = body.substring(2);
      if (hex.isNotEmpty && RegExp(r'^[0-9A-Fa-f]+$').hasMatch(hex)) {
        final magnitude = int.tryParse(hex, radix: 16);
        if (magnitude != null) {
          parsed = negative ? -magnitude : magnitude;
        }
      }
    } else if (RegExp(r'^[0-9]+$').hasMatch(body)) {
      parsed = int.tryParse(trimmed, radix: 10);
    }
    if (parsed == null) {
      throw FormatException('invalid <integer> `$trimmed` in XML plist');
    }
    return parsed;
  }

  static double _parseReal(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('empty <real> value in XML plist');
    }
    switch (trimmed.toLowerCase()) {
      case 'nan':
        return double.nan;
      case 'inf' || '+inf' || 'infinity' || '+infinity':
        return double.infinity;
      case '-inf' || '-infinity':
        return double.negativeInfinity;
      default:
        final parsed = double.tryParse(trimmed);
        if (parsed == null) {
          throw FormatException('invalid <real> `$trimmed` in XML plist');
        }
        return parsed;
    }
  }

  static DateTime _parseDate(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('empty <date> value in XML plist');
    }
    try {
      return DateTime.parse(trimmed).toUtc();
    } on FormatException {
      throw FormatException('invalid ISO-8601 <date> `$trimmed` in XML plist');
    }
  }

  static Uint8List _parseData(String text) {
    final cleaned = text.replaceAll(RegExp(r'\s+'), '');
    if (cleaned.isEmpty) {
      return Uint8List(0);
    }
    try {
      return Uint8List.fromList(base64.decode(base64.normalize(cleaned)));
    } on FormatException {
      throw const FormatException('invalid base64 in <data> element');
    }
  }

  static String _decodeXmlEntities(String input) {
    if (!input.contains('&')) {
      return input;
    }
    final buf = StringBuffer();
    var i = 0;
    while (i < input.length) {
      final amp = input.indexOf('&', i);
      if (amp < 0) {
        buf.write(input.substring(i));
        break;
      }
      buf.write(input.substring(i, amp));
      final semi = input.indexOf(';', amp + 1);
      if (semi < 0) {
        throw const FormatException('unterminated XML entity reference');
      }
      final ref = input.substring(amp + 1, semi);
      if (ref.isEmpty) {
        throw const FormatException('empty XML entity reference `&;`');
      }
      if (ref.startsWith('#')) {
        final int? code;
        if (ref.length > 2 && (ref[1] == 'x' || ref[1] == 'X')) {
          final hex = ref.substring(2);
          code = RegExp(r'^[0-9A-Fa-f]+$').hasMatch(hex)
              ? int.tryParse(hex, radix: 16)
              : null;
        } else {
          final dec = ref.substring(1);
          code = RegExp(r'^[0-9]+$').hasMatch(dec)
              ? int.tryParse(dec, radix: 10)
              : null;
        }
        if (code == null ||
            code < 0 ||
            code > 0x10FFFF ||
            (code >= 0xD800 && code <= 0xDFFF) ||
            code == 0 ||
            (code < 0x20 && code != 0x09 && code != 0x0A && code != 0x0D) ||
            code == 0xFFFE ||
            code == 0xFFFF) {
          throw FormatException('invalid XML character reference `&$ref;`');
        }
        buf.writeCharCode(code);
      } else {
        switch (ref) {
          case 'amp':
            buf.write('&');
          case 'lt':
            buf.write('<');
          case 'gt':
            buf.write('>');
          case 'quot':
            buf.write('"');
          case 'apos':
            buf.write("'");
          default:
            throw FormatException('unknown XML entity reference `&$ref;`');
        }
      }
      i = semi + 1;
    }
    return buf.toString();
  }
}

// ---------------------------------------------------------------------------
// Binary bplist00 Parser
// ---------------------------------------------------------------------------

final class _BinaryPlistParser {
  _BinaryPlistParser(this._bytes, {required this.maxDecodedBytes}) {
    if (maxDecodedBytes < 0) {
      throw ArgumentError.value(
        maxDecodedBytes,
        'maxDecodedBytes',
        'must be non-negative',
      );
    }
  }

  final Uint8List _bytes;
  final int maxDecodedBytes;
  late final int _offsetIntSize;
  late final int _objectRefSize;
  late final int _numObjects;
  late final int _topObject;
  late final int _offsetTableOffset;

  final _visiting = <int>{};
  var _visitedNodes = 0;
  var _decodedBytes = 0;

  void _chargeBytes(int count) {
    if (count < 0 || count > maxDecodedBytes - _decodedBytes) {
      throw const FormatException(
        'binary plist exceeds maximum decoded byte budget',
      );
    }
    _decodedBytes += count;
  }

  Object? parse() {
    if (_bytes.length < 40) {
      throw const FormatException(
        'binary plist is too small (minimum 40 bytes)',
      );
    }
    if (!_startsWithBytes(_bytes, _bplist00Magic)) {
      throw const FormatException('missing `bplist00` binary plist header');
    }

    final trailer = _bytes.length - 32;
    _offsetIntSize = _bytes[trailer + 6];
    _objectRefSize = _bytes[trailer + 7];
    if (_offsetIntSize < 1 || _offsetIntSize > 8) {
      throw FormatException(
        'invalid binary plist offset int size: $_offsetIntSize',
      );
    }
    if (_objectRefSize < 1 || _objectRefSize > 8) {
      throw FormatException(
        'invalid binary plist object ref size: $_objectRefSize',
      );
    }

    _numObjects = _readUintBeChecked(trailer + 8, 8);
    _topObject = _readUintBeChecked(trailer + 16, 8);
    _offsetTableOffset = _readUintBeChecked(trailer + 24, 8);

    if (_numObjects < 1) {
      throw const FormatException('binary plist contains zero objects');
    }
    if (_topObject >= _numObjects) {
      throw FormatException(
        'binary plist topObject ($_topObject) out of range (0..$_numObjects)',
      );
    }
    if (_offsetTableOffset < 8 || _offsetTableOffset > trailer) {
      throw const FormatException(
        'binary plist offset table start out of bounds',
      );
    }
    final availableTableBytes = trailer - _offsetTableOffset;
    if (_numObjects > availableTableBytes ~/ _offsetIntSize) {
      throw const FormatException(
        'binary plist offset table exceeds trailer bounds',
      );
    }

    return _decodeObject(_topObject, depth: 0);
  }

  int _readUintBeChecked(int offset, int byteCount) {
    if (offset < 0 || offset + byteCount > _bytes.length) {
      throw const FormatException('binary plist read out of bounds');
    }
    if (byteCount == 8 && (_bytes[offset] & 0x80) != 0) {
      throw const FormatException(
        'binary plist unsigned 64-bit value exceeds signed int range',
      );
    }
    var value = 0;
    for (var i = 0; i < byteCount; i++) {
      value = (value << 8) | _bytes[offset + i];
    }
    return value;
  }

  int _objectOffset(int objRef) {
    if (objRef < 0 || objRef >= _numObjects) {
      throw FormatException(
        'binary plist object ref $objRef out of range (0..$_numObjects)',
      );
    }
    final tablePos = _offsetTableOffset + objRef * _offsetIntSize;
    final offset = _readUintBeChecked(tablePos, _offsetIntSize);
    if (offset < 8 || offset >= _offsetTableOffset) {
      throw FormatException(
        'binary plist object #$objRef offset ($offset) out of bounds',
      );
    }
    return offset;
  }

  (int count, int nextPos) _readLength(int pos, int lowNibble) {
    if (lowNibble != 0x0f) {
      return (lowNibble, pos);
    }
    var cursor = pos;
    if (cursor >= _offsetTableOffset) {
      throw const FormatException(
        'truncated binary plist extended length marker',
      );
    }
    final marker = _bytes[cursor++];
    if ((marker >> 4) != 0x1) {
      throw FormatException(
        'expected integer marker for extended length, got '
        '0x${marker.toRadixString(16)}',
      );
    }
    final exp = marker & 0x0f;
    if (exp > 4) {
      throw FormatException(
        'unsupported binary plist extended length width 2^$exp',
      );
    }
    final byteCount = 1 << exp;
    if (cursor + byteCount > _offsetTableOffset) {
      throw const FormatException('truncated binary plist extended length');
    }
    final int length;
    if (byteCount == 16) {
      // Only non-negative values fitting in signed 64-bit are valid lengths.
      for (var i = 0; i < 8; i++) {
        if (_bytes[cursor + i] != 0) {
          throw const FormatException('binary plist extended length overflow');
        }
      }
      length = _readUintBeChecked(cursor + 8, 8);
    } else {
      length = _readUintBeChecked(cursor, byteCount);
    }
    if (length < 0) {
      throw const FormatException('negative binary plist extended length');
    }
    return (length, cursor + byteCount);
  }

  Object? _decodeObject(int objRef, {required int depth}) {
    if (depth > _maxNestingDepth) {
      throw const FormatException(
        'binary plist nesting exceeds maximum depth ($_maxNestingDepth)',
      );
    }
    if (++_visitedNodes > _maxBinaryObjectVisits) {
      throw const FormatException(
        'binary plist object graph exceeds maximum node evaluation budget',
      );
    }
    if (!_visiting.add(objRef)) {
      throw FormatException(
        'cyclic object reference detected in binary plist at object #$objRef',
      );
    }
    try {
      final offset = _objectOffset(objRef);
      final marker = _bytes[offset];
      final high = (marker >> 4) & 0x0f;
      final low = marker & 0x0f;
      final pos = offset + 1;

      switch (high) {
        case 0x0:
          return switch (low) {
            0x0 => null,
            0x8 => false,
            0x9 => true,
            _ => throw FormatException(
              'unsupported binary plist singleton marker '
              '0x${marker.toRadixString(16)}',
            ),
          };

        case 0x1:
          return _decodeInt(pos, low);

        case 0x2:
          return _decodeReal(pos, low);

        case 0x3:
          return _decodeDate(pos, low);

        case 0x4:
          final (len, start) = _readLength(pos, low);
          if (len > _offsetTableOffset - start) {
            throw const FormatException('binary plist data exceeds bounds');
          }
          _chargeBytes(len);
          return Uint8List.fromList(
            Uint8List.sublistView(_bytes, start, start + len),
          );

        case 0x5:
          final (len, start) = _readLength(pos, low);
          if (len > _offsetTableOffset - start) {
            throw const FormatException(
              'binary plist ASCII string exceeds bounds',
            );
          }
          _chargeBytes(len);
          try {
            return ascii.decode(
              Uint8List.sublistView(_bytes, start, start + len),
            );
          } on FormatException {
            throw const FormatException(
              'binary plist ASCII string contains non-ASCII byte',
            );
          }

        case 0x6:
          final (charCount, start) = _readLength(pos, low);
          if (charCount > (_offsetTableOffset - start) ~/ 2) {
            throw const FormatException(
              'binary plist UTF-16BE string exceeds bounds',
            );
          }
          _chargeBytes(charCount * 2);
          final units = Uint16List(charCount);
          for (var i = 0; i < charCount; i++) {
            final idx = start + i * 2;
            units[i] = (_bytes[idx] << 8) | _bytes[idx + 1];
          }
          return String.fromCharCodes(units);

        case 0xA:
          final (count, start) = _readLength(pos, low);
          if (count > (_offsetTableOffset - start) ~/ _objectRefSize) {
            throw const FormatException('binary plist array exceeds bounds');
          }
          _chargeBytes(count * 8);
          final items = <Object?>[];
          for (var i = 0; i < count; i++) {
            final childRef = _readUintBeChecked(
              start + i * _objectRefSize,
              _objectRefSize,
            );
            items.add(_decodeObject(childRef, depth: depth + 1));
          }
          return items;

        case 0xD:
          final (count, start) = _readLength(pos, low);
          final pairWidth = _objectRefSize * 2;
          if (count > (_offsetTableOffset - start) ~/ pairWidth) {
            throw const FormatException('binary plist dict exceeds bounds');
          }
          _chargeBytes(count * 16);
          final valuesStart = start + count * _objectRefSize;
          final map = <String, Object?>{};
          for (var i = 0; i < count; i++) {
            final keyRef = _readUintBeChecked(
              start + i * _objectRefSize,
              _objectRefSize,
            );
            final valRef = _readUintBeChecked(
              valuesStart + i * _objectRefSize,
              _objectRefSize,
            );
            final key = _decodeObject(keyRef, depth: depth + 1);
            if (key is! String) {
              throw FormatException(
                'binary plist dict key must be a String, got '
                '${key.runtimeType}',
              );
            }
            map[key] = _decodeObject(valRef, depth: depth + 1);
          }
          return map;

        default:
          throw FormatException(
            'unsupported binary plist object marker '
            '0x${marker.toRadixString(16)}',
          );
      }
    } finally {
      _visiting.remove(objRef);
    }
  }

  int _decodeInt(int pos, int exp) {
    if (exp > 4) {
      throw FormatException('unsupported binary plist int width 2^$exp');
    }
    final byteCount = 1 << exp;
    if (pos + byteCount > _offsetTableOffset) {
      throw const FormatException('binary plist integer exceeds bounds');
    }
    // Per Apple's CFBinaryPList format, 1-, 2-, and 4-byte integers are
    // unsigned, while 8-byte (and 16-byte) integers are signed two's
    // complement.
    if (byteCount == 8) {
      return ByteData.sublistView(_bytes, pos, pos + 8).getInt64(0);
    }
    if (byteCount == 16) {
      final signByte = _bytes[pos];
      if (signByte != 0x00 && signByte != 0xFF) {
        throw const FormatException(
          '128-bit binary plist integer exceeds 64-bit signed range',
        );
      }
      for (var i = 1; i < 8; i++) {
        if (_bytes[pos + i] != signByte) {
          throw const FormatException(
            '128-bit binary plist integer exceeds 64-bit signed range',
          );
        }
      }
      final low = ByteData.sublistView(_bytes, pos + 8, pos + 16).getInt64(0);
      if ((signByte == 0x00 && low < 0) || (signByte == 0xFF && low >= 0)) {
        throw const FormatException(
          '128-bit binary plist integer exceeds 64-bit signed range',
        );
      }
      return low;
    }
    var value = 0;
    for (var i = 0; i < byteCount; i++) {
      value = (value << 8) | _bytes[pos + i];
    }
    return value;
  }

  double _decodeReal(int pos, int low) {
    if (low == 2) {
      if (pos + 4 > _offsetTableOffset) {
        throw const FormatException('binary plist float32 exceeds bounds');
      }
      return ByteData.sublistView(_bytes, pos, pos + 4).getFloat32(0);
    }
    if (low == 3) {
      if (pos + 8 > _offsetTableOffset) {
        throw const FormatException('binary plist float64 exceeds bounds');
      }
      return ByteData.sublistView(_bytes, pos, pos + 8).getFloat64(0);
    }
    throw FormatException('unsupported binary plist real width 2^$low');
  }

  DateTime _decodeDate(int pos, int low) {
    if (low != 3) {
      throw FormatException('unsupported binary plist date width 2^$low');
    }
    if (pos + 8 > _offsetTableOffset) {
      throw const FormatException('binary plist date exceeds bounds');
    }
    final seconds = ByteData.sublistView(_bytes, pos, pos + 8).getFloat64(0);
    if (seconds.isNaN ||
        seconds.isInfinite ||
        seconds.abs() > _maxDateSecondsFromAppleEpoch) {
      throw FormatException('binary plist date out of range: $seconds');
    }
    final deltaMicros = (seconds * Duration.microsecondsPerSecond).round();
    return DateTime.fromMicrosecondsSinceEpoch(
      _appleEpochMicros + deltaMicros,
      isUtc: true,
    );
  }
}
