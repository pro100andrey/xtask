// The Play contract check must bite: each case below is a request or a fake
// answer that differs from the discovery document in one way, and must be
// refused. A check that cannot fail would make the Play tests prove nothing.
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xtask_ship/src/common/http_transport.dart';

import 'play_contract.dart';

const _base = 'https://androidpublisher.googleapis.com';
const _edit = '/androidpublisher/v3/applications/com.example.app/edits/e1';

ShipHttpRequest _json(
  String method,
  String path,
  Object? body, {
  Map<String, String>? query,
}) {
  final bytes = Uint8List.fromList(utf8.encode(jsonEncode(body)));
  return ShipHttpRequest(
    method: method,
    uri: Uri.parse('$_base$path').replace(queryParameters: query),
    headers: const {
      'Authorization': 'Bearer t',
      'Content-Type': 'application/json',
    },
    bodyBytes: bytes,
    contentLength: bytes.length,
  );
}

ShipHttpRequest _empty(
  String method,
  String path, {
  Map<String, String>? query,
  Map<String, String> headers = const {},
}) => ShipHttpRequest(
  method: method,
  uri: Uri.parse('$_base$path').replace(queryParameters: query),
  headers: {'Authorization': 'Bearer t', ...headers},
  bodyBytes: Uint8List(0),
  contentLength: 0,
);

ShipHttpResponse _answer(Object? body) => ShipHttpResponse(
  statusCode: 200,
  headers: const {'content-type': 'application/json'},
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

Object? _release([Map<String, Object?> extra = const {}]) => {
  'track': 'production',
  'releases': [
    {
      'versionCodes': ['42'],
      'status': 'completed',
      ...extra,
    },
  ],
};

void main() {
  late PlayContract contract;
  setUp(() => contract = PlayContract.load());

  void refuses(String why, void Function() body, Matcher message) {
    test('refuses $why', () {
      expect(
        body,
        throwsA(
          isA<PlayContractViolation>().having(
            (e) => e.message,
            'message',
            message,
          ),
        ),
      );
    });
  }

  void accepts(String why, void Function() body) {
    test('accepts $why', body);
  }

  group('requests', () {
    accepts(
      'the track update the package sends',
      () => contract.checkRequest(
        _json('PUT', '$_edit/tracks/production', _release()),
      ),
    );
    accepts(
      'a form-factor track with a colon',
      () => contract.checkRequest(
        _json('PUT', '$_edit/tracks/wear:production', _release()),
      ),
    );
    refuses(
      'an unknown path',
      () => contract.checkRequest(_empty('POST', '$_edit:publish')),
      contains('no method'),
    );
    refuses(
      'a known path with the wrong HTTP method',
      () => contract.checkRequest(_empty('GET', '$_edit:commit')),
      contains('no method'),
    );
    refuses(
      'a release field the schema lacks',
      () => contract.checkRequest(
        _json('PUT', '$_edit/tracks/production', _release({'rollout': 0.2})),
      ),
      contains('no field `rollout`'),
    );
    refuses(
      'a status outside the enum',
      () => contract.checkRequest(
        _json(
          'PUT',
          '$_edit/tracks/production',
          _release({'status': 'rolledOut'}),
        ),
      ),
      contains('is not one of'),
    );
    refuses(
      'a version code sent as a number (int64 is a string)',
      () => contract.checkRequest(
        _json('PUT', '$_edit/tracks/production', {
          'track': 'production',
          'releases': [
            {
              'versionCodes': [42],
            },
          ],
        }),
      ),
      contains('must be a string'),
    );
    refuses(
      'a release note field the schema lacks',
      () => contract.checkRequest(
        _json(
          'PUT',
          '$_edit/tracks/production',
          _release({
            'releaseNotes': [
              {'locale': 'en-US', 'text': 'x'},
            ],
          }),
        ),
      ),
      contains('no field `locale`'),
    );
    refuses(
      'a body on :validate',
      () => contract.checkRequest(_json('POST', '$_edit:validate', {'a': 1})),
      contains('takes no request body'),
    );
    refuses(
      'a missing track body',
      () => contract.checkRequest(_empty('PUT', '$_edit/tracks/production')),
      contains('needs a `Track` body'),
    );
    accepts(
      'changesNotSentForReview=true on :commit',
      () => contract.checkRequest(
        _empty(
          'POST',
          '$_edit:commit',
          query: {'changesNotSentForReview': 'true'},
        ),
      ),
    );
    refuses(
      'an unknown query parameter on :commit',
      () => contract.checkRequest(
        _empty('POST', '$_edit:commit', query: {'changesNotSent': 'true'}),
      ),
      contains('unknown query parameter'),
    );
    refuses(
      'a non-boolean changesNotSentForReview',
      () => contract.checkRequest(
        _empty(
          'POST',
          '$_edit:commit',
          query: {'changesNotSentForReview': 'yes'},
        ),
      ),
      contains('not a boolean'),
    );
    refuses(
      'a changesInReviewBehavior outside the enum',
      () => contract.checkRequest(
        _empty(
          'POST',
          '$_edit:commit',
          query: {'changesInReviewBehavior': 'x'},
        ),
      ),
      contains('is not one of'),
    );
    refuses(
      'a missing bearer token',
      () => contract.checkRequest(
        ShipHttpRequest(
          method: 'POST',
          uri: Uri.parse('$_base$_edit:commit'),
          bodyBytes: Uint8List(0),
        ),
      ),
      contains('Authorization'),
    );
  });

  group('uploads', () {
    const bundles = '/upload$_edit/bundles';
    final good = {
      'X-Upload-Content-Type': 'application/octet-stream',
      'X-Upload-Content-Length': '10',
    };
    accepts(
      'the resumable initiation the package sends',
      () => contract.checkRequest(
        _empty(
          'POST',
          bundles,
          query: {'uploadType': 'resumable'},
          headers: good,
        ),
      ),
    );
    refuses(
      'an upload without uploadType=resumable',
      () => contract.checkRequest(_empty('POST', bundles, headers: good)),
      contains('uploadType=resumable'),
    );
    refuses(
      'an initiation with a content type the method does not accept',
      () => contract.checkRequest(
        _empty(
          'POST',
          bundles,
          query: {'uploadType': 'resumable'},
          headers: {...good, 'X-Upload-Content-Type': 'application/zip'},
        ),
      ),
      contains('X-Upload-Content-Type'),
    );
    refuses(
      'an initiation without X-Upload-Content-Length',
      () => contract.checkRequest(
        _empty(
          'POST',
          bundles,
          query: {'uploadType': 'resumable'},
          headers: {'X-Upload-Content-Type': 'application/octet-stream'},
        ),
      ),
      contains('X-Upload-Content-Length'),
    );
    refuses(
      'an upload over the documented maxSize',
      () => contract.checkRequest(
        _empty(
          'POST',
          bundles,
          query: {'uploadType': 'resumable'},
          headers: {...good, 'X-Upload-Content-Length': '53687091201'},
        ),
      ),
      contains('maxSize'),
    );
    refuses(
      'a deobfuscation type outside the enum',
      () => contract.checkRequest(
        _empty(
          'POST',
          '/upload$_edit/apks/42/deobfuscationFiles/mapping',
          query: {'uploadType': 'resumable'},
          headers: good,
        ),
      ),
      contains('is not one of'),
    );
    refuses(
      'a non-integer apkVersionCode',
      () => contract.checkRequest(
        _empty(
          'POST',
          '/upload$_edit/apks/abc/deobfuscationFiles/proguard',
          query: {'uploadType': 'resumable'},
          headers: good,
        ),
      ),
      contains('not an integer'),
    );
    refuses(
      'a session PUT that sends another length than declared',
      () {
        final init = contract.checkRequest(
          _empty(
            'POST',
            bundles,
            query: {'uploadType': 'resumable'},
            headers: good,
          ),
        );
        contract
          ..checkResponse(
            init,
            ShipHttpResponse(
              statusCode: 200,
              headers: const {'location': 'https://x.googleapis.com/s?id=1'},
            ),
          )
          ..checkRequest(
            ShipHttpRequest(
              method: 'PUT',
              uri: Uri.parse('https://x.googleapis.com/s?id=1'),
              headers: const {'Content-Type': 'application/octet-stream'},
              contentLength: 11,
            ),
          );
      },
      contains('declared'),
    );
    refuses(
      'an initiation answer without a Location',
      () {
        final init = contract.checkRequest(
          _empty(
            'POST',
            bundles,
            query: {'uploadType': 'resumable'},
            headers: good,
          ),
        );
        contract.checkResponse(init, ShipHttpResponse(statusCode: 200));
      },
      contains('Location'),
    );
  });

  group('fake responses', () {
    void answer(ShipHttpRequest request, Object? body) =>
        contract.checkResponse(contract.checkRequest(request), _answer(body));

    test('accept a documented Track and AppEdit', () {
      answer(_json('PUT', '$_edit/tracks/production', _release()), _release());
      answer(_json('POST', '/androidpublisher/v3/applications/a.b/edits', {}), {
        'id': 'e1',
        'expiryTimeSeconds': '1',
      });
    });
    test('refuse a field Google does not define on Track', () {
      expect(
        () => answer(
          _json('PUT', '$_edit/tracks/production', _release()),
          {'id': 'e1'},
        ),
        throwsA(isA<PlayContractViolation>()),
      );
    });
    test('refuse a string versionCode on Bundle (int32 is a number)', () {
      final init = contract.checkRequest(
        _empty(
          'POST',
          '/upload$_edit/bundles',
          query: {'uploadType': 'resumable'},
          headers: {
            'X-Upload-Content-Type': 'application/octet-stream',
            'X-Upload-Content-Length': '1',
          },
        ),
      );
      contract.checkResponse(
        init,
        ShipHttpResponse(
          statusCode: 200,
          headers: const {'location': 'https://x.googleapis.com/s?id=2'},
        ),
      );
      final put = contract.checkRequest(
        ShipHttpRequest(
          method: 'PUT',
          uri: Uri.parse('https://x.googleapis.com/s?id=2'),
          headers: const {'Content-Type': 'application/octet-stream'},
          contentLength: 1,
        ),
      );
      expect(
        () => contract.checkResponse(put, _answer({'versionCode': '77'})),
        throwsA(isA<PlayContractViolation>()),
      );
    });
    test('refuse a body on DELETE edit', () {
      expect(
        () => answer(_empty('DELETE', _edit), {'deleted': true}),
        throwsA(isA<PlayContractViolation>()),
      );
    });
  });
}
