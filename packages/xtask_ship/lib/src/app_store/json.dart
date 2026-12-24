/// Reading the JSON:API payloads of App Store Connect.
library;

import '../common/errors.dart';

/// The objects of the `data` list in [response]; anything else is dropped.
List<Map<String, Object?>> dataList(Map<String, Object?> response) {
  final raw = response['data'];
  if (raw is! List<Object?>) {
    return const [];
  }
  return [
    for (final item in raw)
      if (item is Map<String, Object?>) item,
  ];
}

/// [value] if it is a JSON object, else `null`.
Map<String, Object?>? optionalMap(Object? value) =>
    value is Map<String, Object?> ? value : null;

/// [value] trimmed, or `null` if it is no string or a blank one.
String? optionalString(Object? value) {
  if (value is! String) {
    return null;
  }
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// The string [key] of [map], refusing the resource [contextLabel] without it.
String requireStringField(
  Map<String, Object?> map,
  String key,
  String contextLabel,
) {
  final value = optionalString(map[key]);
  if (value == null) {
    throw ShipException(
      'App Store Connect $contextLabel missing required `$key`',
    );
  }
  return value;
}
