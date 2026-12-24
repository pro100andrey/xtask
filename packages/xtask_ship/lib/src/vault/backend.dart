/// Where the encrypted files of a vault are kept.
library;

import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import 'paths.dart';

/// Persistence seam for encrypted vault blobs.
abstract interface class VaultBackend {
  /// Reads encrypted bytes stored at [relativePath], or `null` if absent.
  Future<Uint8List?> readEncrypted(String relativePath);

  /// Stores encrypted [bytes] at [relativePath], creating parent directories as
  /// needed.
  Future<void> writeEncrypted(String relativePath, Uint8List bytes);

  /// Deletes the encrypted entry at [relativePath] if present.
  Future<void> delete(String relativePath);

  /// Lists sorted POSIX relative paths currently stored in the backend,
  /// optionally filtered by [prefix].
  Future<List<String>> listPaths({String? prefix});

  /// Commits and pushes staged vault mutations with commit [message].
  Future<void> commitAndPush(String message);
}

/// In-memory [VaultBackend] implementation for offline tests and tooling.
final class MemoryVaultBackend implements VaultBackend {
  /// Creates a [MemoryVaultBackend], optionally pre-populated with encrypted
  /// [initialEntries] and/or locked into [readonly] mode.
  MemoryVaultBackend({
    Map<String, Uint8List>? initialEntries,
    this.readonly = false,
  }) {
    if (initialEntries != null) {
      for (final MapEntry(:key, :value) in initialEntries.entries) {
        final safe = validateVaultRelativePath(key);
        _entries[safe] = Uint8List.fromList(value);
      }
    }
  }

  final _entries = <String, Uint8List>{};
  final _commits = <String>[];

  /// Whether mutating operations (`writeEncrypted`, `delete`, `commitAndPush`)
  /// are refused.
  final bool readonly;

  /// Commit messages recorded by [commitAndPush], in chronological order.
  List<String> get commits => List.unmodifiable(_commits);

  /// Unmodifiable snapshot of stored encrypted blobs keyed by relative path.
  Map<String, Uint8List> get entries => Map.unmodifiable({
    for (final MapEntry(:key, :value) in _entries.entries)
      key: Uint8List.fromList(value),
  });

  @override
  Future<Uint8List?> readEncrypted(String relativePath) async {
    final safe = validateVaultRelativePath(relativePath);
    final stored = _entries[safe];
    return stored == null ? null : Uint8List.fromList(stored);
  }

  @override
  Future<void> writeEncrypted(String relativePath, Uint8List bytes) async {
    if (readonly) {
      throw const ShipException(
        'refusing to write to readonly certificate vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    final safe = validateVaultRelativePath(relativePath);
    _entries[safe] = Uint8List.fromList(bytes);
  }

  @override
  Future<void> delete(String relativePath) async {
    if (readonly) {
      throw const ShipException(
        'refusing to delete from readonly certificate vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    final safe = validateVaultRelativePath(relativePath);
    _entries.remove(safe);
  }

  @override
  Future<List<String>> listPaths({String? prefix}) async {
    final safePrefix = validateVaultPrefix(prefix);
    final matches = <String>[
      for (final key in _entries.keys)
        if (safePrefix == null || matchesPrefix(key, safePrefix)) key,
    ]..sort();
    return matches;
  }

  @override
  Future<void> commitAndPush(String message) async {
    if (readonly) {
      throw const ShipException(
        'refusing to commit and push to readonly certificate vault',
        exitCode: ExitCode.invalidFile,
      );
    }
    if (message.trim().isEmpty) {
      throw ArgumentError.value(message, 'message', 'must not be empty');
    }
    _commits.add(message);
  }
}
