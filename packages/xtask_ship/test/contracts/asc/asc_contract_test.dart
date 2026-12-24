import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xtask_ship/src/apple/provisioning.dart';
import 'package:xtask_ship/src/common/http_transport.dart';

import 'asc_contract.dart';

ShipHttpRequest _req(
  String method,
  String url, {
  Object? body,
}) => ShipHttpRequest(
  method: method,
  uri: Uri.parse('https://api.appstoreconnect.apple.com$url'),
  bodyBytes: body == null
      ? null
      : Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

ShipHttpResponse _res(Object? body, {int status = 200}) => ShipHttpResponse(
  statusCode: status,
  bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
);

void main() {
  final contract = AscContract.load();

  List<String> request(ShipHttpRequest r) {
    final out = <String>[];
    contract.checkRequest(r, out);
    return out;
  }

  List<String> response(ShipHttpRequest r, ShipHttpResponse res) {
    final out = <String>[];
    final op = contract.checkRequest(r, out);
    expect(op, isNotNull, reason: out.join('\n'));
    contract.checkResponse(op!, r, res, out);
    return out;
  }

  group('the checker rejects what Apple would', () {
    test('an unknown path, a wrong method, an unknown query parameter', () {
      expect(request(_req('GET', '/v1/appz')), [contains('no such path')]);
      expect(request(_req('DELETE', '/v1/apps')), [contains('not for DELETE')]);
      expect(request(_req('GET', '/v1/apps?filter%5Bbundle%5D=a')), [
        contains('unknown query parameter `filter[bundle]`'),
      ]);
      expect(request(_req('GET', '/apps')), [contains('no such path')]);
    });

    test('a filter or enum value that is not in the specification', () {
      final out = request(
        _req(
          'GET',
          '/v1/apps/1/appStoreVersions?filter%5BappVersionState%5D='
              'PREPARE_FOR_SUBMISSION,READY_FOR_SALE',
        ),
      );
      expect(out, [contains('READY_FOR_SALE')]);
      expect(
        request(_req('GET', '/v1/builds?limit=201')),
        [contains('exceeds the maximum 200')],
      );
    });

    test('a request body with attributes or relationships the schema lacks, '
        'or without the required ones', () {
      Map<String, Object?> create({
        Map<String, Object?>? attributes,
        Map<String, Object?>? relationships,
      }) => {
        'data': {
          'type': 'appStoreVersions',
          'attributes':
              attributes ?? {'platform': 'IOS', 'versionString': '1.0'},
          'relationships':
              relationships ??
              {
                'app': {
                  'data': {'type': 'apps', 'id': '1'},
                },
              },
        },
      };
      expect(
        request(_req('POST', '/v1/appStoreVersions', body: create())),
        isEmpty,
      );
      expect(
        request(
          _req(
            'POST',
            '/v1/appStoreVersions',
            body: create(
              attributes: {
                'platform': 'IOS',
                'versionString': '1.0',
                'appVersionState': 'PREPARE_FOR_SUBMISSION',
              },
            ),
          ),
        ),
        [contains('unknown property `appVersionState`')],
      );
      expect(
        request(
          _req(
            'POST',
            '/v1/appStoreVersions',
            body: create(attributes: {'platform': 'IOS'}),
          ),
        ),
        [contains('missing required property `versionString`')],
      );
      expect(
        request(
          _req(
            'POST',
            '/v1/appStoreVersions',
            body: create(
              attributes: {'platform': 'ANDROID', 'versionString': '1'},
            ),
          ),
        ),
        [contains('ANDROID')],
      );
      expect(
        request(
          _req(
            'POST',
            '/v1/appStoreVersions',
            body: create(relationships: {'build': <String, Object?>{}}),
          ),
        ),
        isNotEmpty,
      );
    });

    test('a fake response with an attribute or enum value Apple lacks, a '
        'status it does not send, or no type', () {
      final get = _req('GET', '/v1/builds');
      Map<String, Object?> builds(Map<String, Object?> resource) => {
        'data': [resource],
      };
      expect(
        response(
          get,
          _res(
            builds({
              'type': 'builds',
              'id': '1',
              'attributes': {'version': '1', 'processingState': 'VALID'},
            }),
          ),
        ),
        isEmpty,
      );
      expect(
        response(
          get,
          _res(
            builds({
              'type': 'builds',
              'id': '1',
              'attributes': {'processingState': 'READY'},
            }),
          ),
        ),
        [contains('READY')],
      );
      expect(
        response(
          get,
          _res(
            builds({
              'type': 'builds',
              'id': '1',
              'attributes': {'buildState': 'VALID'},
            }),
          ),
        ),
        [contains('unknown property `buildState`')],
      );
      expect(
        response(get, _res(builds({'id': '1'}))),
        [contains('missing required property `type`')],
      );
      expect(
        response(get, _res(builds({'type': 'builds', 'id': '1'}), status: 201)),
        [contains('status 201 is not documented')],
      );
      expect(
        response(
          _req(
            'POST',
            '/v1/builds/1/relationships/betaGroups',
            body: {
              'data': [
                {'type': 'betaGroups', 'id': '1'},
              ],
            },
          ),
          ShipHttpResponse(statusCode: 200),
        ),
        [contains('status 200 is not documented (spec: 204)')],
      );
    });

    test('error bodies must be Apple error objects', () {
      expect(
        response(
          _req('GET', '/v1/apps'),
          _res({
            'errors': [
              {
                'status': '403',
                'code': 'FORBIDDEN',
                'title': 't',
                'detail': 'd',
              },
            ],
          }, status: 403),
        ),
        isEmpty,
      );
      expect(
        response(
          _req('GET', '/v1/apps'),
          _res({
            'errors': [
              {'code': 'FORBIDDEN'},
            ],
          }, status: 403),
        ),
        isNotEmpty,
      );
    });

    test('the query of a link Apple issued is opaque', () {
      final out = <String>[];
      final links = <String>{};
      final r = _req('GET', '/v1/apps');
      contract
        ..collectLinks(
          _res({
            'data': <Object?>[],
            'links': {
              'next': 'https://api.appstoreconnect.apple.com/v1/apps?cursor=p2',
            },
          }),
          links,
        )
        ..checkRequest(
          _req('GET', '/v1/apps?cursor=p2'),
          out,
          issuedLinks: links,
        );
      expect(out, isEmpty);
      final other = <String>[];
      contract.checkRequest(_req('GET', '/v1/apps?cursor=p9'), other);
      expect(other, [contains('unknown query parameter `cursor`')]);
      expect(r.method, 'GET');
    });
  });

  group('the package enums against the specification', () {
    final schemas = contract.schemas;

    List<String> enumOf(String schema, String attribute) {
      final props =
          (schemas[schema]! as Map<String, Object?>)['properties']!
              as Map<String, Object?>;
      final attrs =
          (props['attributes']! as Map<String, Object?>)['properties']!
              as Map<String, Object?>;
      var spec = attrs[attribute]! as Map<String, Object?>;
      if (spec[r'$ref'] case final String ref) {
        spec = schemas[ref]! as Map<String, Object?>;
      }
      return [for (final v in spec['enum']! as List<Object?>) v! as String];
    }

    test("AppleCertificateType is exactly the specification's "
        'certificateType', () {
      expect(
        {for (final t in AppleCertificateType.values) t.apiValue},
        enumOf('Certificate', 'certificateType').toSet(),
      );
    });

    test("AppleProfileType is exactly the specification's profileType", () {
      expect(
        {for (final t in AppleProfileType.values) t.apiValue},
        enumOf('Profile', 'profileType').toSet(),
      );
    });

    test('AppleDevicePlatform values are ones Apple has for devices', () {
      expect(
        enumOf('Device', 'platform'),
        containsAll([for (final t in AppleDevicePlatform.values) t.apiValue]),
      );
    });

    // Attributes the package reads (lib/src/app_store/,
    // lib/src/apple/provisioning.dart): a field Apple never sends is a bug in
    // the code, whatever a fake answers.
    test('every attribute the package reads is one Apple sends', () {
      const reads = <String, List<String>>{
        'Build': [
          'version',
          'processingState',
          'usesNonExemptEncryption',
          'expired',
          'uploadedDate',
        ],
        'AppStoreVersion': [
          'versionString',
          'appVersionState',
          'appStoreState',
        ],
        'ReviewSubmission': ['state'],
        'BetaGroup': ['name'],
        'BetaBuildLocalization': ['locale', 'whatsNew'],
        'AppStoreVersionLocalization': ['locale', 'whatsNew'],
        'Certificate': [
          'certificateType',
          'name',
          'displayName',
          'serialNumber',
          'expirationDate',
          'certificateContent',
        ],
        'BundleId': ['identifier', 'name', 'platform'],
        'Device': ['name', 'udid', 'platform', 'status'],
        'Profile': [
          'name',
          'profileType',
          'profileState',
          'uuid',
          'expirationDate',
          'profileContent',
        ],
      };
      for (final MapEntry(key: schema, value: names) in reads.entries) {
        final props =
            (schemas[schema]! as Map<String, Object?>)['properties']!
                as Map<String, Object?>;
        final attrs =
            ((props['attributes']! as Map<String, Object?>)['properties']!
                    as Map<String, Object?>)
                .keys;
        expect(attrs, containsAll(names), reason: schema);
      }
    });

    test('the review-submission and phased-release states the package '
        "sends and compares are Apple's", () {
      expect(
        enumOf('ReviewSubmission', 'state'),
        containsAll([
          'READY_FOR_REVIEW',
          'WAITING_FOR_REVIEW',
          'IN_REVIEW',
          'UNRESOLVED_ISSUES',
        ]),
      );
      final phased =
          (schemas['PhasedReleaseState']! as Map<String, Object?>)['enum']!
              as List<Object?>;
      expect(phased, contains('INACTIVE'));
      final versionStates =
          (schemas['AppVersionState']! as Map<String, Object?>)['enum']!
              as List<Object?>;
      expect(
        versionStates,
        containsAll([
          'PREPARE_FOR_SUBMISSION',
          'DEVELOPER_REJECTED',
          'REJECTED',
          'METADATA_REJECTED',
          'INVALID_BINARY',
        ]),
      );
    });
  });
}
