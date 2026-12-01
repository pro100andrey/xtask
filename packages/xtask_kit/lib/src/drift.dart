/// File snapshot hashing and drift detection with pure-Dart FIPS 180-4 SHA-256.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import 'paths.dart';

const _k = <int>[
  0x428a2f98,
  0x71374491,
  0xb5c0fbcf,
  0xe9b5dba5,
  0x3956c25b,
  0x59f111f1,
  0x923f82a4,
  0xab1c5ed5,
  0xd807aa98,
  0x12835b01,
  0x243185be,
  0x550c7dc3,
  0x72be5d74,
  0x80deb1fe,
  0x9bdc06a7,
  0xc19bf174,
  0xe49b69c1,
  0xefbe4786,
  0x0fc19dc6,
  0x240ca1cc,
  0x2de92c6f,
  0x4a7484aa,
  0x5cb0a9dc,
  0x76f988da,
  0x983e5152,
  0xa831c66d,
  0xb00327c8,
  0xbf597fc7,
  0xc6e00bf3,
  0xd5a79147,
  0x06ca6351,
  0x14292967,
  0x27b70a85,
  0x2e1b2138,
  0x4d2c6dfc,
  0x53380d13,
  0x650a7354,
  0x766a0abb,
  0x81c2c92e,
  0x92722c85,
  0xa2bfe8a1,
  0xa81a664b,
  0xc24b8b70,
  0xc76c51a3,
  0xd192e819,
  0xd6990624,
  0xf40e3585,
  0x106aa070,
  0x19a4c116,
  0x1e376c08,
  0x2748774c,
  0x34b0bcb5,
  0x391c0cb3,
  0x4ed8aa4a,
  0x5b9cca4f,
  0x682e6ff3,
  0x748f82ee,
  0x78a5636f,
  0x84c87814,
  0x8cc70208,
  0x90befffa,
  0xa4506ceb,
  0xbef9a3f7,
  0xc67178f2,
];

const _h0 = <int>[
  0x6a09e667,
  0xbb67ae85,
  0x3c6ef372,
  0xa54ff53a,
  0x510e527f,
  0x9b05688c,
  0x1f83d9ab,
  0x5be0cd19,
];

int _rotr(int x, int n) =>
    ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);

/// Incremental FIPS 180-4 SHA-256 hasher processing data in O(1) memory.
final class _Sha256Hasher {
  _Sha256Hasher() : _state = Uint32List.fromList(_h0);

  final Uint32List _state;
  final _w = Uint32List(64);
  final _block = Uint8List(64);
  var _blockLen = 0;
  var _totalBytes = 0;

  void add(List<int> bytes) {
    final len = bytes.length;
    if (len == 0) {
      return;
    }
    _totalBytes += len;
    var offset = 0;
    if (_blockLen > 0) {
      while (_blockLen < 64 && offset < len) {
        _block[_blockLen++] = bytes[offset++] & 0xff;
      }
      if (_blockLen == 64) {
        _compress(_block, 0);
        _blockLen = 0;
      }
    }
    while (offset + 64 <= len) {
      _compress(bytes, offset);
      offset += 64;
    }
    while (offset < len) {
      _block[_blockLen++] = bytes[offset++] & 0xff;
    }
  }

  void _compress(List<int> source, int offset) {
    final w = _w;
    for (var i = 0; i < 16; i++) {
      final j = offset + i * 4;
      w[i] =
          (((source[j] & 0xff) << 24) |
              ((source[j + 1] & 0xff) << 16) |
              ((source[j + 2] & 0xff) << 8) |
              (source[j + 3] & 0xff)) &
          0xffffffff;
    }
    for (var i = 16; i < 64; i++) {
      final w15 = w[i - 15];
      final w2 = w[i - 2];
      final s0 = _rotr(w15, 7) ^ _rotr(w15, 18) ^ (w15 >>> 3);
      final s1 = _rotr(w2, 17) ^ _rotr(w2, 19) ^ (w2 >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = _state[0];
    var b = _state[1];
    var c = _state[2];
    var d = _state[3];
    var e = _state[4];
    var f = _state[5];
    var g = _state[6];
    var h = _state[7];

    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + _k[i] + w[i]) & 0xffffffff;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    _state[0] = (_state[0] + a) & 0xffffffff;
    _state[1] = (_state[1] + b) & 0xffffffff;
    _state[2] = (_state[2] + c) & 0xffffffff;
    _state[3] = (_state[3] + d) & 0xffffffff;
    _state[4] = (_state[4] + e) & 0xffffffff;
    _state[5] = (_state[5] + f) & 0xffffffff;
    _state[6] = (_state[6] + g) & 0xffffffff;
    _state[7] = (_state[7] + h) & 0xffffffff;
  }

  Uint8List close() {
    _block[_blockLen++] = 0x80;
    if (_blockLen > 56) {
      for (var i = _blockLen; i < 64; i++) {
        _block[i] = 0;
      }
      _compress(_block, 0);
      _blockLen = 0;
    }
    for (var i = _blockLen; i < 56; i++) {
      _block[i] = 0;
    }
    final bitLength = _totalBytes * 8;
    final highBits = bitLength ~/ 0x100000000;
    final lowBits = bitLength & 0xffffffff;
    _block[56] = (highBits >>> 24) & 0xff;
    _block[57] = (highBits >>> 16) & 0xff;
    _block[58] = (highBits >>> 8) & 0xff;
    _block[59] = highBits & 0xff;
    _block[60] = (lowBits >>> 24) & 0xff;
    _block[61] = (lowBits >>> 16) & 0xff;
    _block[62] = (lowBits >>> 8) & 0xff;
    _block[63] = lowBits & 0xff;
    _compress(_block, 0);

    final digest = Uint8List(32);
    for (var i = 0; i < 8; i++) {
      final word = _state[i];
      final j = i * 4;
      digest[j] = (word >>> 24) & 0xff;
      digest[j + 1] = (word >>> 16) & 0xff;
      digest[j + 2] = (word >>> 8) & 0xff;
      digest[j + 3] = word & 0xff;
    }
    return digest;
  }
}

/// Computes the FIPS 180-4 SHA-256 digest of [bytes].
Uint8List sha256Bytes(List<int> bytes) => (_Sha256Hasher()..add(bytes)).close();

String _hexDigest(Uint8List digest) {
  final out = StringBuffer();
  for (final byte in digest) {
    out.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return out.toString();
}

/// Computes the lowercase hex SHA-256 digest of [bytes].
String sha256Hex(List<int> bytes) => _hexDigest(sha256Bytes(bytes));

String _sha256FileHex(File file) {
  final hasher = _Sha256Hasher();
  final raf = file.openSync();
  try {
    const chunkSize = 64 * 1024;
    while (true) {
      final chunk = raf.readSync(chunkSize);
      if (chunk.isEmpty) {
        break;
      }
      hasher.add(chunk);
    }
  } finally {
    raf.closeSync();
  }
  return _hexDigest(hasher.close());
}

/// Immutable map of POSIX relative paths to SHA-256 hex digests.
final class FileSnapshot {
  FileSnapshot(Map<String, String> hashes)
    : hashes = Map.unmodifiable(
        Map.fromEntries(
          hashes.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
        ),
      );

  /// Sorted unmodifiable mapping from relative file path to SHA-256 hex digest.
  final Map<String, String> hashes;
}

/// Difference between two [FileSnapshot]s.
final class SnapshotDiff {
  SnapshotDiff({
    required Iterable<String> added,
    required Iterable<String> removed,
    required Iterable<String> modified,
  }) : added = List.unmodifiable(added.toList()..sort()),
       removed = List.unmodifiable(removed.toList()..sort()),
       modified = List.unmodifiable(modified.toList()..sort());

  /// Relative paths present only in the after snapshot.
  final List<String> added;

  /// Relative paths present only in the before snapshot.
  final List<String> removed;

  /// Relative paths present in both snapshots with differing digests.
  final List<String> modified;

  /// Whether no files were added, removed, or modified.
  bool get isEmpty => added.isEmpty && removed.isEmpty && modified.isEmpty;

  /// Whether at least one file changed between snapshots.
  bool get hasChanges => !isEmpty;

  /// Human-readable summary lines describing every change.
  List<String> formatLines() => [
    for (final path in added) '+ $path (added)',
    for (final path in modified) '~ $path (modified)',
    for (final path in removed) '- $path (removed)',
  ];
}

/// Snapshots [paths] under [root] using SHA-256 file content hashes.
///
/// Rejects paths that escape [root] (absolute paths or `..` segments) and,
/// unless [followLinks] is true, refuses symbolic links; when [followLinks] is
/// true, symlink targets that escape [root] are still refused.
FileSnapshot snapshotFiles(
  Directory root,
  Iterable<String> paths, {
  bool followLinks = false,
}) {
  final canonicalRoot = _canonicalOrNearestAncestor(root.path);
  final hashes = <String, String>{};
  final activeDirs = <String>{};

  bool isInsideRoot(String target) =>
      p.equals(target, canonicalRoot) || p.isWithin(canonicalRoot, target);

  void checkLinkTarget(String linkPath) {
    final target = Link(linkPath).targetSync();
    final parentCanonical = _canonicalOrNearestAncestor(p.dirname(linkPath));
    final rawTarget = target.isEmpty
        ? linkPath
        : (p.isAbsolute(target) || p.windows.isAbsolute(target)
              ? target
              : p.join(parentCanonical, target));
    final resolvedTarget = _canonicalOrNearestAncestor(rawTarget);
    final resolvedLink = _canonicalOrNearestAncestor(linkPath);
    if (!isInsideRoot(resolvedTarget) || !isInsideRoot(resolvedLink)) {
      throw FileSystemException(
        'symbolic link escapes repository root',
        linkPath,
      );
    }
  }

  void ensureUnderRoot(String candidate) {
    final normalized = p.normalize(candidate);
    if (!p.equals(normalized, root.path) &&
        !p.isWithin(root.path, normalized)) {
      throw FileSystemException('path escapes repository root', candidate);
    }
    var current = normalized;
    while (!p.equals(current, root.path)) {
      final entityType = FileSystemEntity.typeSync(current, followLinks: false);
      if (entityType == FileSystemEntityType.link) {
        if (!followLinks) {
          throw FileSystemException(
            'symbolic link not permitted in snapshot',
            current,
          );
        }
        checkLinkTarget(current);
      }
      final parent = p.dirname(current);
      if (parent == current) {
        break;
      }
      current = parent;
    }
    if (followLinks &&
        FileSystemEntity.typeSync(normalized) !=
            FileSystemEntityType.notFound) {
      final canonical = _canonicalOrNearestAncestor(normalized);
      if (!isInsideRoot(canonical)) {
        throw FileSystemException(
          'symbolic link escapes repository root',
          candidate,
        );
      }
    }
  }

  void walk(String fullPath, String posixRel) {
    ensureUnderRoot(fullPath);
    final type = FileSystemEntity.typeSync(fullPath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return;
    }
    if (type == FileSystemEntityType.link) {
      if (!followLinks) {
        throw FileSystemException(
          'symbolic link not permitted in snapshot',
          fullPath,
        );
      }
      checkLinkTarget(fullPath);
      final resolved = _canonicalOrNearestAncestor(fullPath);
      if (!isInsideRoot(resolved)) {
        throw FileSystemException(
          'symbolic link escapes repository root',
          fullPath,
        );
      }
      final targetType = FileSystemEntity.typeSync(fullPath);
      if (targetType == FileSystemEntityType.file) {
        hashes[posixRel] = _sha256FileHex(File(fullPath));
      } else if (targetType == FileSystemEntityType.directory) {
        if (activeDirs.add(resolved)) {
          try {
            _walkDirectory(Directory(fullPath), posixRel, walk);
          } finally {
            activeDirs.remove(resolved);
          }
        }
      }
      return;
    }
    if (type == FileSystemEntityType.file) {
      hashes[posixRel] = _sha256FileHex(File(fullPath));
    } else if (type == FileSystemEntityType.directory) {
      final resolvedDir = _canonicalOrNearestAncestor(fullPath);
      if (!followLinks) {
        _walkDirectory(Directory(fullPath), posixRel, walk);
      } else if (activeDirs.add(resolvedDir)) {
        try {
          _walkDirectory(Directory(fullPath), posixRel, walk);
        } finally {
          activeDirs.remove(resolvedDir);
        }
      }
    }
  }

  for (final rawPath in paths) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('snapshot path must not be empty');
    }
    final normalized = normalizeRelativePosixPath(trimmed);
    if (normalized == null) {
      throw FileSystemException(
        'snapshot path must stay inside repository root',
        rawPath,
      );
    }
    final segments = p.posix.split(normalized);
    final joined = normalized == '.'
        ? root.path
        : p.join(root.path, p.joinAll(segments));
    walk(joined, normalized);
  }

  return FileSnapshot(hashes);
}

void _walkDirectory(
  Directory directory,
  String posixPrefix,
  void Function(String fullPath, String posixRel) visit,
) {
  final children = directory.listSync(followLinks: false)
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final child in children) {
    final name = p.basename(child.path);
    final rel = posixPrefix == '.' || posixPrefix.isEmpty
        ? name
        : '$posixPrefix/$name';
    visit(child.path, rel);
  }
}

String _canonicalOrNearestAncestor(String path) {
  var probe = p.normalize(path);
  final tail = <String>[];
  while (true) {
    try {
      final resolved = FileSystemEntity.isDirectorySync(probe)
          ? Directory(probe).resolveSymbolicLinksSync()
          : File(probe).resolveSymbolicLinksSync();
      return tail.isEmpty
          ? resolved
          : p.normalize(p.joinAll([resolved, ...tail.reversed]));
    } on FileSystemException {
      final parent = p.dirname(probe);
      if (parent == probe) {
        return p.canonicalize(path);
      }
      tail.add(p.basename(probe));
      probe = parent;
    }
  }
}

/// Computes added, removed, and modified files between [before] and [after].
SnapshotDiff diffSnapshots(FileSnapshot before, FileSnapshot after) {
  final added = <String>[];
  final removed = <String>[];
  final modified = <String>[];

  for (final entry in after.hashes.entries) {
    final prev = before.hashes[entry.key];
    if (prev == null) {
      added.add(entry.key);
    } else if (prev != entry.value) {
      modified.add(entry.key);
    }
  }
  for (final key in before.hashes.keys) {
    if (!after.hashes.containsKey(key)) {
      removed.add(key);
    }
  }
  return SnapshotDiff(added: added, removed: removed, modified: modified);
}

/// Snapshots [paths], runs [action], and fails if [action] changed any tracked
/// file (printing each diff line and optional [hint]).
Future<int> assertFilesUnchanged(
  VerbContext context,
  Iterable<String> paths,
  Future<int> Function() action, {
  String? hint,
  bool followLinks = false,
}) async {
  final root = Directory(context.root);
  final pathList = paths.toList();
  final FileSnapshot before;
  try {
    before = snapshotFiles(root, pathList, followLinks: followLinks);
  } on FormatException catch (error) {
    context.log('$error');
    return ExitCode.invalidFile;
  } on FileSystemException catch (error) {
    context.log('$error');
    return ExitCode.invalidFile;
  }

  final code = await action();
  if (context.isInterrupted) {
    return ExitCode.taskFailed;
  }
  if (code != ExitCode.success) {
    return code;
  }

  final FileSnapshot after;
  try {
    after = snapshotFiles(root, pathList, followLinks: followLinks);
  } on FormatException catch (error) {
    context.log('$error');
    return ExitCode.taskFailed;
  } on FileSystemException catch (error) {
    context.log('$error');
    return ExitCode.taskFailed;
  }

  final diff = diffSnapshots(before, after);
  if (diff.isEmpty) {
    return ExitCode.success;
  }

  context.log('unexpected changes detected:');
  for (final line in diff.formatLines()) {
    context.log('  $line');
  }
  if (hint != null && hint.trim().isNotEmpty) {
    context.log(hint);
  }
  return ExitCode.taskFailed;
}
