import 'dart:io' show Platform;

import 'package:test/test.dart';
import 'package:xtask_ship/src/common/platform.dart';

void main() {
  group('ShipHost', () {
    test('current() reflects dart:io Platform flags and environment', () {
      final host = ShipHost.current();
      expect(host.isMacOS, Platform.isMacOS);
      expect(host.isWindows, Platform.isWindows);
      expect(host.isLinux, Platform.isLinux);
      expect(host.isPosix, !Platform.isWindows);
      expect(
        () => host.environment['XTASK_SHIP_TEST'] = '1',
        throwsUnsupportedError,
      );
    });

    test('fake() defaults to Linux when no platform flag is set', () {
      final host = ShipHost.fake();
      expect(host.isLinux, isTrue);
      expect(host.isMacOS, isFalse);
      expect(host.isWindows, isFalse);
      expect(host.isPosix, isTrue);
      expect(host.operatingSystem, 'linux');
      expect(host.environment, isEmpty);
    });

    test('fake() supports macOS and Windows flags', () {
      final mac = ShipHost.fake(isMacOS: true);
      expect(mac.isMacOS, isTrue);
      expect(mac.isLinux, isFalse);
      expect(mac.isWindows, isFalse);
      expect(mac.isPosix, isTrue);
      expect(mac.operatingSystem, 'macos');

      final win = ShipHost.fake(isWindows: true);
      expect(win.isWindows, isTrue);
      expect(win.isLinux, isFalse);
      expect(win.isMacOS, isFalse);
      expect(win.isPosix, isFalse);
      expect(win.operatingSystem, 'windows');
    });

    test('fake() rejects multiple OS flags enabled simultaneously', () {
      expect(
        () => ShipHost.fake(isMacOS: true, isWindows: true),
        throwsArgumentError,
      );
      expect(
        () => ShipHost.fake(isLinux: true, isMacOS: true),
        throwsArgumentError,
      );
      expect(
        () => ShipHost.fake(isLinux: true, isWindows: true),
        throwsArgumentError,
      );
    });

    test('envValue() is case-sensitive on POSIX and case-insensitive on '
        'Windows', () {
      final linux = ShipHost.fake(
        isLinux: true,
        environment: {'Api_Key': 'secret-1'},
      );
      expect(linux.envValue('Api_Key'), 'secret-1');
      expect(linux.envValue('API_KEY'), isNull);

      final mac = ShipHost.fake(
        isMacOS: true,
        environment: {'Api_Key': 'secret-2'},
      );
      expect(mac.envValue('Api_Key'), 'secret-2');
      expect(mac.envValue('api_key'), isNull);

      final win = ShipHost.fake(
        isWindows: true,
        environment: {'Api_Key': 'secret-3'},
      );
      expect(win.envValue('Api_Key'), 'secret-3');
      expect(win.envValue('API_KEY'), 'secret-3');
      expect(win.envValue('api_key'), 'secret-3');
      expect(win.envValue('MISSING'), isNull);

      expect(
        win.envValue('API_KEY', env: {'api_key': 'override'}),
        'override',
      );
    });
  });
}
