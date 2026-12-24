/// Injectable host operating system and environment abstraction.
///
/// Allows macOS, Windows, and Linux verbs and helpers in `xtask_ship` to be
/// unit-tested deterministically on any host without reading `Platform`
/// globals directly.
library;

import 'dart:io' show Platform;

/// The host operating system and environment as observed by `xtask_ship`.
final class ShipHost {
  const ShipHost._({
    required this.isMacOS,
    required this.isWindows,
    required this.isLinux,
    required this.environment,
  });

  /// Captures the current machine's operating system and environment.
  factory ShipHost.current() => ShipHost._(
    isMacOS: Platform.isMacOS,
    isWindows: Platform.isWindows,
    isLinux: Platform.isLinux,
    environment: Map.unmodifiable(Platform.environment),
  );

  /// Builds a synthetic host for tests.
  ///
  /// At most one of [isMacOS], [isWindows], or [isLinux] may be `true`. When
  /// none is specified, defaults to Linux (`isLinux: true`).
  factory ShipHost.fake({
    bool isMacOS = false,
    bool isWindows = false,
    bool isLinux = false,
    Map<String, String> environment = const {},
  }) {
    final selected =
        (isMacOS ? 1 : 0) + (isWindows ? 1 : 0) + (isLinux ? 1 : 0);
    if (selected > 1) {
      throw ArgumentError(
        'at most one of isMacOS, isWindows, or isLinux may be true',
      );
    }
    return ShipHost._(
      isMacOS: isMacOS,
      isWindows: isWindows,
      isLinux: selected == 0 || isLinux,
      environment: Map.unmodifiable(environment),
    );
  }

  /// Whether the host runs macOS.
  final bool isMacOS;

  /// Whether the host runs Windows.
  final bool isWindows;

  /// Whether the host runs Linux.
  final bool isLinux;

  /// Whether the host uses POSIX semantics (everything other than Windows).
  bool get isPosix => !isWindows;

  /// The host's environment variables.
  final Map<String, String> environment;

  /// Short lowercase operating system identifier (`macos`, `windows`, `linux`,
  /// or `unknown`).
  String get operatingSystem {
    if (isMacOS) {
      return 'macos';
    }
    if (isWindows) {
      return 'windows';
    }
    if (isLinux) {
      return 'linux';
    }
    return 'unknown';
  }

  /// Looks up [name] in [env] (defaulting to [environment]), matching
  /// case-insensitively on Windows and case-sensitively on POSIX hosts.
  String? envValue(String name, {Map<String, String>? env}) {
    final map = env ?? environment;
    if (map[name] case final exact?) {
      return exact;
    }
    if (!isWindows) {
      return null;
    }
    final target = name.toUpperCase();
    for (final MapEntry(:key, :value) in map.entries) {
      if (key.toUpperCase() == target) {
        return value;
      }
    }
    return null;
  }
}
