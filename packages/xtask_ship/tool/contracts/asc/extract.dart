// Extracts the part of Apple's App Store Connect OpenAPI specification that
// xtask_ship uses into a small committed fixture.
//
//   dart run tool/contracts/asc/extract.dart <openapi.oas.json> [out.json]
//
// Source: https://developer.apple.com/sample-code/app-store-connect/
//   app-store-connect-openapi-specification.zip  (unzip -> openapi.oas.json)
//
// The full specification is 7.8 MB and is not committed. The fixture keeps,
// for every operation the package calls: path parameters, query parameters
// with their allowed enum values, the request schema and the response schema
// per status code, and every schema those reach (attribute names, types,
// enums, relationship names). `fields[...]` parameters keep their names but
// not their enum values; the package sends none. In `included` arrays only the
// resource types in [_includedResources] keep their schema; the others keep
// only their type name.
//
// Add an operation to [_operations] when the package starts calling it; the
// contract tests then check it too.
// Walking untyped JSON: a cast that fails is the loud error wanted here.
// ignore_for_file: cast_nullable_to_non_nullable

import 'dart:convert';
import 'dart:io';

/// `METHOD /path` templates, as the specification spells them.
const _operations = <String>[
  // apple_store.dart
  'GET /v1/apps',
  'GET /v1/builds',
  'GET /v1/builds/{id}',
  'PATCH /v1/builds/{id}',
  'GET /v1/builds/{id}/buildBetaDetail',
  'GET /v1/builds/{id}/betaBuildLocalizations',
  'POST /v1/betaBuildLocalizations',
  'PATCH /v1/betaBuildLocalizations/{id}',
  'POST /v1/builds/{id}/relationships/betaGroups',
  'GET /v1/builds/{id}/betaAppReviewSubmission',
  'POST /v1/betaAppReviewSubmissions',
  'GET /v1/betaGroups',
  'GET /v1/apps/{id}/appStoreVersions',
  'POST /v1/appStoreVersions',
  'GET /v1/appStoreVersions/{id}',
  'GET /v1/appStoreVersions/{id}/relationships/build',
  'PATCH /v1/appStoreVersions/{id}',
  'PATCH /v1/appStoreVersions/{id}/relationships/build',
  'GET /v1/appStoreVersions/{id}/appStoreVersionPhasedRelease',
  'POST /v1/appStoreVersionPhasedReleases',
  'GET /v1/appStoreVersions/{id}/appStoreVersionLocalizations',
  'POST /v1/appStoreVersionLocalizations',
  'PATCH /v1/appStoreVersionLocalizations/{id}',
  'GET /v1/apps/{id}/reviewSubmissions',
  'POST /v1/reviewSubmissions',
  'PATCH /v1/reviewSubmissions/{id}',
  'GET /v1/reviewSubmissions/{id}/items',
  'POST /v1/reviewSubmissionItems',
  // apple_provisioning.dart, certs_verbs.dart
  'GET /v1/certificates',
  'POST /v1/certificates',
  'DELETE /v1/certificates/{id}',
  'GET /v1/bundleIds',
  'GET /v1/devices',
  'POST /v1/devices',
  'GET /v1/profiles',
  'POST /v1/profiles',
  'DELETE /v1/profiles/{id}',
];

/// Resource schemas kept inside `included` arrays.
const _includedResources = <String>{
  'AppStoreVersion',
  'Build',
  'PrereleaseVersion',
  'BetaGroup',
  'BundleId',
  'Certificate',
  'Device',
};

/// Schemas always kept, for the error responses fakes return.
const _extraSchemas = <String>['ErrorResponse'];

Never _die(String message) {
  stderr.writeln(message);
  exit(1);
}

void main(List<String> args) {
  if (args.isEmpty) {
    _die(
      'usage: dart run tool/contracts/asc/extract.dart <openapi.json> '
      '[out.json]',
    );
  }
  final specFile = File(args[0]);
  final outPath = args.length > 1
      ? args[1]
      : 'test/fixtures/contracts/asc/asc_contract.json';
  final spec = jsonDecode(specFile.readAsStringSync()) as Map<String, Object?>;
  final info = spec['info'] as Map<String, Object?>;
  final paths = spec['paths'] as Map<String, Object?>;
  final components =
      (spec['components'] as Map<String, Object?>)['schemas']
          as Map<String, Object?>;

  final wanted = <String>{};
  final operations = <String, Object?>{};

  for (final key in _operations) {
    final space = key.indexOf(' ');
    final method = key.substring(0, space).toLowerCase();
    final path = key.substring(space + 1);
    final item = paths[path] as Map<String, Object?>?;
    final op = item?[method] as Map<String, Object?>?;
    if (item == null || op == null) {
      _die('operation `$key` is not in the specification');
    }
    final params = <Map<String, Object?>>[
      ...?(item['parameters'] as List<Object?>?)?.cast<Map<String, Object?>>(),
      ...?(op['parameters'] as List<Object?>?)?.cast<Map<String, Object?>>(),
    ];
    final query = <String, Object?>{};
    final pathParams = <String>[];
    for (final p in params) {
      final name = p['name'] as String;
      if (p['in'] == 'path') {
        pathParams.add(name);
        continue;
      }
      if (p['in'] != 'query') {
        _die('`$key`: unhandled parameter location ${p['in']}');
      }
      final schema = p['schema'] as Map<String, Object?>;
      final isArray = schema['type'] == 'array';
      final item0 = isArray ? schema['items'] as Map<String, Object?> : schema;
      final entry = <String, Object?>{
        'type': item0['type'],
        if (isArray) 'array': true,
        if (item0['maximum'] != null) 'maximum': item0['maximum'],
        if (item0['enum'] != null && !name.startsWith('fields['))
          'enum': item0['enum'],
        if (p['required'] == true) 'required': true,
      };
      query[name] = entry;
    }
    final body = op['requestBody'] as Map<String, Object?>?;
    String? requestSchema;
    if (body != null) {
      final content = body['content'] as Map<String, Object?>;
      if (content.keys.toSet().difference({'application/json'}).isNotEmpty) {
        _die('`$key`: unhandled request media types ${content.keys}');
      }
      requestSchema = _refName(
        (content['application/json'] as Map<String, Object?>)['schema'],
      );
      wanted.add(requestSchema);
    }
    final responses = <String, Object?>{};
    for (final entry in (op['responses'] as Map<String, Object?>).entries) {
      final r = entry.value as Map<String, Object?>;
      final content = r['content'] as Map<String, Object?>?;
      final schema = content?['application/json'] as Map<String, Object?>?;
      if (schema == null) {
        responses[entry.key] = null;
        continue;
      }
      final name = _refName(schema['schema']);
      responses[entry.key] = name;
      // Every error status shares one schema; keep it once.
      wanted.add(name);
    }
    operations[key] = {
      'pathParams': pathParams,
      'query': query,
      'requestBody': ?requestSchema,
      'responses': responses,
    };
  }
  wanted.addAll(_extraSchemas);

  final schemas = <String, Object?>{};
  final queue = [...wanted];
  while (queue.isNotEmpty) {
    final name = queue.removeLast();
    if (schemas.containsKey(name)) {
      continue;
    }
    final raw = components[name];
    if (raw == null) {
      _die('schema `$name` is not in the specification');
    }
    final refs = <String>{};
    schemas[name] = _reduce(raw as Map<String, Object?>, refs, name);
    queue.addAll(refs.where((r) => !schemas.containsKey(r)));
  }

  final sortedSchemas = {
    for (final k in schemas.keys.toList()..sort()) k: schemas[k],
  };
  final sortedOps = {
    for (final k in operations.keys.toList()..sort()) k: operations[k],
  };
  final out = <String, Object?>{
    'source': {
      'url':
          'https://developer.apple.com/sample-code/app-store-connect/'
          'app-store-connect-openapi-specification.zip',
      'title': info['title'],
      'specVersion': info['version'],
      'openapi': spec['openapi'],
      'fetched': '2026-12-03',
      'note':
          'Subset written by tool/contracts/asc/extract.dart: only the '
          'operations xtask_ship calls and the schemas they reach. '
          '`fields[...]` enum values are omitted.',
    },
    'operations': sortedOps,
    'schemas': sortedSchemas,
  };
  final file = File(outPath)
    ..createSync(recursive: true)
    ..writeAsStringSync('${const JsonEncoder.withIndent(' ').convert(out)}\n');
  stdout.writeln(
    'wrote $outPath: ${sortedOps.length} operations, '
    '${sortedSchemas.length} schemas, ${file.lengthSync()} bytes',
  );
}

String _refName(Object? schema) {
  final ref = (schema as Map<String, Object?>)[r'$ref'] as String?;
  if (ref == null || !ref.startsWith('#/components/schemas/')) {
    _die('expected a schema reference, got $schema');
  }
  return ref.substring('#/components/schemas/'.length);
}

const _kept = {'type', 'enum', 'nullable', 'format'};
const _dropped = {
  'description',
  'title',
  'example',
  'examples',
  'default',
  'minimum',
  'maximum',
  'minLength',
  'maxLength',
  'pattern',
  'readOnly',
  'writeOnly',
  'deprecated',
  'externalDocs',
  'xml',
  'minItems',
  'maxItems',
  'uniqueItems',
  'discriminator',
};

Object? _reduce(Object? node, Set<String> refs, String where) {
  if (node is! Map<String, Object?>) {
    _die('$where: unexpected schema node $node');
  }
  final ref = node[r'$ref'] as String?;
  if (ref != null) {
    final name = ref.substring('#/components/schemas/'.length);
    refs.add(name);
    return {r'$ref': name};
  }
  final out = <String, Object?>{};
  for (final entry in node.entries) {
    final key = entry.key;
    final value = entry.value;
    if (_kept.contains(key)) {
      out[key] = value;
    } else if (_dropped.contains(key)) {
      continue;
    } else if (key == 'properties') {
      final props = <String, Object?>{};
      for (final p in (value as Map<String, Object?>).entries) {
        if (p.key == 'included') {
          props[p.key] = _reduceIncluded(p.value, refs, where);
        } else {
          props[p.key] = _reduce(p.value, refs, '$where.${p.key}');
        }
      }
      out['properties'] = props;
    } else if (key == 'required') {
      out['required'] = (value as List<Object?>).toList()..sort();
    } else if (key == 'items') {
      out['items'] = _reduce(value, refs, '$where[]');
    } else if (key == 'oneOf' || key == 'allOf' || key == 'anyOf') {
      out[key] = [
        for (final v in value as List<Object?>) _reduce(v, refs, where),
      ];
    } else if (key == 'additionalProperties') {
      out[key] = value is bool ? value : _reduce(value, refs, where);
    } else {
      _die('$where: unhandled schema keyword `$key`');
    }
  }
  return out;
}

Object? _reduceIncluded(Object? node, Set<String> refs, String where) {
  final map = node as Map<String, Object?>;
  final items = map['items'] as Map<String, Object?>;
  final oneOf = items['oneOf'] as List<Object?>? ?? [items];
  final all = <String>[];
  final kept = <Object?>[];
  for (final branch in oneOf) {
    final name = _refName(branch);
    all.add(name);
    if (_includedResources.contains(name)) {
      refs.add(name);
      kept.add({r'$ref': name});
    }
  }
  return {
    'type': 'array',
    'items': {'oneOf': kept},
    // Names of every resource Apple may put here; only the ones above keep a
    // schema.
    'x-resources': all..sort(),
  };
}
