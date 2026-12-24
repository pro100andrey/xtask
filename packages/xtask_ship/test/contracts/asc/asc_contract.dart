/// Checks every request the package sends to App Store Connect, and every
/// response a test fakes, against the subset of Apple's OpenAPI specification
/// in `test/fixtures/contracts/asc/asc_contract.json` (see
/// `tool/contracts/asc/extract.dart`).
///
/// A violation is recorded, not thrown: the code under test may catch what the
/// transport throws, and a request Apple would refuse must not pass for that
/// reason. [registerAscContractCheck] fails the test in a `tearDown`.
library;

// Walking untyped JSON: a cast that fails is the loud error wanted here.
// ignore_for_file: cast_nullable_to_non_nullable

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xtask_ship/src/common/http_transport.dart';

/// Violations recorded since the last [registerAscContractCheck] tear-down.
final ascContractViolations = <String>[];

AscContract? _loaded;

/// Wraps [inner] so that each request and each response it returns is checked
/// against the specification. Violations are collected in
/// [ascContractViolations].
///
/// With [checkResponses] `false` only requests are checked (for transports
/// whose bodies are not meant to be Apple's).
ShipHttpTransport checkedAsc(
  ShipHttpTransport inner, {
  bool checkResponses = true,
}) {
  final contract = _loaded ??= AscContract.load();
  final issued = <String>{};
  return (request) async {
    final op = contract.checkRequest(
      request,
      ascContractViolations,
      issuedLinks: issued,
    );
    final response = await inner(request);
    if (op != null) {
      contract.collectLinks(response, issued);
      if (checkResponses) {
        contract.checkResponse(op, request, response, ascContractViolations);
      }
    }
    return response;
  };
}

/// Fails the running test, after it ends, if the transports wrapped by
/// [checkedAsc] recorded violations. Call once at the top of `main`.
void registerAscContractCheck() {
  setUp(ascContractViolations.clear);
  tearDown(() {
    if (ascContractViolations.isEmpty) {
      return;
    }
    final found = ascContractViolations.toSet().toList();
    ascContractViolations.clear();
    fail(
      'App Store Connect contract violations (against the OpenAPI '
      'specification):\n - ${found.join('\n - ')}',
    );
  });
}

/// An operation of the specification: `METHOD /path/{id}`.
final class AscOperation {
  AscOperation._(this.key, this.json, this.pattern);

  /// `GET /v1/apps`.
  final String key;

  /// The fixture entry.
  final Map<String, Object?> json;

  /// Matches request paths.
  final RegExp pattern;

  Map<String, Object?> get query =>
      (json['query']! as Map<String, Object?>).cast();

  String? get requestSchema => json['requestBody'] as String?;

  Map<String, Object?> get responses =>
      (json['responses']! as Map<String, Object?>).cast();
}

/// The extracted subset of the specification, and the checks over it.
final class AscContract {
  AscContract._(this._operations, this._schemas, this.specVersion);

  /// Loads `test/fixtures/contracts/asc/asc_contract.json`.
  factory AscContract.load([String? path]) {
    final file = File(path ?? 'test/fixtures/contracts/asc/asc_contract.json');
    final json = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    final ops = <AscOperation>[];
    for (final entry in (json['operations']! as Map<String, Object?>).entries) {
      final space = entry.key.indexOf(' ');
      final template = entry.key.substring(space + 1);
      final segments = [
        for (final s in template.split('/'))
          if (s.startsWith('{')) '[^/]+' else RegExp.escape(s),
      ];
      final pattern = RegExp('^${segments.join('/')}\$');
      ops.add(
        AscOperation._(
          entry.key,
          (entry.value! as Map<String, Object?>).cast(),
          pattern,
        ),
      );
    }
    return AscContract._(
      ops,
      (json['schemas']! as Map<String, Object?>).cast(),
      (json['source']! as Map<String, Object?>)['specVersion']! as String,
    );
  }

  final List<AscOperation> _operations;
  final Map<String, Object?> _schemas;

  /// The reduced component schemas.
  Map<String, Object?> get schemas => _schemas;

  /// Version of Apple's specification the fixture comes from.
  final String specVersion;

  /// Checks [request]; returns its operation, or `null` when it has none.
  ///
  /// A URL in [issuedLinks] was handed out by a response (`links.next`); its
  /// query is opaque (`cursor`, which the specification does not describe), so
  /// only its path is checked.
  AscOperation? checkRequest(
    ShipHttpRequest request,
    List<String> out, {
    Set<String> issuedLinks = const {},
  }) {
    final method = request.method.toUpperCase();
    final path = request.uri.path;
    final label = '$method $path';
    final byPath = [
      for (final op in _operations)
        if (op.pattern.hasMatch(path)) op,
    ];
    if (byPath.isEmpty) {
      out.add('$label: no such path in the specification');
      return null;
    }
    final matching = [
      for (final op in byPath)
        if (op.key.startsWith('$method ')) op,
    ];
    if (matching.isEmpty) {
      out.add(
        '$label: path exists but not for $method (spec: '
        '${byPath.map((o) => o.key.split(' ').first).join(', ')})',
      );
      return null;
    }
    final op = matching.first;

    final query = op.query;
    final issued = issuedLinks.contains(_pathAndQuery(request.uri));
    for (final entry in request.uri.queryParametersAll.entries) {
      if (issued && entry.key == 'cursor') {
        continue;
      }
      final spec = query[entry.key] as Map<String, Object?>?;
      if (spec == null) {
        out.add('$label: unknown query parameter `${entry.key}`');
        continue;
      }
      for (final raw in entry.value) {
        final values = spec['array'] == true ? raw.split(',') : [raw];
        for (final value in values) {
          _checkQueryValue(label, entry.key, spec, value, out);
        }
      }
    }
    for (final entry in query.entries) {
      if ((entry.value! as Map<String, Object?>)['required'] == true &&
          !request.uri.queryParameters.containsKey(entry.key)) {
        out.add('$label: missing required query parameter `${entry.key}`');
      }
    }

    final bodyBytes = request.bodyBytes;
    final schema = op.requestSchema;
    if (bodyBytes == null || bodyBytes.isEmpty) {
      if (schema != null) {
        out.add('$label: the specification requires a request body');
      }
    } else if (schema == null) {
      out.add('$label: the specification has no request body');
    } else {
      final Object? body;
      try {
        body = jsonDecode(utf8.decode(bodyBytes));
      } on FormatException catch (e) {
        out.add('$label: request body is not JSON: ${e.message}');
        return op;
      }
      _validate(
        body,
        {r'$ref': schema},
        '$label request',
        out,
        mode: _Mode.request,
      );
    }
    return op;
  }

  /// Adds the `links` URLs of [response] to [issued].
  void collectLinks(ShipHttpResponse response, Set<String> issued) {
    if (response.bodyBytes.isEmpty) {
      return;
    }
    try {
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      final links = body is Map<String, Object?> ? body['links'] : null;
      if (links is Map<String, Object?>) {
        for (final v in links.values) {
          if (v is String) {
            issued.add(_pathAndQuery(Uri.parse(v)));
          }
        }
      }
    } on FormatException {
      return;
    }
  }

  /// Checks the fake [response] to [request].
  void checkResponse(
    AscOperation op,
    ShipHttpRequest request,
    ShipHttpResponse response,
    List<String> out,
  ) {
    final label = '${request.method.toUpperCase()} ${request.uri.path}';
    final code = '${response.statusCode}';
    final isError = response.statusCode >= 400;
    final known = op.responses.containsKey(code);
    // Rate limits and 5xx are not listed per operation by Apple.
    if (!known && !isError) {
      out.add(
        '$label: status $code is not documented (spec: '
        '${op.responses.keys.where((k) => k.startsWith('2')).join(', ')})',
      );
      return;
    }
    final bytes = response.bodyBytes;
    if (bytes.isEmpty) {
      if (!isError && known && op.responses[code] != null) {
        out.add('$label: status $code has a body in the specification');
      }
      return;
    }
    final Object? body;
    try {
      body = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      if (isError) {
        return; // Gateways answer with HTML.
      }
      out.add('$label: response body is not JSON');
      return;
    }
    final schema = known ? op.responses[code] as String? : 'ErrorResponse';
    if (schema == null) {
      out.add('$label: status $code has no body in the specification');
      return;
    }
    _validate(
      body,
      {r'$ref': schema},
      '$label response $code',
      out,
      mode: _Mode.response,
    );
  }

  void _checkQueryValue(
    String label,
    String name,
    Map<String, Object?> spec,
    String value,
    List<String> out,
  ) {
    final allowed = spec['enum'] as List<Object?>?;
    if (allowed != null && !allowed.contains(value)) {
      out.add(
        '$label: `$name=$value` is not an allowed value (spec: '
        '${allowed.join(', ')})',
      );
    }
    final type = spec['type'];
    if (type == 'integer') {
      final n = int.tryParse(value);
      if (n == null) {
        out.add('$label: `$name=$value` is not an integer');
      } else if (spec['maximum'] case final num max when n > max) {
        out.add('$label: `$name=$value` exceeds the maximum $max');
      } else if (n < 1) {
        out.add('$label: `$name=$value` must be positive');
      }
    } else if (type == 'boolean' && value != 'true' && value != 'false') {
      out.add('$label: `$name=$value` is not a boolean');
    }
  }

  /// Validates [value] against [schema]. Returns whether it conforms; reasons
  /// go to [out].
  bool _validate(
    Object? value,
    Map<String, Object?> schema,
    String at,
    List<String> out, {
    required _Mode mode,
  }) {
    final ref = schema[r'$ref'] as String?;
    if (ref != null) {
      final target = _schemas[ref] as Map<String, Object?>?;
      if (target == null) {
        out.add('$at: schema `$ref` is not in the fixture');
        return false;
      }
      return _validate(value, target, at, out, mode: mode);
    }
    if (value == null) {
      if (schema['nullable'] == true) {
        return true;
      }
      out.add('$at: null where the specification has no null');
      return false;
    }
    final oneOf = schema['oneOf'] as List<Object?>?;
    if (oneOf != null) {
      return _validateOneOf(value, oneOf, at, out, mode: mode);
    }
    final allOf = schema['allOf'] as List<Object?>?;
    if (allOf != null) {
      var ok = true;
      for (final part in allOf) {
        ok &= _validate(
          value,
          part! as Map<String, Object?>,
          at,
          out,
          mode: mode,
        );
      }
      return ok;
    }
    final enumValues = schema['enum'] as List<Object?>?;
    if (enumValues != null && !enumValues.contains(value)) {
      out.add('$at: `$value` is not one of ${enumValues.join(', ')}');
      return false;
    }
    final type = schema['type'];
    switch (type) {
      case 'object':
        if (value is! Map<String, Object?>) {
          out.add('$at: expected an object, got ${value.runtimeType}');
          return false;
        }
        return _validateObject(value, schema, at, out, mode: mode);
      case 'array':
        if (value is! List<Object?>) {
          out.add('$at: expected an array, got ${value.runtimeType}');
          return false;
        }
        final items = schema['items'] as Map<String, Object?>?;
        var ok = true;
        if (items != null) {
          for (var i = 0; i < value.length; i++) {
            ok &= _validate(value[i], items, '$at[$i]', out, mode: mode);
          }
        }
        return ok;
      case 'string':
        if (value is! String) {
          out.add('$at: expected a string, got ${value.runtimeType}');
          return false;
        }
        return true;
      case 'integer':
        if (value is! int) {
          out.add('$at: expected an integer, got ${value.runtimeType}');
          return false;
        }
        return true;
      case 'number':
        if (value is! num) {
          out.add('$at: expected a number, got ${value.runtimeType}');
          return false;
        }
        return true;
      case 'boolean':
        if (value is! bool) {
          out.add('$at: expected a boolean, got ${value.runtimeType}');
          return false;
        }
        return true;
      case null:
        return true;
      default:
        out.add('$at: unhandled schema type `$type` in the fixture');
        return false;
    }
  }

  bool _validateObject(
    Map<String, Object?> value,
    Map<String, Object?> schema,
    String at,
    List<String> out, {
    required _Mode mode,
  }) {
    final props = schema['properties'] as Map<String, Object?>?;
    var ok = true;
    if (props != null) {
      for (final entry in value.entries) {
        final prop = props[entry.key] as Map<String, Object?>?;
        if (prop == null) {
          out.add(
            '$at: unknown property `${entry.key}` (spec: '
            '${(props.keys.toList()..sort()).join(', ')})',
          );
          ok = false;
          continue;
        }
        ok &= _validate(
          entry.value,
          prop,
          '$at.${entry.key}',
          out,
          mode: mode,
        );
      }
    }
    for (final name in (schema['required'] as List<Object?>?) ?? const []) {
      // Fakes may leave out the document's `links` (the code reads only
      // `links.next`); every other required member must be there.
      if (mode == _Mode.response &&
          (name == 'links' || at.endsWith('.links'))) {
        continue;
      }
      if (!value.containsKey(name)) {
        out.add('$at: missing required property `$name`');
        ok = false;
      }
    }
    return ok;
  }

  bool _validateOneOf(
    Object? value,
    List<Object?> branches,
    String at,
    List<String> out, {
    required _Mode mode,
  }) {
    // Resource objects name their schema in `type`; pick by it.
    var candidates = [for (final b in branches) b! as Map<String, Object?>];
    if (value is Map<String, Object?> && value['type'] is String) {
      final typed = [
        for (final b in candidates)
          if (_typeEnum(b)?.contains(value['type']) ?? false) b,
      ];
      if (typed.isNotEmpty) {
        candidates = typed;
      } else {
        final allowed = [
          for (final b in branches)
            _typeEnum(b as Map<String, Object?>)?.join('/'),
        ];
        out.add(
          '$at: resource type `${value['type']}` is not allowed here (spec: '
          '${allowed.join(', ')})',
        );
        return false;
      }
    }
    List<String>? best;
    for (final branch in candidates) {
      final local = <String>[];
      if (_validate(value, branch, at, local, mode: mode)) {
        return true;
      }
      if (best == null || local.length < best.length) {
        best = local;
      }
    }
    out.addAll(best ?? ['$at: matches none of the specification variants']);
    return false;
  }

  /// The values of `properties.type.enum` of [schema], following references.
  List<Object?>? _typeEnum(Map<String, Object?> schema) {
    final ref = schema[r'$ref'] as String?;
    if (ref != null) {
      final target = _schemas[ref] as Map<String, Object?>?;
      return target == null ? null : _typeEnum(target);
    }
    final props = schema['properties'] as Map<String, Object?>?;
    final type = props?['type'] as Map<String, Object?>?;
    return type?['enum'] as List<Object?>?;
  }
}

String _pathAndQuery(Uri uri) => '${uri.path}?${uri.query}';

enum _Mode { request, response }
