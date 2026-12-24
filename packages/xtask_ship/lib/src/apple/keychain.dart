/// The macOS keychain.
library;

import 'dart:convert';

const securityImportTrustedTools = <String>[
  '-T',
  '/usr/bin/codesign',
  '-T',
  '/usr/bin/security',
  '-T',
  '/usr/bin/productsign',
  '-T',
  '/usr/bin/productbuild',
  '-T',
  '/usr/bin/pkgbuild',
];

/// Parses the output of `security list-keychains -d user` into a list of
/// unquoted keychain file paths.
List<String> parseKeychainSearchList(String output) {
  final result = <String>[];
  final seen = <String>{};
  for (final rawLine in LineSplitter.split(output)) {
    var line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    if (line.length >= 2 && line.startsWith('"') && line.endsWith('"')) {
      line = line.substring(1, line.length - 1);
    }
    if (line.isNotEmpty && seen.add(line)) {
      result.add(line);
    }
  }
  return result;
}
