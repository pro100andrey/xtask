/// File snapshot hashing and drift detection with pure-Dart FIPS 180-4 SHA-256.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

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

/// Computes the FIPS 180-4 SHA-256 digest of [bytes].
Uint8List sha256Bytes(List<int> bytes) {
  final bitLength = bytes.length * 8;
  final paddedLength = ((bytes.length + 9 + 63) ~/ 64) * 64;
  final padded = Uint8List(paddedLength);
  for (var i = 0; i < bytes.length; i++) {
    padded[i] = bytes[i] & 0xff;
  }
  padded[bytes.length] = 0x80;
  final highBits = bitLength ~/ 0x100000000;
  final lowBits = bitLength & 0xffffffff;
  final lenOffset = paddedLength - 8;
  padded[lenOffset] = (highBits >>> 24) & 0xff;
  padded[lenOffset + 1] = (highBits >>> 16) & 0xff;
  padded[lenOffset + 2] = (highBits >>> 8) & 0xff;
  padded[lenOffset + 3] = highBits & 0xff;
  padded[lenOffset + 4] = (lowBits >>> 24) & 0xff;
  padded[lenOffset + 5] = (lowBits >>> 16) & 0xff;
  padded[lenOffset + 6] = (lowBits >>> 8) & 0xff;
  padded[lenOffset + 7] = lowBits & 0xff;

  var h0 = _h0[0];
  var h1 = _h0[1];
  var h2 = _h0[2];
  var h3 = _h0[3];
  var h4 = _h0[4];
  var h5 = _h0[5];
  var h6 = _h0[6];
  var h7 = _h0[7];

  final w = Uint32List(64);
  for (var offset = 0; offset < paddedLength; offset += 64) {
    for (var i = 0; i < 16; i++) {
      final j = offset + i * 4;
      w[i] =
          ((padded[j] << 24) |
              (padded[j + 1] << 16) |
              (padded[j + 2] << 8) |
              padded[j + 3]) &
          0xffffffff;
    }
    for (var i = 16; i < 64; i++) {
      final w15 = w[i - 15];
      final w2 = w[i - 2];
      final s0 = _rotr(w15, 7) ^ _rotr(w15, 18) ^ (w15 >>> 3);
      final s1 = _rotr(w2, 17) ^ _rotr(w2, 19) ^ (w2 >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    var f = h5;
    var g = h6;
    var h = h7;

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

    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }

  final digest = Uint8List(32);
  final words = [h0, h1, h2, h3, h4, h5, h6, h7];
  for (var i = 0; i < 8; i++) {
    final word = words[i];
    final j = i * 4;
    digest[j] = (word >>> 24) & 0xff;
    digest[j + 1] = (word >>> 16) & 0xff;
    digest[j + 2] = (word >>> 8) & 0xff;
    digest[j + 3] = word & 0xff;
  }
  return digest;
}

/// Computes the lowercase hex SHA-256 digest of [bytes].
String sha256Hex(List<int> bytes) {
  final digest = sha256Bytes(bytes);
  final out = StringBuffer();
  for (final byte in digest) {
    out.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return out.toString();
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
  final canonicalRoot = _canonicalPath(root.path);
  final hashes = <String, String>{};

  final visitedDirs = <String>{};

  void checkLinkTarget(String linkPath) {
    final target = Link(linkPath).targetSync();
    final resolved = target.isEmpty
        ? _canonicalPath(linkPath)
        : p.isAbsolute(target) || p.windows.isAbsolute(target)
        ? _canonicalPath(target)
        : p.normalize(
            p.join(_canonicalPath(p.dirname(linkPath)), target),
          );
    if (!p.equals(resolved, canonicalRoot) &&
        !p.isWithin(canonicalRoot, resolved)) {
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
      final resolved = _canonicalPath(fullPath);
      if (!p.equals(resolved, canonicalRoot) &&
          !p.isWithin(canonicalRoot, resolved)) {
        throw FileSystemException(
          'symbolic link escapes repository root',
          fullPath,
        );
      }
      final targetType = FileSystemEntity.typeSync(fullPath);
      if (targetType == FileSystemEntityType.file) {
        hashes[posixRel] = sha256Hex(File(fullPath).readAsBytesSync());
      } else if (targetType == FileSystemEntityType.directory) {
        if (visitedDirs.add(resolved)) {
          _walkDirectory(Directory(fullPath), posixRel, walk);
        }
      }
      return;
    }
    if (type == FileSystemEntityType.file) {
      hashes[posixRel] = sha256Hex(File(fullPath).readAsBytesSync());
    } else if (type == FileSystemEntityType.directory) {
      final resolvedDir = _canonicalPath(fullPath);
      if (!followLinks || visitedDirs.add(resolvedDir)) {
        _walkDirectory(Directory(fullPath), posixRel, walk);
      }
    }
  }

  for (final rawPath in paths) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('snapshot path must not be empty');
    }
    if (trimmed.contains(r'\') ||
        p.isAbsolute(trimmed) ||
        p.windows.isAbsolute(trimmed) ||
        RegExp('^[A-Za-z]:').hasMatch(trimmed)) {
      throw FileSystemException(
        'snapshot path must be relative to repository root',
        rawPath,
      );
    }
    final segments = p.posix.split(p.posix.normalize(trimmed));
    if (segments.contains('..')) {
      throw FileSystemException(
        'snapshot path escapes repository root',
        rawPath,
      );
    }
    final cleanPosix = segments.join('/');
    final joined = p.join(root.path, p.joinAll(segments));
    walk(joined, cleanPosix);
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

String _canonicalPath(String path) {
  try {
    return Directory(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    try {
      return File(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return p.canonicalize(path);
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
}) async {
  final root = Directory(context.root);
  final pathList = paths.toList();
  final FileSnapshot before;
  try {
    before = snapshotFiles(root, pathList);
  } on Object catch (error) {
    context.log('$error');
    return ExitCode.invalidFile;
  }

  final code = await action();
  if (code != ExitCode.success) {
    return code;
  }

  final FileSnapshot after;
  try {
    after = snapshotFiles(root, pathList);
  } on Object catch (error) {
    context.log('$error');
    return ExitCode.invalidFile;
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
