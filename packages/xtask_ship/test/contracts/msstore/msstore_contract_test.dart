/// The contract checker must refuse what Microsoft does not define; if these
/// stop failing, a green `microsoft_store_test.dart` means nothing.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xtask_ship/src/common/http_transport.dart';
import 'package:xtask_ship/src/zip/model.dart';

import '../../support/zip_writer.dart';
import 'msstore_contract.dart';

const _api = 'https://manage.devcenter.microsoft.com/v1.0/my/applications';
const _sas = 'https://x.blob.core.windows.net/ingestion/id?sv=2014-02-14&sig=s';

ShipHttpRequest _store(
  String method,
  String url, {
  Object? body,
  Map<String, String> headers = const {'Authorization': 'Bearer t'},
}) => ShipHttpRequest(
  method: method,
  uri: Uri.parse(url),
  headers: {
    ...headers,
    if (body != null) 'Content-Type': 'application/json',
  },
  bodyBytes: body == null
      ? null
      : Uint8List.fromList(utf8.encode(jsonEncode(body))),
  contentLength: body == null && method != 'GET' && method != 'DELETE'
      ? 0
      : null,
);

ShipHttpRequest _blob(
  String method,
  String url,
  List<int> body, {
  Map<String, String> headers = const {},
}) => ShipHttpRequest(
  method: method,
  uri: Uri.parse(url),
  headers: headers,
  bodyBytes: Uint8List.fromList(body),
);

ShipHttpResponse _json(int status, Object? body) => ShipHttpResponse(
  statusCode: status,
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

Map<String, Object?> _package({String fileStatus = 'PendingUpload'}) => {
  'fileName': 'a.msix',
  'fileStatus': fileStatus,
  'minimumDirectXVersion': 'None',
  'minimumSystemRam': 'None',
};

void main() {
  late MsStoreContract contract;

  setUp(() => contract = MsStoreContract.load());

  Matcher violation(String part) => throwsA(
    isA<TestFailure>().having((e) => e.message, 'message', contains(part)),
  );

  test('every operation names the documentation it came from', () {
    final retrieved = contract.json['retrieved']! as String;
    expect(DateTime.tryParse(retrieved), isNotNull);
    for (final MapEntry(:key, :value)
        in (contract.json['operations']! as Map).entries) {
      expect(
        (value as Map)['source'],
        allOf(isA<String>(), contains('http')),
        reason: key as String,
      );
    }
    for (final MapEntry(:key, :value)
        in (contract.json['resources']! as Map).entries) {
      expect(
        (value as Map)['source'],
        allOf(isA<String>(), contains('http')),
        reason: key as String,
      );
    }
  });

  group('requests', () {
    test('an operation the fixture does not know is refused', () {
      expect(
        () => contract.checkRequest(_store('PATCH', '$_api/9A/submissions/1')),
        violation('unknown operation'),
      );
      expect(
        () => contract.checkRequest(
          _store('GET', '$_api/9A/submissions/1/packagerollout'),
        ),
        violation('unknown operation'),
      );
    });

    test('the Store API needs a bearer token and takes no query', () {
      expect(
        () => contract.checkRequest(
          _store('GET', '$_api/9A', headers: const {}),
        ),
        violation('missing required header Authorization'),
      );
      expect(
        () => contract.checkRequest(_store('GET', '$_api/9A?skip=1')),
        violation('no query string'),
      );
    });

    test('create and commit take no body', () {
      expect(
        () => contract.checkRequest(
          _store('POST', '$_api/9A/submissions', body: const {'a': 1}),
        ),
        violation('takes no request body'),
      );
    });

    test('update refuses undefined fields and undefined enum values', () {
      const url = '$_api/9A/submissions/1';
      expect(
        () => contract.checkRequest(
          _store('PUT', url, body: const {'targetPublishMod': 'Manual'}),
        ),
        violation('targetPublishMod: field is not defined'),
      );
      expect(
        () => contract.checkRequest(
          _store('PUT', url, body: const {'targetPublishMode': 'Scheduled'}),
        ),
        violation('`Scheduled` is not a documented publishMode'),
      );
      expect(
        () => contract.checkRequest(
          _store(
            'PUT',
            url,
            body: {
              'applicationPackages': [_package(fileStatus: 'Pending')],
            },
          ),
        ),
        violation('`Pending` is not a documented fileStatus'),
      );
      expect(
        () => contract.checkRequest(
          _store(
            'PUT',
            url,
            body: const {
              'applicationPackages': [
                {'fileName': 'a.msix', 'fileStatus': 'PendingUpload'},
              ],
            },
          ),
        ),
        violation('minimumDirectXVersion: required in a request body'),
      );
      expect(
        () => contract.checkRequest(
          _store(
            'PUT',
            url,
            body: const {
              'packageDeliveryOptions': {
                'packageRollout': {'isPackageRollout': 'yes'},
              },
            },
          ),
        ),
        violation('expected boolean'),
      );
    });

    test('token request has the documented form fields', () {
      ShipHttpRequest token(String form) => ShipHttpRequest(
        method: 'POST',
        uri: Uri.parse('https://login.microsoftonline.com/t/oauth2/token'),
        headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
        bodyBytes: Uint8List.fromList(utf8.encode(form)),
      );
      const ok =
          'grant_type=client_credentials&client_id=c&client_secret=s'
          '&resource=https%3A%2F%2Fmanage.devcenter.microsoft.com';
      contract.checkRequest(token(ok));
      expect(
        () => contract.checkRequest(
          token(ok.replaceAll('manage.devcenter', 'api.store')),
        ),
        violation('`resource` must be'),
      );
      expect(
        () => contract.checkRequest(token('$ok&scope=x')),
        violation('`scope` is not in the contract'),
      );
    });

    test('Put Blob needs x-ms-blob-type: BlockBlob and no bearer token', () {
      const headers = {'x-ms-blob-type': 'BlockBlob'};
      contract.checkRequest(_blob('PUT', _sas, [1], headers: headers));
      expect(
        () => contract.checkRequest(_blob('PUT', _sas, [1])),
        violation('missing required header x-ms-blob-type'),
      );
      expect(
        () => contract.checkRequest(
          _blob('PUT', _sas, [1], headers: {...headers, 'Authorization': 'B'}),
        ),
        violation('must not carry `Authorization`'),
      );
      expect(
        () => contract.checkRequest(
          _blob(
            'PUT',
            'https://x.blob.core.windows.net/c/b?sv=1',
            [1],
            headers: headers,
          ),
        ),
        violation('SAS query is missing `sig`'),
      );
    });

    test('Put Block needs a Base64 blockid of equal length per blob', () {
      ShipHttpRequest block(String id) =>
          _blob('PUT', '$_sas&comp=block&blockid=$id', [1]);
      contract.checkRequest(block('MDAwMDAwMDA%3D'));
      expect(
        () => contract.checkRequest(block('MDAwMDAwMDA=')),
        violation('must be URL-encoded'),
      );
      expect(
        () => contract.checkRequest(block('MDAw')),
        violation('length differs'),
      );
      expect(
        () => contract.checkRequest(
          _blob('PUT', '$_sas&comp=block', [1]),
        ),
        violation('missing required query parameter `blockid`'),
      );
    });

    test('Put Block List only lists blocks that were put', () {
      contract.checkRequest(
        _blob('PUT', '$_sas&comp=block&blockid=QQ%3D%3D', [1]),
      );
      ShipHttpRequest list(String xml) =>
          _blob('PUT', '$_sas&comp=blocklist', utf8.encode(xml));
      contract.checkRequest(
        list(
          '<?xml version="1.0"?><BlockList><Latest>QQ==</Latest></BlockList>',
        ),
      );
      expect(
        () => contract.checkRequest(
          list(
            '<BlockList><Latest>QQ==</Latest><Latest>Qg==</Latest></BlockList>',
          ),
        ),
        violation('never sent by Put Block'),
      );
      expect(
        () => contract.checkRequest(
          list('<BlockList><Block>QQ==</Block></BlockList>'),
        ),
        violation('<Block> is not a block list element'),
      );
    });

    test('commit needs the uploaded ZIP to hold every PendingUpload file', () {
      const update = '$_api/9A/submissions/1';
      const commit = '$_api/9A/submissions/1/commit';
      contract.checkRequest(
        _store(
          'PUT',
          update,
          body: {
            'applicationPackages': [_package()],
          },
        ),
      );
      expect(
        () => contract.checkRequest(_store('POST', commit)),
        violation('commit before the package ZIP was uploaded'),
      );
    });
  });

  group('responses', () {
    ShipHttpRequest statusRequest() =>
        _store('GET', '$_api/9A/submissions/1/status');

    test('status values Microsoft does not define are refused', () {
      contract.checkResponse(
        'getSubmissionStatus',
        statusRequest(),
        _json(200, const {'status': 'CommitStarted'}),
      );
      expect(
        () => contract.checkResponse(
          'getSubmissionStatus',
          statusRequest(),
          _json(200, const {'status': 'Committed'}),
        ),
        violation('`Committed` is not a documented submissionStatus'),
      );
    });

    test('fields Microsoft does not define are refused', () {
      expect(
        () => contract.checkResponse(
          'getSubmissionStatus',
          statusRequest(),
          _json(200, const {'status': 'Published', 'state': 'x'}),
        ),
        violation('state: field is not defined'),
      );
      expect(
        () => contract.checkResponse(
          'getSubmissionStatus',
          statusRequest(),
          _json(200, const {
            'status': 'Published',
            'statusDetails': {
              'errors': [
                {'message': 'x'},
              ],
            },
          }),
        ),
        violation('message: field is not defined'),
      );
    });

    test('delete answers with an empty body, blobs answer 201', () {
      expect(
        () => contract.checkResponse(
          'deleteSubmission',
          _store('DELETE', '$_api/9A/submissions/1'),
          _json(200, const {}),
        ),
        violation('documented response body is empty'),
      );
      expect(
        () => contract.checkResponse(
          'putBlob',
          _blob('PUT', _sas, [1]),
          ShipHttpResponse(statusCode: 200),
        ),
        violation('not a documented success status'),
      );
    });

    test('the token response carries expires_in as a string', () {
      final request = ShipHttpRequest(
        method: 'POST',
        uri: Uri.parse('https://login.microsoftonline.com/t/oauth2/token'),
      );
      contract.checkResponse(
        'token',
        request,
        _json(200, const {'access_token': 'a', 'expires_in': '3599'}),
      );
      expect(
        () => contract.checkResponse(
          'token',
          request,
          _json(200, const {'access_token': 'a', 'expires_in': 3599}),
        ),
        violation('expected string-number'),
      );
    });

    test('undocumented error statuses are refused', () {
      expect(
        () => contract.checkResponse(
          'getSubmissionStatus',
          statusRequest(),
          _json(400, const {}),
        ),
        violation('error status 400 is not documented'),
      );
      contract.checkResponse(
        'getSubmissionStatus',
        statusRequest(),
        _json(404, const {}),
      );
    });
  });

  test('a ZIP missing the PendingUpload file fails at commit', () async {
    final zip = writeZipBytes([
      ZipEntry(name: 'other.msix', bytes: Uint8List.fromList([1])),
    ]);
    final wrapped = contract.wrap(
      (_) async => ShipHttpResponse(statusCode: 201),
    );
    await wrapped(
      _store(
        'PUT',
        '$_api/9A/submissions/1',
        body: {
          'applicationPackages': [_package()],
        },
      ),
    );
    await wrapped(
      ShipHttpRequest(
        method: 'PUT',
        uri: Uri.parse(_sas),
        headers: const {'x-ms-blob-type': 'BlockBlob'},
        bodyStream: Stream<List<int>>.value(zip),
        contentLength: zip.length,
      ),
    );
    await expectLater(
      wrapped(_store('POST', '$_api/9A/submissions/1/commit')),
      throwsA(
        isA<TestFailure>().having(
          (e) => e.message,
          'message',
          contains('`a.msix` is not in the uploaded ZIP'),
        ),
      ),
    );
  });
}
