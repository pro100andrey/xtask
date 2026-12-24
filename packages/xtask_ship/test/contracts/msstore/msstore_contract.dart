/// Contract check for the Microsoft Store submission API, the Entra ID token
/// endpoint and the Azure Blob operations that `xtask_ship` calls.
///
/// [MsStoreContract.wrap] puts the contract between the code under test and a
/// fake [ShipHttpTransport]: every request the code sends and every response
/// the fake returns is checked against the hand-written excerpt in
/// `test/fixtures/contracts/msstore/msstore_contract.json`, which records the
/// documentation page each entry came from.
///
/// A violation is recorded in [MsStoreContract.violations] and thrown as a
/// [TestFailure]; recording matters because production code may catch the
/// throw, so a test group asserts the list is empty afterwards.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xtask_ship/src/common/http_transport.dart';
import 'package:xtask_ship/src/zip/model.dart';
import 'package:xtask_ship/src/zip/reader.dart';

/// Default location of the contract fixture, relative to the package root.
const msStoreContractPath =
    'test/fixtures/contracts/msstore/msstore_contract.json';

/// Contract excerpt plus the checks that apply it.
final class MsStoreContract {
  /// Creates a contract from decoded fixture JSON.
  MsStoreContract(this.json);

  /// Loads the contract fixture from [path].
  factory MsStoreContract.load([String path = msStoreContractPath]) =>
      MsStoreContract(
        jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>,
      );

  /// Decoded fixture.
  final Map<String, Object?> json;

  /// Every violation seen since the last [reset].
  final violations = <String>[];

  /// Operation ids exercised since construction (not cleared by [reset]).
  final seenOperations = <String>{};

  final _blockIds = <String, Set<String>>{};
  final _blockBytes = <String, Map<String, Uint8List>>{};

  /// File names of `PendingUpload` packages in the last update request, or
  /// `null` before one; the uploaded ZIP must contain exactly these files.
  List<String>? _pendingUploads;

  /// Entry names of the ZIP archive uploaded to the SAS URL, once uploaded.
  List<String>? _uploadedEntries;

  Map<String, Object?> get _operations =>
      (json['operations']! as Map).cast<String, Object?>();
  Map<String, Object?> get _resources =>
      (json['resources']! as Map).cast<String, Object?>();
  Map<String, Object?> get _enums =>
      (json['enums']! as Map).cast<String, Object?>();
  Map<String, Object?> get _store =>
      (json['store']! as Map).cast<String, Object?>();
  Map<String, Object?> get _blobRules =>
      (json['blob']! as Map).cast<String, Object?>();

  /// Names of all operations in the fixture.
  Iterable<String> get operationIds => _operations.keys;

  /// Forgets violations and uploaded block ids (call from `setUp`).
  void reset() {
    violations.clear();
    _blockIds.clear();
    _blockBytes.clear();
    _pendingUploads = null;
    _uploadedEntries = null;
  }

  /// Wraps [inner] so each request and response is checked.
  ShipHttpTransport wrap(ShipHttpTransport inner) => (request) async {
    final op = checkRequest(request);
    var forwarded = request;
    if (op == 'putBlob' || op == 'putBlock') {
      forwarded = await _capture(op!, request);
    } else if (op == 'putBlockList') {
      _assembleBlocks(request);
    }
    final response = await inner(forwarded);
    if (op != null) {
      checkResponse(op, request, response);
    }
    return response;
  };

  /// Reads the streamed body so its size and contents can be checked, and
  /// hands the code under test an equivalent request with the same stream
  /// semantics.
  Future<ShipHttpRequest> _capture(String op, ShipHttpRequest request) async {
    final stream = request.bodyStream;
    if (stream == null) {
      return request;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    final blobKey = '${request.uri.host}${request.uri.path}';
    final errors = <String>[];
    if (bytes.length != request.contentLength) {
      errors.add(
        'Content-Length ${request.contentLength} does not match the '
        '${bytes.length} bytes streamed',
      );
    }
    if (op == 'putBlock') {
      (_blockBytes[blobKey] ??=
              <String, Uint8List>{})[request.uri.queryParameters['blockid']!] =
          bytes;
    } else {
      _recordUpload(bytes, errors);
    }
    _fail(errors, request, op: op);
    return ShipHttpRequest(
      method: request.method,
      uri: request.uri,
      headers: request.headers,
      bodyStream: Stream<List<int>>.value(bytes),
      contentLength: request.contentLength,
      timeout: request.timeout,
      cancel: request.cancel,
    );
  }

  void _assembleBlocks(ShipHttpRequest request) {
    final blobKey = '${request.uri.host}${request.uri.path}';
    final body = request.bodyBytes;
    final blocks = _blockBytes.remove(blobKey);
    if (body == null || blocks == null) {
      return;
    }
    final assembled = BytesBuilder(copy: false);
    final errors = <String>[];
    for (final id in RegExp(
      r'<\w+>([^<]*)</\w+>',
    ).allMatches(utf8.decode(body)).map((m) => m.group(1)!)) {
      final block = blocks[id];
      if (block != null) {
        assembled.add(block);
      }
    }
    _recordUpload(assembled.takeBytes(), errors);
    _fail(errors, request, op: 'putBlockList');
  }

  void _recordUpload(Uint8List bytes, List<String> errors) {
    if (_pendingUploads == null) {
      return;
    }
    try {
      _uploadedEntries = [
        for (final e in ZipReader.fromBytes(bytes).listEntries())
          if (!e.isDirectory) e.name,
      ];
    } on ZipException catch (e) {
      errors.add('the uploaded blob is not a ZIP archive: ${e.message}');
    }
  }

  /// Checks [request]; returns the operation id, or `null` when none matches.
  String? checkRequest(ShipHttpRequest request) {
    final errors = <String>[];
    final op = _match(request);
    if (op == null) {
      _fail(
        errors..add('unknown operation: ${request.method} ${request.uri}'),
        request,
      );
      return null;
    }
    seenOperations.add(op);
    final spec = (_operations[op]! as Map).cast<String, Object?>();
    if (spec['blob'] == true) {
      _checkBlobRequest(op, spec, request, errors);
    } else if (op == 'token') {
      _checkTokenRequest(spec, request, errors);
    } else {
      _checkStoreRequest(spec, request, errors);
    }
    _fail(errors, request, op: op);
    return op;
  }

  /// Checks the fake [response] given for [request] of operation [op].
  void checkResponse(
    String op,
    ShipHttpRequest request,
    ShipHttpResponse response,
  ) {
    final errors = <String>[];
    final spec = (_operations[op]! as Map).cast<String, Object?>();
    final status = response.statusCode;
    final isStore = spec['blob'] != true && op != 'token';
    if (response.isSuccess) {
      final documented = spec['documentedStatus'];
      if (documented is List && !documented.contains(status)) {
        errors.add(
          'status $status is not a documented success status '
          '($documented) of $op',
        );
      }
      _checkResponseBody(spec, response, errors);
    } else if (isStore) {
      final allowed = <Object?>[
        ...(spec['errorStatus'] as List? ?? const []),
        ...(_store['genericErrorStatus']! as List),
      ];
      if (!allowed.contains(status)) {
        errors.add('error status $status is not documented for $op');
      }
    }
    _fail(errors, request, op: op, response: response);
  }

  // ---------------------------------------------------------------- matching

  String? _match(ShipHttpRequest request) {
    final host = request.uri.host;
    final method = request.method.toUpperCase();
    final comp = request.uri.queryParameters['comp'];
    for (final entry in _operations.entries) {
      final spec = (entry.value! as Map).cast<String, Object?>();
      if (spec['method'] != method) {
        continue;
      }
      if (spec['blob'] == true) {
        if (host == 'login.microsoftonline.com' ||
            host == 'manage.devcenter.microsoft.com') {
          continue;
        }
        final query = (spec['query']! as Map).cast<String, Object?>();
        final wantedComp = query['comp'];
        if (wantedComp == null ? comp == null : comp == wantedComp) {
          return entry.key;
        }
        continue;
      }
      if (host != spec['host']) {
        continue;
      }
      final pattern = RegExp(
        '^${_pathPattern(spec['path']! as String)}\$',
      );
      if (pattern.hasMatch(request.uri.path)) {
        return entry.key;
      }
    }
    return null;
  }

  static String _pathPattern(String template) =>
      template.replaceAllMapped(RegExp(r'\{[^}]+\}'), (_) => '[^/]+');

  // ------------------------------------------------------------------ store

  void _checkStoreRequest(
    Map<String, Object?> spec,
    ShipHttpRequest request,
    List<String> errors,
  ) {
    final headers = _headersOf(request);
    if (_store['noQuery'] == true && request.uri.hasQuery) {
      errors.add('Store API takes no query string: ${request.uri.query}');
    }
    for (final name in (_store['requiredHeaders']! as List).cast<String>()) {
      if (!headers.containsKey(name.toLowerCase())) {
        errors.add('missing required header $name');
      }
    }
    final auth = headers['authorization'];
    if (auth != null &&
        !RegExp(_store['authorizationPattern']! as String).hasMatch(auth)) {
      errors.add('Authorization must be `Bearer <token>`');
    }
    final body = _bodyBytes(request);
    final requestResource = spec['requestBody'] as String?;
    if (spec['method'] == 'POST' &&
        (spec['path']! as String).endsWith('/submissions')) {
      // A new submission starts a new update/upload/commit sequence.
      _pendingUploads = null;
      _uploadedEntries = null;
    }
    if ((spec['path']! as String).endsWith('/commit')) {
      _checkCommitOrder(errors);
    }
    final allowedHeaders = {
      'authorization',
      'accept',
      'content-type',
      'content-length',
    };
    for (final name in headers.keys) {
      if (!allowedHeaders.contains(name)) {
        errors.add('header $name is not part of the Store API contract');
      }
    }
    if (requestResource == null) {
      if ((body != null && body.isNotEmpty) || request.bodyStream != null) {
        errors.add('${spec['method']} ${spec['path']} takes no request body');
      }
      return;
    }
    if (body == null || body.isEmpty) {
      errors.add('${spec['path']} requires a JSON request body');
      return;
    }
    if (!(headers['content-type'] ?? '').startsWith('application/json')) {
      errors.add('request body must be sent as application/json');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } on FormatException catch (e) {
      errors.add('request body is not JSON: $e');
      return;
    }
    _validateResource(requestResource, decoded, r'$request', errors, true);
    if (decoded is Map && decoded['applicationPackages'] is List) {
      _pendingUploads = [
        for (final p in decoded['applicationPackages'] as List)
          if (p is Map && p['fileStatus'] == 'PendingUpload')
            p['fileName']! as String,
      ];
      _uploadedEntries = null;
    }
  }

  /// Update, then upload the ZIP, then commit; every `PendingUpload` package
  /// must name a file inside the uploaded ZIP (manage-app-submissions,
  /// "update the submission data to refer to the name and relative path of
  /// these files in the ZIP archive").
  void _checkCommitOrder(List<String> errors) {
    final pending = _pendingUploads;
    if (pending == null || pending.isEmpty) {
      return;
    }
    final entries = _uploadedEntries;
    if (entries == null) {
      errors.add('commit before the package ZIP was uploaded to the SAS URL');
      return;
    }
    for (final name in pending) {
      if (!entries.contains(name)) {
        errors.add(
          'PendingUpload package `$name` is not in the uploaded ZIP '
          '($entries)',
        );
      }
    }
  }

  void _checkResponseBody(
    Map<String, Object?> spec,
    ShipHttpResponse response,
    List<String> errors,
  ) {
    final resource = spec['response'] as String?;
    final bytes = response.bodyBytes;
    if (spec['blob'] == true) {
      return;
    }
    if (!spec.containsKey('response') || resource == null) {
      if (bytes.isNotEmpty) {
        errors.add('documented response body is empty, fake sent a body');
      }
      return;
    }
    if (bytes.isEmpty) {
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException catch (e) {
      errors.add('response body is not JSON: $e');
      return;
    }
    _validateResource(resource, decoded, r'$response', errors, false);
  }

  // ------------------------------------------------------------------ token

  void _checkTokenRequest(
    Map<String, Object?> spec,
    ShipHttpRequest request,
    List<String> errors,
  ) {
    final headers = _headersOf(request);
    final required = (spec['requiredHeaders']! as Map).cast<String, String>();
    for (final entry in required.entries) {
      final actual = headers[entry.key.toLowerCase()];
      if (actual == null) {
        errors.add('missing required header ${entry.key}');
      } else if (!actual.toLowerCase().startsWith(entry.value.toLowerCase())) {
        errors.add('header ${entry.key} must be ${entry.value}, got $actual');
      }
    }
    final allowed = {
      ...required.keys.map((k) => k.toLowerCase()),
      ...(spec['allowedHeaders']! as List).cast<String>().map(
        (k) => k.toLowerCase(),
      ),
      'content-length',
    };
    for (final name in headers.keys) {
      if (!allowed.contains(name)) {
        errors.add('header $name is not part of the token request contract');
      }
    }
    if (request.uri.hasQuery) {
      errors.add('token request takes no query string');
    }
    final body = _bodyBytes(request);
    if (body == null) {
      errors.add('token request needs a form body');
      return;
    }
    final form = Uri.splitQueryString(utf8.decode(body));
    final formSpec = (spec['form']! as Map).cast<String, Object?>();
    final requiredFields = (formSpec['required']! as List).cast<String>();
    for (final name in requiredFields) {
      if (!form.containsKey(name)) {
        errors.add('token form is missing `$name`');
      }
    }
    for (final name in form.keys) {
      if (!requiredFields.contains(name)) {
        errors.add('token form field `$name` is not in the contract');
      }
    }
    final fixed = (formSpec['values']! as Map).cast<String, String>();
    for (final entry in fixed.entries) {
      if (form[entry.key] != entry.value) {
        errors.add(
          'token form `${entry.key}` must be `${entry.value}`, '
          'got `${form[entry.key]}`',
        );
      }
    }
  }

  // ------------------------------------------------------------------- blob

  void _checkBlobRequest(
    String op,
    Map<String, Object?> spec,
    ShipHttpRequest request,
    List<String> errors,
  ) {
    final headers = _headersOf(request);
    final query = (spec['query']! as Map).cast<String, Object?>();
    final blobKey = '${request.uri.host}${request.uri.path}';

    for (final name in (_blobRules['forbiddenHeaders']! as List)) {
      if (headers.containsKey((name as String).toLowerCase())) {
        errors.add('blob request must not carry `$name` (SAS authorises it)');
      }
    }
    for (final name in (spec['forbiddenHeaders'] as List? ?? const [])) {
      if (headers.containsKey((name as String).toLowerCase())) {
        errors.add('${spec['source']}: header `$name` does not belong here');
      }
    }
    final required = (spec['requiredHeaders'] as Map? ?? const {})
        .cast<String, String>();
    for (final entry in required.entries) {
      if (headers[entry.key.toLowerCase()] != entry.value) {
        errors.add(
          'missing required header ${entry.key}: ${entry.value} '
          '(got ${headers[entry.key.toLowerCase()]})',
        );
      }
    }
    final allowed = {
      ...required.keys.map((k) => k.toLowerCase()),
      ...(spec['allowedHeaders']! as List).cast<String>().map(
        (k) => k.toLowerCase(),
      ),
    };
    for (final name in headers.keys) {
      if (!allowed.contains(name)) {
        errors.add('header $name is not a documented header of this blob op');
      }
    }

    final params = request.uri.queryParameters;
    for (final name in (_blobRules['requiredQuery']! as List).cast<String>()) {
      if (!params.containsKey(name)) {
        errors.add('SAS query is missing `$name`');
      }
    }
    for (final name
        in (query['required'] as List? ?? const []).cast<String>()) {
      if (!params.containsKey(name)) {
        errors.add('missing required query parameter `$name`');
      }
    }
    if (spec['requiresContentLength'] == true &&
        request.resolvedContentLength == null) {
      errors.add('Content-Length is required');
    }
    final length = request.resolvedContentLength;

    if (op == 'putBlob' && length != null) {
      final max = _blobRules['putBlobMaxBytes']! as int;
      if (length > max) {
        errors.add('Put Blob of $length bytes exceeds the safe limit $max');
      }
    }
    if (op == 'putBlock') {
      final id = params['blockid'];
      final rawQuery = request.uri.query;
      final rawId = RegExp('(?:^|&)blockid=([^&]*)').firstMatch(rawQuery);
      if (rawId != null && RegExp('[=+/]').hasMatch(rawId.group(1)!)) {
        errors.add('blockid must be URL-encoded: `${rawId.group(1)}`');
      }
      if (id != null) {
        try {
          final decoded = base64.decode(id);
          final rule = (spec['blockId']! as Map).cast<String, Object?>();
          if (decoded.length > (rule['maxDecodedBytes']! as int)) {
            errors.add('blockid longer than 64 bytes before encoding');
          }
          final known = _blockIds.putIfAbsent(blobKey, () => <String>{});
          if (known.isNotEmpty &&
              base64.decode(known.first).length != decoded.length) {
            errors.add(
              'blockid length differs from earlier blocks of $blobKey',
            );
          }
          known.add(id);
        } on FormatException {
          errors.add('blockid is not valid Base64: `$id`');
        }
      }
      final max = spec['maxBlockBytes']! as int;
      if (length != null && length > max) {
        errors.add('block of $length bytes exceeds $max (${spec['source']})');
      }
    }
    if (op == 'putBlockList') {
      final body = _bodyBytes(request);
      if (body == null) {
        errors.add('Put Block List needs an XML body');
      } else {
        _checkBlockList(spec, utf8.decode(body), blobKey, errors);
        _blockIds.remove(blobKey);
      }
    }
  }

  void _checkBlockList(
    Map<String, Object?> spec,
    String xml,
    String blobKey,
    List<String> errors,
  ) {
    final root = spec['xmlRoot']! as String;
    final body = RegExp(
      '^\\s*(?:<\\?xml[^>]*\\?>)?\\s*<$root>(.*)</$root>\\s*\$',
      dotAll: true,
    ).firstMatch(xml);
    if (body == null) {
      errors.add('block list body must be a <$root> document');
      return;
    }
    final elements = (spec['xmlElements']! as List).cast<String>();
    final items = RegExp(r'<(\w+)>([^<]*)</\1>').allMatches(body.group(1)!);
    var count = 0;
    final known = _blockIds[blobKey] ?? const <String>{};
    for (final item in items) {
      count++;
      if (!elements.contains(item.group(1))) {
        errors.add('<${item.group(1)}> is not a block list element');
      }
      if (!known.contains(item.group(2))) {
        errors.add(
          'block list names `${item.group(2)}` never sent by Put Block',
        );
      }
    }
    if (count == 0) {
      errors.add('block list is empty');
    }
    if (count > (spec['maxBlocks']! as int)) {
      errors.add(
        'block list has $count blocks, maximum is ${spec['maxBlocks']}',
      );
    }
    if (known.length != count) {
      errors.add(
        'block list has $count blocks, Put Block sent ${known.length}',
      );
    }
  }

  // ------------------------------------------------------------ type checks

  void _validateResource(
    String name,
    Object? value,
    String path,
    List<String> errors,
    bool isRequest,
  ) {
    if (value == null) {
      return;
    }
    if (value is! Map) {
      errors.add('$path: expected object ($name), got ${value.runtimeType}');
      return;
    }
    final spec = (_resources[name] as Map?)?.cast<String, Object?>();
    if (spec == null) {
      errors.add('$path: resource `$name` is not in the fixture');
      return;
    }
    final baseName = spec['extends'] as String?;
    final base = baseName == null
        ? null
        : (_resources[baseName]! as Map).cast<String, Object?>();
    final fields = ((base ?? spec)['fields']! as Map).cast<String, String>();
    for (final entry in value.entries) {
      final type = fields[entry.key];
      if (type == null) {
        errors.add('$path.${entry.key}: field is not defined by `$name`');
        continue;
      }
      _validateType(type, entry.value, '$path.${entry.key}', errors, isRequest);
    }
    if (isRequest) {
      for (final field in (spec['requiredInRequest'] as List? ?? const [])) {
        if (value[field] == null) {
          errors.add('$path.$field: required in a request body');
        }
      }
    }
  }

  void _validateType(
    String type,
    Object? value,
    String path,
    List<String> errors,
    bool isRequest,
  ) {
    if (value == null || type == 'any') {
      return;
    }
    final generic = RegExp(r'^(array|map)<(.+)>$').firstMatch(type);
    if (generic != null) {
      final inner = generic.group(2)!;
      if (generic.group(1) == 'array') {
        if (value is! List) {
          errors.add('$path: expected array, got ${value.runtimeType}');
          return;
        }
        for (var i = 0; i < value.length; i++) {
          _validateType(inner, value[i], '$path[$i]', errors, isRequest);
        }
      } else {
        if (value is! Map) {
          errors.add('$path: expected map, got ${value.runtimeType}');
          return;
        }
        for (final e in value.entries) {
          _validateType(inner, e.value, '$path.${e.key}', errors, isRequest);
        }
      }
      return;
    }
    if (type.startsWith('resource:')) {
      _validateResource(type.substring(9), value, path, errors, isRequest);
      return;
    }
    if (type.startsWith('string@')) {
      final enumName = type.substring(7);
      final values = (_enums[enumName]! as Map)['values']! as List;
      if (value is! String || !values.contains(value)) {
        errors.add('$path: `$value` is not a documented $enumName ($values)');
      }
      return;
    }
    final ok = switch (type) {
      'string' => value is String,
      'boolean' => value is bool,
      'number' => value is num,
      'string-number' => value is String && RegExp(r'^\d+$').hasMatch(value),
      _ => false,
    };
    if (!ok) {
      errors.add('$path: expected $type, got ${value.runtimeType} `$value`');
    }
  }

  // ---------------------------------------------------------------- helpers

  Map<String, String> _headersOf(ShipHttpRequest request) => {
    for (final e in request.headers.entries) e.key.toLowerCase(): e.value,
  };

  List<int>? _bodyBytes(ShipHttpRequest request) => request.bodyBytes;

  void _fail(
    List<String> errors,
    ShipHttpRequest request, {
    String? op,
    ShipHttpResponse? response,
  }) {
    if (errors.isEmpty) {
      return;
    }
    final where = response == null ? 'request' : 'response';
    final message =
        'msstore contract violation in $where of '
        '${op ?? '?'} (${request.method} ${request.uri.host}'
        '${request.uri.path}):\n'
        '  - ${errors.join('\n  - ')}';
    violations.add(message);
    throw TestFailure(message);
  }
}
