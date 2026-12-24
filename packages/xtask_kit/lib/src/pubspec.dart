/// Reading a `pubspec.yaml`, once for every verb that asks one something.
library;

import 'package:yaml/yaml.dart';

import 'paths.dart';

/// [text], a `pubspec.yaml`, as the map pub reads it.
///
/// One reading for the package, so that what counts as a pubspec — YAML, and
/// a map at the top — is decided in one place rather than in each verb that
/// asks it a question, where one would drift from the other. Throws a
/// [FormatException] where [text] is not YAML or not a map.
Map<Object?, Object?> readPubspec(String text) =>
    switch (loadYaml(stripBom(text))) {
      final Map<Object?, Object?> document => document,
      _ => throw const FormatException('a pubspec is a map'),
    };

/// What a package name is made of.
final packageNamePattern = RegExp(r'^[a-z_][a-z0-9_]*$');

/// Why [version], a manifest's `version:`, is refused for whitespace around
/// it, or null where it has none.
///
/// Pub parses a version as written and takes no space, tab or newline around
/// it, so no verb reads one by trimming it: that would bump, tag or publish
/// from a manifest pub will not load.
String? paddedVersionRefusal(String version) => version == version.trim()
    ? null
    : '`version:` `$version` must not have surrounding whitespace';

/// A package's `pubspec.yaml`, parsed once for whoever asks it for its name,
/// version or registry.
///
/// A field is given as YAML read it: what each verb accepts there, and what
/// it says otherwise, is the verb's own.
final class PackageManifest {
  /// Reads [text]; throws a [FormatException] as [readPubspec] does.
  PackageManifest.read(String text) : fields = readPubspec(text);

  /// Every top-level field.
  final Map<Object?, Object?> fields;

  Object? get name => fields['name'];

  Object? get version => fields['version'];

  Object? get publishTo => fields['publish_to'];

  /// Whether pub is told never to publish the package.
  bool get isPrivate => publishTo == 'none';

  /// The value of [key], or null where there is none. Throws a
  /// [FormatException] where it is something other than a string.
  String? string(String key) => switch (fields[key]) {
    null => null,
    final String value => value,
    _ => throw FormatException('`$key:` is not a string'),
  };
}

/// The value of the top-level [key] in [text], a `pubspec.yaml`, or null
/// where it has none.
///
/// **Parsed as YAML, the way pub reads it**, so a value quoted, folded or
/// written in flow style means here what it means to pub. Throws a
/// [FormatException] where [text] is not YAML or not a map, and where the
/// value is something other than a string — `version: 1.0` is a number, and
/// pub refuses it; reading it back as text would let a publish start on a
/// manifest pub will not take.
String? manifestField(String text, String key) =>
    PackageManifest.read(text).string(key);
