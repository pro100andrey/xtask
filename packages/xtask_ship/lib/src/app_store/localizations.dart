/// The localized texts of a TestFlight build or an App Store version.
library;

import 'package:xtask/xtask.dart';

import '../apple/asc_auth.dart';
import '../common/paths.dart';
import '../common/release_notes.dart';
import 'json.dart';

/// The notes to publish for [version]: [loaded] if the caller has read them
/// already, else what [source] holds, or `null` with neither. Either is refused
/// over App Store Connect's limit, naming [storeName].
Future<LocalizedNotes?> storeNotes(
  VerbContext context,
  ReleaseNotesSource? source, {
  required String version,
  required String storeName,
  LocalizedNotes? loaded,
}) async {
  if (loaded != null) {
    assertValidReleaseNotes(
      loaded,
      maxChars: appStoreReleaseNotesMaxChars,
      storeName: storeName,
    );
    return loaded;
  }
  if (source == null) {
    return null;
  }
  return loadStoreReleaseNotes(
    context,
    source,
    version: version,
    maxChars: appStoreReleaseNotesMaxChars,
    storeName: storeName,
  );
}

/// Writes [notes] as the `whatsNew` of the [type] localizations of one
/// resource, the [parentType] [parentId], which a new localization names as
/// [relationship]. A locale that has a localization is updated, any other gets
/// one, in the order of the locale codes.
Future<void> upsertLocalizations(
  VerbContext context,
  AscApiClient api, {
  required String type,
  required String parentType,
  required String parentId,
  required String relationship,
  required String idLabel,
  required LocalizedNotes notes,
}) async {
  final existingItems = await api.getPaginated(
    context,
    '/$parentType/$parentId/$type',
    query: const {'limit': '200'},
  );
  final existingByLocale = _mapLocalizationsByLocale(existingItems);
  final locales = notes.byLocale.keys.toList()..sort();

  for (final locale in locales) {
    final whatsNew = notes.byLocale[locale]!;
    final existingId = existingByLocale[locale];
    if (existingId != null) {
      final safeLocId = validateResourceId(existingId, idLabel);
      await api.patchJson(context, '/$type/$safeLocId', {
        'data': {
          'type': type,
          'id': safeLocId,
          'attributes': {'whatsNew': whatsNew},
        },
      });
    } else {
      await api.postJson(context, '/$type', {
        'data': {
          'type': type,
          'attributes': {'locale': locale, 'whatsNew': whatsNew},
          'relationships': {
            relationship: {
              'data': {'type': parentType, 'id': parentId},
            },
          },
        },
      });
    }
  }
}

/// The resource ids of the localizations [items], by locale.
Map<String, String> _mapLocalizationsByLocale(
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
