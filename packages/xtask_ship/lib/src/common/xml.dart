/// Text put into XML documents.
library;

import 'package:xtask/xtask.dart';

import 'errors.dart';

/// Validates that [input] contains only legal XML 1.0 characters and escapes
/// `&`, `<`, `>`, `"`, and `'`.
///
/// Rejects illegal XML 1.0 control characters (`< 0x20` other than `\t`, `\n`,
/// `\r`), lone UTF-16 surrogates, and non-characters `U+FFFE`/`U+FFFF` with a
/// [ShipException] carrying [ExitCode.invalidFile].
String escapeXmlStrict(String input, {required String fieldName}) {
  final out = StringBuffer();
  for (final rune in input.runes) {
    final valid =
        rune == 0x09 ||
        rune == 0x0A ||
        rune == 0x0D ||
        (rune >= 0x20 && rune <= 0xD7FF) ||
        (rune >= 0xE000 && rune <= 0xFFFD) ||
        (rune >= 0x10000 && rune <= 0x10FFFF);
    if (!valid) {
      final code = rune.toRadixString(16).toUpperCase().padLeft(4, '0');
      throw ShipException(
        'invalid XML 1.0 character U+$code in `$fieldName`',
        exitCode: ExitCode.invalidFile,
      );
    }
    switch (rune) {
      case 0x26: // &
        out.write('&amp;');
      case 0x3C: // <
        out.write('&lt;');
      case 0x3E: // >
        out.write('&gt;');
      case 0x22: // "
        out.write('&quot;');
      case 0x27: // '
        out.write('&apos;');
      default:
        out.writeCharCode(rune);
    }
  }
  return out.toString();
}
