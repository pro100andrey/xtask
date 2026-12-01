/// Environment lookups matching host rules: exact on POSIX, case-insensitive
/// on Windows.
library;

/// Returns [name]'s value from [environment], matching without case when
/// [windows] is true.
String? envValue(
  Map<String, String> environment,
  String name, {
  required bool windows,
}) {
  if (environment[name] case final exact?) {
    return exact;
  }
  if (!windows) {
    return null;
  }
  final target = name.toUpperCase();
  for (final MapEntry(:key, :value) in environment.entries) {
    if (key.toUpperCase() == target) {
      return value;
    }
  }
  return null;
}
