/// Localized release notes loading from `CHANGELOG.md`, Fastlane-compatible
/// directories, or inline maps, with store character-limit validation.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';
import 'package:xtask_kit/xtask_kit.dart' show changelogEntry;

import 'common/errors.dart';
import 'common/paths.dart';
import 'version.dart';

/// Maximum release-notes length per locale on Google Play.
const googlePlayReleaseNotesMaxChars = 500;

/// Maximum "What's New" length per locale on App Store Connect.
const appStoreReleaseNotesMaxChars = 4000;

/// Maximum release-notes length per locale on Microsoft Store.
const microsoftStoreReleaseNotesMaxChars = 1500;

/// Release notes keyed by BCP-47 / store locale code (for example `en-US`).
final class LocalizedNotes {
  /// Creates an immutable [LocalizedNotes] map.
  LocalizedNotes(Map<String, String> byLocale)
    : byLocale = Map.unmodifiable(byLocale);

  /// Release notes text indexed by locale code.
  final Map<String, String> byLocale;

  /// Whether no locales are present.
  bool get isEmpty => byLocale.isEmpty;

  /// Whether at least one locale is present.
  bool get isNotEmpty => byLocale.isNotEmpty;

  /// Locale codes present in [byLocale].
  Iterable<String> get locales => byLocale.keys;

  /// Returns the notes for [locale], or `null` if absent.
  String? operator [](String locale) => byLocale[locale];

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    if (other is! LocalizedNotes || other.byLocale.length != byLocale.length) {
      return false;
    }
    for (final MapEntry(:key, :value) in byLocale.entries) {
      if (other.byLocale[key] != value) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAllUnordered([
    for (final MapEntry(:key, :value) in byLocale.entries)
      Object.hash(key, value),
  ]);

  @override
  String toString() => 'LocalizedNotes(${byLocale.keys.join(', ')})';
}

/// Source of localized release notes for a store submission.
sealed class ReleaseNotesSource {
  const ReleaseNotesSource();
}

/// Extracts a single locale's notes from a `CHANGELOG.md` heading matching the
/// release version using `xtask_kit`'s [changelogEntry].
final class ChangelogReleaseNotes extends ReleaseNotesSource {
  /// Reads [path] (relative to [VerbContext.root]) and assigns the extracted
  /// section to [locale].
  const ChangelogReleaseNotes({
    this.path = 'CHANGELOG.md',
    this.locale = 'en-US',
  });

  /// Repository-relative changelog file path.
  final String path;

  /// Locale assigned to the extracted changelog section.
  final String locale;
}

/// Reads localized release notes from [directory] (relative to
/// [VerbContext.root]), supporting both flat files (`<dir>/<locale>.txt`) and
/// Fastlane metadata layout (`<dir>/<locale>/<fileName>`).
final class DirectoryReleaseNotes extends ReleaseNotesSource {
  /// Creates a [DirectoryReleaseNotes] source over [directory].
  const DirectoryReleaseNotes(
    this.directory, {
    this.fileName = 'release_notes.txt',
  });

  /// Repository-relative directory containing localized note files.
  final String directory;

  /// File name looked up inside each `<dir>/<locale>/` subdirectory.
  final String fileName;
}

/// Provides localized release notes directly in code or tests.
final class InlineReleaseNotes extends ReleaseNotesSource {
  /// Creates an [InlineReleaseNotes] source with [notes].
  const InlineReleaseNotes(this.notes);

  /// Release notes map keyed by locale.
  final Map<String, String> notes;
}

/// Loads localized release notes from [source] for [version].
///
/// Throws a [ShipException] with [ExitCode.invalidFile] when the source path
/// leaves the repository root, does not exist, contains duplicate locale
/// entries, or has no matching section for [version].
Future<LocalizedNotes> loadReleaseNotes(
  VerbContext context,
  ReleaseNotesSource source, {
  required String version,
}) async => switch (source) {
  ChangelogReleaseNotes(:final path, :final locale) => _loadChangelogNotes(
    context,
    path: path,
    locale: locale,
    version: version,
  ),
  DirectoryReleaseNotes(:final directory, :final fileName) =>
    _loadDirectoryNotes(
      context,
      directory: directory,
      fileName: fileName,
    ),
  InlineReleaseNotes(:final notes) => LocalizedNotes({
    for (final MapEntry(:key, :value) in notes.entries) key: value.trim(),
  }),
};

/// The notes of [source] for one store: loaded, and refused when a locale is
/// over [maxChars], naming [storeName].
///
/// With [versionFromPubspec], a [version] that is missing or blank is read from
/// the repository's `pubspec.yaml`, which only [ChangelogReleaseNotes] needs.
Future<LocalizedNotes> loadStoreReleaseNotes(
  VerbContext context,
  ReleaseNotesSource source, {
  required String version,
  required int maxChars,
  required String storeName,
  bool versionFromPubspec = false,
}) async {
  var effectiveVersion = version;
  if (versionFromPubspec) {
    effectiveVersion = version.trim();
    if (effectiveVersion.isEmpty && source is ChangelogReleaseNotes) {
      effectiveVersion = _pubspecVersionName(context);
    }
  }
  final notes = await loadReleaseNotes(
    context,
    source,
    version: effectiveVersion,
  );
  assertValidReleaseNotes(notes, maxChars: maxChars, storeName: storeName);
  return notes;
}

String _pubspecVersionName(VerbContext context) {
  try {
    return AppVersion.fromPubspec(context).versionName;
  } on ShipException catch (error) {
    throw ShipException(
      'ChangelogReleaseNotes requires `version` (or a valid `pubspec.yaml` '
      'in the repository root): ${error.message}',
      exitCode: ExitCode.invalidFile,
      cause: error,
    );
  }
}

/// Validates [notes] against a store's per-locale character limit [maxChars].
///
/// Returns a list of human-readable issues (empty when all locales are valid).
/// When [storeName] is provided, each issue is prefixed with the store name.
List<String> validateReleaseNotes(
  LocalizedNotes notes, {
  required int maxChars,
  String? storeName,
  bool requireNonEmpty = true,
}) {
  if (maxChars < 1) {
    throw ArgumentError.value(maxChars, 'maxChars', 'must be >= 1');
  }
  final prefix = storeName == null || storeName.trim().isEmpty
      ? ''
      : '$storeName: ';
  final issues = <String>[];
  if (notes.isEmpty) {
    if (requireNonEmpty) {
      issues.add('${prefix}no release notes provided');
    }
    return issues;
  }
  for (final MapEntry(key: locale, value: text) in notes.byLocale.entries) {
    if (locale.trim().isEmpty) {
      issues.add('${prefix}release notes contain an empty locale key');
      continue;
    }
    if (requireNonEmpty && text.trim().isEmpty) {
      issues.add('${prefix}release notes for `$locale` are empty');
    }
    if (text.length > maxChars) {
      issues.add(
        '${prefix}release notes for `$locale` exceed $maxChars characters '
        '(${text.length} > $maxChars)',
      );
    }
  }
  return issues;
}

/// Validates [notes] with [validateReleaseNotes] and throws a [ShipException]
/// (`ExitCode.invalidFile`) if any issue is found.
void assertValidReleaseNotes(
  LocalizedNotes notes, {
  required int maxChars,
  String? storeName,
  bool requireNonEmpty = true,
}) {
  final issues = validateReleaseNotes(
    notes,
    maxChars: maxChars,
    storeName: storeName,
    requireNonEmpty: requireNonEmpty,
  );
  if (issues.isNotEmpty) {
    throw ShipException(issues.join('\n'), exitCode: ExitCode.invalidFile);
  }
}

LocalizedNotes _loadChangelogNotes(
  VerbContext context, {
  required String path,
  required String locale,
  required String version,
}) {
  final trimmedLocale = locale.trim();
  if (trimmedLocale.isEmpty) {
    throw const ShipException(
      'release notes locale must not be empty',
      exitCode: ExitCode.invalidFile,
    );
  }
  final trimmedVersion = version.trim();
  if (trimmedVersion.isEmpty) {
    throw const ShipException(
      'version must not be empty when loading changelog release notes',
      exitCode: ExitCode.invalidFile,
    );
  }
  final File file;
  try {
    file = context.file(path);
  } on Object catch (error) {
    throw ShipException(
      'invalid changelog path `$path`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (!file.existsSync()) {
    throw ShipException(
      'changelog file `$path` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  final String text;
  try {
    text = file.readAsStringSync();
  } on FileSystemException catch (error) {
    throw ShipException(
      'cannot read changelog `$path`: '
      '${error.osError?.message ?? error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }
  var entry = changelogEntry(text, trimmedVersion);
  if (entry == null && trimmedVersion.contains('+')) {
    entry = changelogEntry(text, trimmedVersion.split('+').first);
  }
  if (entry == null) {
    throw ShipException(
      '`$path` has no heading for version `$trimmedVersion`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return LocalizedNotes({trimmedLocale: entry});
}

LocalizedNotes _loadDirectoryNotes(
  VerbContext context, {
  required String directory,
  required String fileName,
}) {
  validateFlatFileName(fileName, 'fileName');
  final Directory dir;
  try {
    dir = context.directory(directory);
  } on Object catch (error) {
    throw ShipException(
      'invalid release notes directory `$directory`: $error',
      exitCode: ExitCode.invalidFile,
    );
  }
  if (!dir.existsSync()) {
    throw ShipException(
      'release notes directory `$directory` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }

  final List<FileSystemEntity> entities;
  try {
    entities = dir.listSync(followLinks: false)
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
  } on FileSystemException catch (error) {
    throw ShipException(
      'cannot list release notes directory `$directory`: '
      '${error.osError?.message ?? error.message}',
      exitCode: ExitCode.invalidFile,
    );
  }

  final notes = <String, String>{};
  void record(String locale, File sourceFile) {
    if (notes.containsKey(locale)) {
      throw ShipException(
        'duplicate release notes for locale `$locale` in `$directory`',
        exitCode: ExitCode.invalidFile,
      );
    }
    try {
      final raw = sourceFile.readAsStringSync();
      final stripped = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
      notes[locale] = stripped.trim();
    } on FileSystemException catch (error) {
      throw ShipException(
        'cannot read release notes file `${sourceFile.path}`: '
        '${error.osError?.message ?? error.message}',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  for (final entity in entities) {
    final base = p.basename(entity.path);
    if (base.startsWith('.')) {
      continue;
    }
    if (entity is Link) {
      throw ShipException(
        'refusing symbolic link `$base` in release notes directory '
        '`$directory`',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (entity is File && base.endsWith('.txt')) {
      final locale = base.substring(0, base.length - '.txt'.length);
      if (locale.isNotEmpty) {
        record(locale, entity);
      }
    } else if (entity is Directory) {
      final nestedPath = p.join(entity.path, fileName);
      if (FileSystemEntity.isLinkSync(nestedPath)) {
        throw ShipException(
          'refusing symbolic link release notes file `$nestedPath`',
          exitCode: ExitCode.invalidFile,
        );
      }
      final nested = File(nestedPath);
      if (nested.existsSync()) {
        record(base, nested);
      }
    }
  }

  if (notes.isEmpty) {
    throw ShipException(
      'no release notes found in `$directory` (expected `<locale>.txt` or '
      '`<locale>/$fileName`)',
      exitCode: ExitCode.invalidFile,
    );
  }
  return LocalizedNotes(notes);
}
