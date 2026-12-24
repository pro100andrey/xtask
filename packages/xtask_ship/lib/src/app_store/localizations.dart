/// The localized texts of a TestFlight build or an App Store version.
library;

import 'json.dart';

/// The resource ids of the localizations [items], by locale.
Map<String, String> mapLocalizationsByLocale(
  List<Map<String, Object?>> items,
) {
  final result = <String, String>{};
  for (final item in items) {
    final id = optionalString(item['id']);
    final attrs = optionalMap(item['attributes']);
    final locale = optionalString(attrs?['locale']);
    if (id != null && locale != null) {
      result[locale] = id;
    }
  }
  return result;
}
