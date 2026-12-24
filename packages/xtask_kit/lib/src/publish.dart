/// Publishing a package to pub — the checks that cannot be taken back after,
/// the upload, and a wait until the registry serves what was uploaded.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:xtask/xtask.dart';

import 'env.dart';
import 'markdown.dart';
import 'package_tests.dart';
import 'paths.dart';
import 'pubspec.dart';
import 'release_tag.dart';

/// How long [publishToPub] holds off before each look at the registry, once
/// the upload is through.
///
/// Ten minutes in all, which is what pub.dev answers an upload with: "it may
/// take up-to 10 minutes before the new version is available". Bounded,
/// which is the timeout: a registry that has not caught up in the time it
/// promised is not going to in thirty — and saying that out loud, with the
/// code that means it, beats a run that hangs.
///
/// Not sooner than half a minute, and not more often than that: pub.dev was
/// seen to serve a version three and a half minutes after its upload, so
/// looks in the first seconds only ask the registry for nothing.
const registryWaits = <Duration>[
  Duration(seconds: 30),
  Duration(seconds: 30),
  Duration(seconds: 30),
  Duration(seconds: 30),
  Duration(minutes: 1),
  Duration(minutes: 1),
  Duration(minutes: 1),
  Duration(minutes: 1),
  Duration(minutes: 1),
  Duration(minutes: 1),
  Duration(minutes: 1),
  Duration(minutes: 1),
];

/// What `dart pub publish` answers when it refuses before uploading — a
/// package its validation fails, a registry that turns its credentials down:
/// `EX_DATAERR`, as pub's `exit_codes.dart` names it.
const _pubRefused = 65;

/// A package to publish, and what [pubPublish] needs to know beyond its
/// manifest.
///
/// Its name, its version and its registry are read from the manifest rather
/// than written here: a second copy of the version is one that falls behind
/// the first on the day it matters.
final class PubPackage {
  const PubPackage(
    this.directory, {
    this.changelog = 'CHANGELOG.md',
    this.requireChangelog = true,
    this.waits = registryWaits,
    this.alreadyServed = AlreadyServed.refuse,
    this.waitUntilServed = true,
    this.tag,
    this.remote = 'origin',
    this.prerelease,
    this.latest,
  });

  /// The package — the directory holding its `pubspec.yaml` — from the root.
  final String directory;

  /// Its changelog, from [directory].
  final String changelog;

  /// Whether [changelog] must exist and name the version in a heading before
  /// publishing. Defaults to true for public packages; set false for private
  /// registries or packages published without changelogs.
  final bool requireChangelog;

  /// The pauses before each look at the registry after the upload; how long
  /// that wait may take is their sum.
  final List<Duration> waits;

  /// What a version the registry already serves comes to: a refusal, by
  /// default, or — for a task publishing every package of a repository,
  /// where only some were bumped — a skip.
  final AlreadyServed alreadyServed;

  /// Whether a publish that uploaded waits until the registry serves the
  /// version ([waits]) before it answers `0`. The default, because what runs
  /// next may depend on that version; false where nothing does — the upload
  /// is then the whole of it, and the registry catches up on its own.
  final bool waitUntilServed;

  /// The tag a version uploaded gets ([releaseTag]: `{{name}}` and
  /// `{{version}}` in it, [releaseTagPattern] where a repository publishes
  /// several packages), at the commit published, pushed, with a GitHub
  /// release of its changelog entry where `gh` is on the PATH ([tagRelease]);
  /// null, the default, for none. Only a version this publish uploaded is
  /// tagged: one the registry served already may have gone out from another
  /// commit, and is tagged there with [pubTagRelease].
  final String? tag;

  /// Git remote used when pushing [tag], defaulting to `origin`.
  final String remote;

  /// Optional GitHub release `--prerelease` override forwarded when [tag]
  /// is set.
  final bool? prerelease;

  /// Optional GitHub release `--latest` / `--latest=false` override forwarded
  /// when [tag] is set.
  final bool? latest;
}

/// What [publishToPub] does with a version its registry already serves.
enum AlreadyServed {
  /// Refuses it, `1`: a version is never uploaded twice, and a publish of
  /// one already out is a version somebody forgot to bump.
  refuse,

  /// Answers `0` with `⊘` and checks nothing else, the version being out:
  /// the package was not bumped, and there is nothing of it to publish. Asked
  /// before anything else is checked, so a package left as it was is not
  /// held to a tree or a changelog nobody is about to upload. A registry
  /// that cannot be asked is still a refusal — whether there is anything to
  /// publish is not known.
  skip,
}

/// What a [RegistryProbe] throws when the registry could not be asked — as
/// opposed to having answered that it lists nothing.
final class RegistryUnavailable implements Exception {
  const RegistryUnavailable(this.reason);

  /// Why, as a phrase: `connection refused`, `answered 503`.
  final String reason;

  @override
  String toString() => 'the registry could not be asked: $reason';
}

/// The versions of [package] the registry at [registry] serves — empty for a
/// package it has never heard of — or a [RegistryUnavailable] thrown.
///
/// **Injected, so a test never reaches a registry.** Every outcome worth
/// asserting about a publish — refused before, refused by pub, served after,
/// never served — is about what a registry answered, none of which needs a
/// real one; [askRegistry] is the one that asks.
typedef RegistryProbe =
    Future<Set<String>> Function(
      String registry,
      String package,
    );

/// [RegistryProbe] by pub's own API: `GET <registry>/api/packages/<package>`.
///
/// Without a credential, which is what pub.dev asks for. A registry that
/// wants one to list a package — most private ones — is asked by a probe of
/// the project's own, handed to [pubPublish]; this one would find it
/// unavailable, and the publish would be refused before anything was
/// uploaded rather than wait on an answer it cannot get.
Future<Set<String>> askRegistry(String registry, String package) async {
  final base = registry.endsWith('/')
      ? registry.substring(0, registry.length - 1)
      : registry;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(
      Uri.parse('$base/api/packages/$package'),
    );
    request.headers.set(
      HttpHeaders.acceptHeader,
      'application/vnd.pub.v2+json',
    );
    final response = await request.close().timeout(const Duration(seconds: 30));
    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 30));
    // A package the registry has never heard of is one with no versions, not
    // a registry that failed: it is what the first publish of every package
    // sees.
    if (response.statusCode == HttpStatus.notFound) {
      return const {};
    }
    if (response.statusCode != HttpStatus.ok) {
      throw RegistryUnavailable('answered ${response.statusCode}');
    }
    return servedVersions(body);
  } on SocketException catch (error) {
    throw RegistryUnavailable(error.message);
  } on HttpException catch (error) {
    throw RegistryUnavailable(error.message);
  } on TlsException catch (error) {
    throw RegistryUnavailable(error.message);
  } on IOException catch (error) {
    // Every other way the connection can fail. Escaping as itself it would
    // end the run as a crash, which before the upload reads as a defect here
    // and after it as a failed publish — neither of which it is.
    throw RegistryUnavailable('$error');
  } on FormatException catch (error) {
    // An answer that is not UTF-8, or a URL that is not one.
    throw RegistryUnavailable(error.message);
  } on TimeoutException {
    throw const RegistryUnavailable('it did not answer in time');
  } finally {
    client.close(force: true);
  }
}

/// The versions listed in [body], an answer of pub's
/// `GET /api/packages/<package>`.
Set<String> servedVersions(String body) {
  try {
    final versions = (jsonDecode(body) as Map<String, Object?>)['versions'];
    return {
      for (final entry in versions! as List<Object?>)
        (entry! as Map<String, Object?>)['version']! as String,
    };
  } on Object {
    // Anything not shaped as pub's answer is no answer, and saying "it lists
    // nothing" instead would let a publish start on a claim nobody checked.
    throw const RegistryUnavailable('its answer is not a package listing');
  }
}

final _pubPackageName = RegExp(r'^[a-z_][a-z0-9_]*$');
final _unsafeYamlValue = RegExp(r"[\r\n']");

/// A [RegistryProbe] resolving `<package>` in a throwaway scratch `PUB_CACHE`
/// via `dart pub get`.
///
/// Useful for private or authenticated pub registries where unauthenticated
/// `GET /api/packages/<package>` returns 401/403, while `dart pub get` uses
/// Dart's configured pub credential store.
RegistryProbe pubGetProbe(
  VerbContext context, {
  String dartExecutable = 'dart',
  String sdkConstraint = '>=3.0.0 <4.0.0',
  Duration timeout = const Duration(seconds: 60),
}) => (registry, package) {
  if (!_pubPackageName.hasMatch(package)) {
    return Future<Set<String>>.error(
      RegistryUnavailable('invalid package name `$package`'),
    );
  }
  final uri = Uri.tryParse(registry);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      _unsafeYamlValue.hasMatch(registry)) {
    return Future<Set<String>>.error(
      RegistryUnavailable('invalid registry URL `$registry`'),
    );
  }
  if (_unsafeYamlValue.hasMatch(sdkConstraint)) {
    return Future<Set<String>>.error(
      const RegistryUnavailable('invalid SDK constraint'),
    );
  }

  return context.withScratchDir((scratch) async {
    final cacheDir = Directory(p.join(scratch.path, 'cache'))..createSync();
    final probeDir = Directory(p.join(scratch.path, 'probe'))..createSync();
    final probeName = package == 'xtask_pub_probe'
        ? 'xtask_pub_probe_host'
        : 'xtask_pub_probe';
    File(p.join(probeDir.path, 'pubspec.yaml')).writeAsStringSync(
      'name: $probeName\n'
      'publish_to: none\n\n'
      'environment:\n'
      "  sdk: '$sdkConstraint'\n\n"
      'dependencies:\n'
      '  $package:\n'
      "    hosted: '$registry'\n"
      '    version: any\n',
    );

    final result = await context.capture(
      [dartExecutable, 'pub', 'get', '--no-precompile', '--no-offline'],
      workingDirectory: probeDir.path,
      env: {'PUB_CACHE': cacheDir.path},
      timeout: timeout,
    );
    if (result.exitCode == ExitCode.success) {
      final versions = _versionsFromPubGet(
        cacheDir: cacheDir,
        registry: uri,
        package: package,
      );
      if (versions != null) {
        return versions;
      }
      throw const RegistryUnavailable(
        'pub get succeeded without recording served versions',
      );
    }

    // `dart pub get` populates `.cache/<package>-versions.json` before
    // running the solver; if the solver failed due to SDK/prerelease
    // mismatches, the registry still served the version listing.
    final cached = _versionsFromPubGet(
      cacheDir: cacheDir,
      registry: uri,
      package: package,
    );
    if (cached != null) {
      return cached;
    }

    final combined = '${result.stderr}\n${result.stdout}'.trim();
    final lower = combined.toLowerCase();
    const errorIndicators = [
      'authorization',
      'unauthorized',
      'forbidden',
      '401',
      '403',
      '500',
      '502',
      '503',
      '504',
      'timed out',
      'timeout',
      'socketexception',
      'handshake',
      'certificate',
      'connection refused',
      'failed host lookup',
    ];
    final isNotFound =
        (lower.contains('could not find package $package at ') ||
            lower.contains("package $package doesn't exist")) &&
        !errorIndicators.any(lower.contains);
    if (isNotFound) {
      return const <String>{};
    }
    final firstLine = combined
        .split(RegExp(r'\r?\n'))
        .map((line) => line.trim())
        .firstWhere((line) => line.isNotEmpty, orElse: () => '');
    throw RegistryUnavailable(
      firstLine.isEmpty
          ? 'dart pub get exited with ${result.exitCode}'
          : firstLine,
    );
  }, prefix: 'xtask_pub_probe_');
};

Set<String>? _versionsFromPubGet({
  required Directory cacheDir,
  required Uri registry,
  required String package,
}) {
  try {
    final hostedDir = Directory(p.join(cacheDir.path, 'hosted'));
    if (!hostedDir.existsSync()) {
      return null;
    }
    final expectedNames = _hostedCacheDirNames(registry);
    for (final entity in hostedDir.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File &&
          p.basename(entity.parent.path) == '.cache' &&
          p.basename(entity.path) == '$package-versions.json') {
        if (_matchesHostedCacheDir(hostedDir, entity, expectedNames)) {
          return servedVersions(entity.readAsStringSync());
        }
      }
    }
    return null;
  } on FormatException catch (error) {
    throw RegistryUnavailable(error.message);
  } on FileSystemException catch (error) {
    throw RegistryUnavailable(error.osError?.message ?? '$error');
  }
}

Set<String> _hostedCacheDirNames(Uri registry) {
  final buffer = StringBuffer(registry.host.toLowerCase());
  final defaultPort = registry.scheme == 'https' ? 443 : 80;
  if (registry.hasPort && registry.port != defaultPort) {
    buffer.write('%3a${registry.port}');
  }
  var path = registry.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  for (final byte in utf8.encode(path)) {
    final isUnreserved =
        (byte >= 0x41 && byte <= 0x5A) ||
        (byte >= 0x61 && byte <= 0x7A) ||
        (byte >= 0x30 && byte <= 0x39) ||
        byte == 0x2D ||
        byte == 0x2E ||
        byte == 0x5F;
    if (isUnreserved) {
      buffer.writeCharCode(byte);
    } else {
      buffer
        ..write('%')
        ..write(byte.toRadixString(16).padLeft(2, '0'));
    }
  }
  final name = buffer.toString();
  return {name, if (registry.scheme == 'http') 'http%3a%2f%2f$name'};
}

bool _matchesHostedCacheDir(
  Directory hostedDir,
  File file,
  Set<String> expectedNames,
) {
  final rel = p.relative(file.path, from: hostedDir.path);
  final segments = p.split(rel);
  if (segments.length != 3) {
    return false;
  }
  return expectedNames.contains(segments.first.toLowerCase());
}

/// `do:` a verb publishing [package] to pub ([publishToPub]).
///
/// [probe] (or per-context [probeFor]) asks the registry what it serves
/// ([askRegistry] unless given); [pause] waits between looks after the upload,
/// and is a parameter for the same reason [probe] is.
Verb pubPublish(
  PubPackage package, {
  RegistryProbe probe = askRegistry,
  RegistryProbe Function(VerbContext)? probeFor,
  Future<void> Function(Duration delay)? pause,
}) =>
    (context) => publishToPub(
      context,
      package,
      probe: probeFor?.call(context) ?? probe,
      pause: pause,
    );

/// Publishes [package] to pub and answers with an [ExitCode] — one of the
/// three endings a publish has.
///
/// **Nothing was published**, `1`, or `2` where the package is not one that
/// can be: everything below is checked before the upload, because a version
/// cannot be uploaded twice and nothing after it can be taken back.
///
/// - the manifest names the package and its version, and does not say
///   `publish_to: none` — its registry is the URL there, or `PUB_HOSTED_URL`,
///   or pub.dev: where pub uploads it;
/// - the changelog names the version in a heading ([changelogNames]): the
///   archive carries the changelog, and the page pub.dev shows for a version
///   is the one it was uploaded with;
/// - git says the package matches HEAD ([uncommittedRefusal]), and every
///   file pub would upload is one git tracks ([untrackedRefusal]);
/// - the registry does not already serve the version, and could be asked —
///   asked first as well where [PubPackage.alreadyServed] is
///   [AlreadyServed.skip], a version it serves then being a `0` with
///   nothing else checked, and a version served by the time of the second
///   look a `0` too;
/// - where [PubPackage.tag] is set, the tag can be made as asked: the
///   pattern, the remote, the changelog path and the release flags are ones
///   [tagRelease] takes, and no tag of that name is here at another commit.
///
/// Then `dart pub publish --force` in the package. `--force` because the
/// checks above are the confirmation, and a prompt is what a CI job cannot
/// answer; pub still refuses what it would refuse. That it answered other
/// than `0` does not prove nothing went up — the connection can fail after
/// the archive did — so the registry is asked once: serving the version is a
/// `0`. Not serving it is a `1` only after pub's `65`, its refusal before the
/// upload (validation, credentials); after any other failure, and where the
/// registry does not answer, it is a `4`, since the upload may have happened.
///
/// **Everything passed**, `0`: the registry serves the version — looked for
/// after each of [PubPackage.waits], because pub answers when the archive is
/// accepted, not when it is served, and a task that runs next, depending on
/// that version, would otherwise fail for a reason that is not its own —
/// or, where [PubPackage.waitUntilServed] is false, the upload went through
/// and nothing is waited for.
///
/// **The upload happened and the check after it is red**, `4`
/// ([ExitCode.continuationFailed]): the registry did not serve the version in
/// time. Not a `1`, which would tell a pipeline the publish failed — false,
/// and unrecoverable in the wrong direction, since the registry will not take
/// that version again. Nothing after the upload answers `1`: a probe that
/// throws, of whatever kind, is one more look that found nothing.
Future<int> publishToPub(
  VerbContext context,
  PubPackage package, {
  RegistryProbe probe = askRegistry,
  Future<void> Function(Duration delay)? pause,
}) async => (await publishToPubWithOutcome(
  context,
  package,
  probe: probe,
  pause: pause,
)).code;

/// Internal variant of [publishToPub] that also reports whether an upload was
/// attempted/performed (distinct from [AlreadyServed.skip] or pre-flight refusal).
Future<({int code, bool uploaded})> publishToPubWithOutcome(
  VerbContext context,
  PubPackage package, {
  RegistryProbe probe = askRegistry,
  Future<void> Function(Duration delay)? pause,
}) async {
  final directory = context.directory(package.directory);
  final pubspec = File(p.join(directory.path, 'pubspec.yaml'));
  if (!pubspec.existsSync()) {
    context.log('there is no package at ${package.directory}: no pubspec.yaml');
    return (code: ExitCode.invalidFile, uploaded: false);
  }
  final String text;
  final String? name;
  final String? version;
  final String? publishTo;
  final bool flutter;
  try {
    text = pubspec.readAsStringSync();
    final manifest = readPubspec(text);
    name = _manifestString(manifest, 'name');
    version = _manifestString(manifest, 'version');
    publishTo = _manifestString(manifest, 'publish_to');
    flutter = usesFlutter(text);
  } on FormatException catch (error) {
    context.log('${pubspec.path}: ${error.message}');
    return (code: ExitCode.invalidFile, uploaded: false);
  } on FileSystemException catch (error) {
    context.log('${pubspec.path}: ${error.osError?.message ?? error.message}');
    return (code: ExitCode.invalidFile, uploaded: false);
  }
  if (name == null || version == null) {
    context.log(
      '${pubspec.path} names no ${name == null ? 'package' : 'version'}, '
      'so there is nothing to publish',
    );
    return (code: ExitCode.invalidFile, uploaded: false);
  }
  if (publishTo != null && publishTo.trim().isEmpty) {
    context.log('${pubspec.path} has an empty `publish_to:`');
    return (code: ExitCode.invalidFile, uploaded: false);
  }
  if (publishTo == 'none') {
    context.log(
      '$name says `publish_to: none`, so pub will not publish it; take that '
      'line out first if it is to be published',
    );
    return (code: ExitCode.invalidFile, uploaded: false);
  }
  final normalizedChangelog = normalizeRelativePosixPath(
    package.changelog,
    allowDot: false,
  );
  if (package.requireChangelog && normalizedChangelog == null) {
    context.log(
      'invalid changelog path `${package.changelog}`: must stay inside '
      'the package',
    );
    return (code: ExitCode.invalidFile, uploaded: false);
  }
  // Where pub uploads it, in pub's order: a registry asked other than the
  // one uploaded to would answer about a different package.
  final registry =
      publishTo ??
      switch (envValue(
        context.env,
        'PUB_HOSTED_URL',
        windows: Platform.isWindows,
      )?.trim()) {
        final String hosted when hosted.isNotEmpty => hosted,
        _ => 'https://pub.dev',
      };
  final release = '$name $version';

  // Asked first where a version out already is a skip: everything below is
  // about an upload that would not happen.
  final skip = package.alreadyServed == AlreadyServed.skip;
  if (skip) {
    final served = await _served(context, probe, registry, name, version);
    if (context.isInterrupted) {
      return (code: ExitCode.taskFailed, uploaded: false);
    }
    if (served == null) {
      return (code: ExitCode.taskFailed, uploaded: false);
    }
    if (served) {
      context.log('⊘ $registry already serves $release — nothing to publish');
      return (code: ExitCode.success, uploaded: false);
    }
  }

  // What the tag would be refused for after the upload, refused before it.
  final tagPattern = package.tag;
  if (tagPattern != null) {
    if (releaseTagRefusal(
          package.directory,
          pattern: tagPattern,
          name: name,
          version: version,
          changelog: package.changelog,
          remote: package.remote,
          prerelease: package.prerelease,
          latest: package.latest,
        )
        case final why?) {
      context.log(why);
      return (code: ExitCode.invalidFile, uploaded: false);
    }
  }

  if (package.requireChangelog) {
    final changelog = File(
      p.joinAll([directory.path, ...p.posix.split(normalizedChangelog!)]),
    );
    if (!changelog.existsSync()) {
      context.log(
        'there is no ${package.changelog} in ${package.directory} to say what '
        '$version is; write it before the version goes out',
      );
      return (code: ExitCode.taskFailed, uploaded: false);
    }
    final String changelogText;
    try {
      changelogText = changelog.readAsStringSync();
    } on FileSystemException catch (error) {
      context.log(
        'cannot read ${changelog.path}: '
        '${error.osError?.message ?? error.message}',
      );
      return (code: ExitCode.invalidFile, uploaded: false);
    }
    if (!changelogNames(changelogText, version)) {
      context.log(
        '${package.changelog} in ${package.directory} names no $version in a '
        'heading — what was uploaded is what pub.dev shows for the version, '
        'and it cannot be corrected after. Name it first: `## $version`',
      );
      return (code: ExitCode.taskFailed, uploaded: false);
    }
  }

  // From the root and about the package only: that is the whole of what
  // ships, and work in flight elsewhere in the repository changes nothing in
  // the archive.
  final status = await context.capture([
    'git',
    'status',
    '--porcelain',
    '--',
    package.directory,
  ], workingDirectory: context.root);
  if (context.isInterrupted) {
    return (code: ExitCode.taskFailed, uploaded: false);
  }
  if (status.exitCode != 0) {
    // An empty answer would read as "clean"; a git that cannot answer is not
    // permission to go on.
    context.log(
      '`git status` failed (exit ${status.exitCode}), so whether the package '
      'matches HEAD is not known: ${status.stderr.trim()}',
    );
    return (code: ExitCode.taskFailed, uploaded: false);
  }
  if (uncommittedRefusal(
        package.directory,
        const LineSplitter()
            .convert(status.stdout)
            .where((line) => line.trim().isNotEmpty)
            .toList(),
      )
      case final refusal?) {
    context.log(refusal);
    return (code: ExitCode.taskFailed, uploaded: false);
  }

  // The commit the tree was just found matching, and so the one to tag: by
  // the time the registry serves the version HEAD may have moved.
  var commit = '';
  if (tagPattern != null) {
    final head = await context.capture([
      'git',
      'rev-parse',
      '--verify',
      'HEAD',
    ], workingDirectory: context.root);
    if (context.isInterrupted) {
      return (code: ExitCode.taskFailed, uploaded: false);
    }
    if (head.exitCode != 0) {
      context.log(
        '`git rev-parse HEAD` failed (exit ${head.exitCode}), so there is no '
        'commit to tag: ${head.stderr.trim()}',
      );
      return (code: ExitCode.taskFailed, uploaded: false);
    }
    commit = head.stdout.trim();
  }

  final pubTool = flutter ? 'flutter' : 'dart';

  // What pub itself would pack, against what git tracks. `git status` does
  // not show what git ignores, and pub does not read every ignore git does:
  // a `.pubignore` stops it reading the `.gitignore` beside it, and
  // `.git/info/exclude` it never reads. A file ignored by one and not the
  // other is uploaded from a state that exists on one machine.
  final dryRun = await context.capture([
    pubTool,
    'pub',
    'publish',
    '--dry-run',
  ], workingDirectory: package.directory);
  if (context.isInterrupted) {
    return (code: ExitCode.taskFailed, uploaded: false);
  }
  final shipped = publishedFiles(dryRun.stdout);
  if (shipped == null) {
    // Its exit code is no verdict — a dry run with warnings answers 65 — but
    // a run that listed nothing leaves what would be uploaded unknown.
    final said = [
      dryRun.stdout.trim(),
      dryRun.stderr.trim(),
    ].where((text) => text.isNotEmpty);
    context.log(
      '`$pubTool pub publish --dry-run` (exit ${dryRun.exitCode}) listed no '
      'files, so what would be uploaded is not known:\n${said.join('\n')}',
    );
    return (code: ExitCode.taskFailed, uploaded: false);
  }
  // From the package, not the root: a package that is a git submodule is
  // tracked by its own repository, of which the superproject's
  // `git ls-files` sees only the gitlink. Asked in the package, git answers
  // from whichever repository the package belongs to, with paths from it.
  final tracked = await context.capture([
    'git',
    'ls-files',
    '-z',
  ], workingDirectory: package.directory);
  if (context.isInterrupted) {
    return (code: ExitCode.taskFailed, uploaded: false);
  }
  if (tracked.exitCode != 0) {
    context.log(
      '`git ls-files` failed (exit ${tracked.exitCode}), so whether git '
      'tracks what pub would upload is not known: ${tracked.stderr.trim()}',
    );
    return (code: ExitCode.taskFailed, uploaded: false);
  }
  if (untrackedRefusal(
        package.directory,
        shipped: shipped,
        tracked: tracked.stdout
            .split('\u0000')
            .where((path) => path.isNotEmpty),
      )
      case final refusal?) {
    context.log(refusal);
    return (code: ExitCode.taskFailed, uploaded: false);
  }

  // Asked again, just before the upload, in either mode: the checks above
  // take a while, and another run may have published the version meanwhile.
  final served = await _served(context, probe, registry, name, version);
  if (context.isInterrupted) {
    return (code: ExitCode.taskFailed, uploaded: false);
  }
  if (served == null) {
    return (code: ExitCode.taskFailed, uploaded: false);
  }
  if (served && skip) {
    context.log('⊘ $registry already serves $release — nothing to publish');
    return (code: ExitCode.success, uploaded: false);
  }
  if (served) {
    context.log(
      '$registry already serves $release, and a version is never uploaded '
      'twice; bump the version',
    );
    return (code: ExitCode.taskFailed, uploaded: false);
  }

  // Looked at last, after the refusals about the version itself: a version
  // out already has its tag where it went out from.
  if (tagPattern != null) {
    final tag = releaseTag(tagPattern, name, version);
    final format = await context.capture([
      'git',
      'check-ref-format',
      'refs/tags/$tag',
    ], workingDirectory: context.root);
    if (context.isInterrupted) {
      return (code: ExitCode.taskFailed, uploaded: false);
    }
    if (format.exitCode != 0) {
      context.log(
        'git takes no tag named `$tag`: change the pattern $tagPattern',
      );
      return (code: ExitCode.invalidFile, uploaded: false);
    }
    final local = await context.capture([
      'git',
      'rev-parse',
      '-q',
      '--verify',
      'refs/tags/$tag^{commit}',
    ], workingDirectory: context.root);
    if (context.isInterrupted) {
      return (code: ExitCode.taskFailed, uploaded: false);
    }
    if (local.exitCode == 0 && local.stdout.trim() != commit) {
      context.log(tagMovedRefusal(tag, local.stdout.trim(), commit));
      return (code: ExitCode.taskFailed, uploaded: false);
    }
  }

  // What is left to do by hand where the run ends before its tag is made:
  // run again, the version is out and nothing tags it.
  final howToTag = tagPattern == null ? '' : _howToTag(package, commit);

  ({int code, bool uploaded}) stoppedAfterUpload() {
    context.log(
      '$release is uploaded, and that is not undone'
      '${tagPattern == null ? '' : ', but its tag is not made: $howToTag'}',
    );
    return (code: ExitCode.taskFailed, uploaded: true);
  }

  ({int code, bool uploaded}) stoppedInUpload() {
    context.log(
      'stopped during the upload, so whether $release went up is not known. '
      'Look at $registry before publishing it again'
      '${tagPattern == null ? '' : '; if it serves it, $howToTag'}',
    );
    return (code: ExitCode.taskFailed, uploaded: false);
  }

  context.log('publishing $release to $registry');
  final published = await context.run([
    pubTool,
    'pub',
    'publish',
    '--force',
  ], workingDirectory: package.directory);
  if (context.isInterrupted) {
    return stoppedInUpload();
  }
  if (published != ExitCode.success) {
    String why;
    try {
      final versions = await probe(registry, name);
      if (context.isInterrupted) {
        return stoppedInUpload();
      }
      if (versions.contains(version)) {
        context.log(
          '`$pubTool pub publish` answered $published, but ✓ $registry serves '
          '$release: the upload went through',
        );
        return (
          code: await _tagged(
            context,
            package,
            release,
            commit,
            ExitCode.success,
          ),
          uploaded: true,
        );
      }
      // 65 is pub refusing before anything went up — its validation, its
      // credentials — and only that is proof of nothing uploaded. Any other
      // failure, the 1 of an upload that broke, can come after the archive
      // was accepted and before the registry lists it.
      if (published == _pubRefused) {
        context.log(
          '`$pubTool pub publish` refused $release ($published) and $registry '
          'does not serve it, so it was not uploaded',
        );
        return (code: ExitCode.taskFailed, uploaded: false);
      }
      why = '$registry does not list it yet';
    } on Object catch (error) {
      if (context.isInterrupted) {
        return stoppedInUpload();
      }
      why = error is RegistryUnavailable ? error.reason : '$error';
    }
    if (context.isInterrupted) {
      return stoppedInUpload();
    }
    context.log(
      '`$pubTool pub publish` answered $published, and whether $release may '
      'have been uploaded is not known — $why. Look at $registry before '
      'publishing it again${tagPattern == null ? '' : '; if it serves it, '
                '$howToTag'}',
    );
    return (code: ExitCode.continuationFailed, uploaded: true);
  }

  if (!package.waitUntilServed) {
    context.log(
      '✓ $release uploaded; not waiting for $registry to serve it, as '
      'nothing here needs it to',
    );
    return (
      code: await _tagged(context, package, release, commit, ExitCode.success),
      uploaded: true,
    );
  }

  // One line for the wait, and none for each look that found nothing: that
  // the registry has not caught up yet is what waiting means. A registry
  // that cannot be asked is said, once for each new reason.
  final total = package.waits.fold(Duration.zero, (sum, delay) => sum + delay);
  context.log(
    'waiting until $registry serves $release — up to ${_span(total)}',
  );
  String? said;
  for (final delay in package.waits) {
    if (context.isInterrupted) {
      return stoppedAfterUpload();
    }
    if (pause == null) {
      await _cancellableDelay(delay, context.interrupted);
    } else if (delay > Duration.zero) {
      await Future.any<void>([pause(delay), context.interrupted]);
    } else {
      await pause(delay);
    }
    if (context.isInterrupted) {
      return stoppedAfterUpload();
    }
    String? why;
    try {
      final versions = await probe(registry, name);
      if (context.isInterrupted) {
        return stoppedAfterUpload();
      }
      if (versions.contains(version)) {
        context.log('✓ $registry serves $release');
        return (
          code: await _tagged(
            context,
            package,
            release,
            commit,
            ExitCode.success,
          ),
          uploaded: true,
        );
      }
    } on Object catch (error) {
      if (context.isInterrupted) {
        return stoppedAfterUpload();
      }
      // After the upload, a registry that cannot be asked is one more reason
      // to look again, not a verdict: what is being waited out is the
      // registry catching up. Whatever the probe threw — a project's own
      // probe may throw anything — since a crash here would end the run as a
      // `1`, the one answer the upload rules out.
      why = error is RegistryUnavailable ? error.reason : '$error';
    }
    if (context.isInterrupted) {
      return stoppedAfterUpload();
    }
    if (why != null && why != said) {
      context.log('  $why');
    }
    said = why;
  }
  if (context.isInterrupted) {
    return stoppedAfterUpload();
  }
  context.log(
    'the upload succeeded and is not undone, but $registry does not serve '
    '$release yet. That is the registry catching up, not a defect here: '
    'give it a few minutes before running what depends on it',
  );
  return (
    code: await _tagged(
      context,
      package,
      release,
      commit,
      ExitCode.continuationFailed,
    ),
    uploaded: true,
  );
}

/// [answer], what a publish that uploaded [release] comes to, once the
/// version is tagged where [package] names a tag ([PubPackage.tag]). A tag
/// that could not be made is a `4`: the upload stands, and is not to be
/// tried again, while the tag is made after ([pubTagRelease]).
Future<int> _tagged(
  VerbContext context,
  PubPackage package,
  String release,
  String commit,
  int answer,
) async {
  final pattern = package.tag;
  if (pattern == null) {
    return answer;
  }
  final tagged = await tagRelease(
    context,
    package.directory,
    commit: commit,
    pattern: pattern,
    changelog: package.changelog,
    requireChangelog: package.requireChangelog,
    remote: package.remote,
    prerelease: package.prerelease,
    latest: package.latest,
  );
  if (tagged != ExitCode.success) {
    context.log(
      '$release is uploaded, and that is not undone, but its tag is not '
      'made: ${_howToTag(package, commit)}',
    );
    return ExitCode.continuationFailed;
  }
  return answer;
}

/// How [package]'s tag is made by hand, for the upload of [commit].
String _howToTag(PubPackage package, String commit) =>
    'make it with pubTagRelease'
    '${package.remote == 'origin' ? '' : ' (`remote: ${package.remote}`)'}'
    ': -- ${package.directory} $commit';

/// [span] as a person reads a wait: `10 min`, `1 min 30 s`, `45 s`.
String _span(Duration span) {
  final minutes = span.inMinutes;
  final seconds = span.inSeconds % 60;
  return [
    if (minutes > 0) '$minutes min',
    if (seconds > 0 || minutes == 0) '$seconds s',
  ].join(' ');
}

/// Whether one of [manifests], the `pubspec.yaml` of each package published
/// beside [name], needs a version of [name] the registry does not serve yet
/// — none of [served] allowed by its constraint — and so cannot be resolved
/// by its users until the one uploaded now is served. What
/// [PubPackage.waitUntilServed] is for: false where this is.
///
/// `dependencies:` only, since a dev dependency is not what a package's
/// users resolve; and a dependency by `path:`, `git:` or `sdk:` is not
/// resolved against the registry at all. A dependency written as a map
/// without any of those is hosted, of any version unless it names one.
/// Throws a [FormatException] where a manifest is not one, or a constraint
/// is not one pub reads.
bool needsUnserved(
  String name, {
  required Iterable<String> manifests,
  required Iterable<String> served,
}) {
  final versions = [for (final version in served) Version.parse(version)];
  for (final manifest in manifests) {
    final dependencies = readPubspec(manifest)['dependencies'];
    if (dependencies is! Map<Object?, Object?> ||
        !dependencies.containsKey(name)) {
      continue;
    }
    final constraint = switch (dependencies[name]) {
      null => VersionConstraint.any,
      final String text => VersionConstraint.parse(text),
      final Map<Object?, Object?> source
          when source.containsKey('path') ||
              source.containsKey('git') ||
              source.containsKey('sdk') =>
        null,
      {'version': final String text} => VersionConstraint.parse(text),
      Map<Object?, Object?>() => VersionConstraint.any,
      final other => throw FormatException(
        'the dependency on $name is neither a constraint nor a source: $other',
      ),
    };
    if (constraint != null && !versions.any(constraint.allows)) {
      return true;
    }
  }
  return false;
}

/// Whether [registry] serves [version] of [name], before the upload — or
/// null, said, where it could not be asked.
///
/// Before the upload a registry that cannot be asked is a refusal, not a
/// "probably not published": the upload is the step that cannot be taken
/// back, so it does not start on a guess.
Future<bool?> _served(
  VerbContext context,
  RegistryProbe probe,
  String registry,
  String name,
  String version,
) async {
  try {
    return (await probe(registry, name)).contains(version);
  } on RegistryUnavailable catch (error) {
    context.log(
      'whether $registry already serves $name $version is not known — '
      '${error.reason} — so nothing was uploaded',
    );
    return null;
  }
}

/// Why [package]'s tree would not be what is uploaded, or null when it
/// matches HEAD.
///
/// [porcelain] is `git status --porcelain -- <package>`, a line each.
/// Untracked files count, and that is the point of asking `git status`
/// rather than `git diff`: pub packs the directory, not the index, so an
/// untracked file goes into the archive and is published from a state that
/// exists on one machine.
String? uncommittedRefusal(String package, List<String> porcelain) {
  if (porcelain.isEmpty) {
    return null;
  }
  return '$package differs from HEAD — pub packs the directory, not the '
      'index, so these would be uploaded as they are; commit or clean them '
      'first:\n'
      '${porcelain.map((line) => '  $line').join('\n')}';
}

/// Why what pub would upload of [package] is not what git tracks, or null
/// when every file of it is tracked.
///
/// [shipped] is [publishedFiles] and [tracked] is `git ls-files`, both from
/// the package. Only that way round: a tracked file pub leaves out is what a
/// `.pubignore` is for.
///
/// A tracked entry covers what is under it. Git keeps a committed link to a
/// directory as one entry, and a nested submodule as one gitlink, while pub
/// follows either and lists the files beneath; each of those is what that
/// entry commits to, not a file git has never seen.
String? untrackedRefusal(
  String package, {
  required List<String> shipped,
  required Iterable<String> tracked,
}) {
  final inGit = tracked.toSet();
  bool covered(String path) {
    for (var at = path; at != '.'; at = p.posix.dirname(at)) {
      if (inGit.contains(at)) {
        return true;
      }
    }
    return false;
  }

  final untracked = [
    for (final path in shipped)
      if (!covered(path)) path,
  ];
  if (untracked.isEmpty) {
    return null;
  }
  return 'pub would upload these from $package, which git does not track — '
      'a `.pubignore` stops pub reading the `.gitignore` beside it, and it '
      'never reads `.git/info/exclude`; list them in `.pubignore` or commit '
      'them first:\n'
      '${untracked.map((path) => '  $path').join('\n')}';
}

/// The files `dart pub publish --dry-run` lists in [dryRun], its output, by
/// their paths in the package and written with `/`; null where it lists
/// none.
///
/// Read from the tree pub draws, in Unicode or — on a terminal without it —
/// in ASCII. A line is a directory where the next one is deeper, and a file
/// otherwise, which ends with its size in parentheses; telling them apart by
/// what follows, not by the parentheses, keeps a file named `a (1 KB).dart`
/// what it is.
List<String>? publishedFiles(String dryRun) {
  final lines = const LineSplitter().convert(
    dryRun.replaceAll(RegExp('\x1B\\[[0-9;]*m'), ''),
  );
  final header = lines.indexWhere(
    (line) => line.startsWith('Publishing ') && line.endsWith(':'),
  );
  if (header < 0) {
    return null;
  }
  final entry = RegExp(r"^((?:[│|]   |    )*)(?:├── |└── |\|-- |'-- )(.*)$");
  final entries = <(int, String)>[];
  for (final line in lines.skip(header + 1)) {
    final match = entry.firstMatch(line);
    if (match == null) {
      break;
    }
    entries.add((match[1]!.length ~/ 4, match[2]!));
  }
  final files = <String>[];
  final above = <String>[];
  for (final (index, (depth, name)) in entries.indexed) {
    above.length = depth;
    final next = index + 1 < entries.length ? entries[index + 1].$1 : -1;
    if (next > depth) {
      above.add(name);
    } else {
      files.add(
        [...above, name.replaceFirst(RegExp(r' \([^()]*\)$'), '')].join('/'),
      );
    }
  }
  return files.isEmpty ? null : files;
}

/// Whether [text], a changelog, names [version] in a heading — `## 1.2.0`,
/// `## [1.2.0] - 2026-10-23`, `# v1.2.0`.
///
/// In a heading only, and only as a whole: a line mentioning the version in
/// passing is not the entry for it, and `1.2.0-dev.1` is another version.
bool changelogNames(String text, String version) => markdownHeadings(
  text,
).any((heading) => headingNamesVersion(heading.line, version));

String? _manifestString(Map<Object?, Object?> manifest, String key) =>
    switch (manifest[key]) {
      null => null,
      final String value => value,
      _ => throw FormatException('`$key:` is not a string'),
    };

/// The value of the top-level [key] in [text], a `pubspec.yaml`, or null
/// where it has none.
///
/// **Parsed as YAML, the way pub reads it**, so a value quoted, folded or
/// written in flow style means here what it means to pub. Throws a
/// [FormatException] where [text] is not YAML or not a map, and where the
/// value is something other than a string — `version: 1.0` is a number, and
/// pub refuses it; reading it back as text would let a publish start on a
/// manifest pub will not take.
String? manifestField(String text, String key) =>
    _manifestString(readPubspec(text), key);

Future<void> _cancellableDelay(
  Duration delay,
  Future<void> interrupted,
) async {
  if (delay <= Duration.zero) {
    return;
  }
  final completer = Completer<void>();
  final timer = Timer(delay, () {
    if (!completer.isCompleted) {
      completer.complete();
    }
  });
  unawaited(
    interrupted.then((_) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.complete();
      }
    }),
  );
  try {
    await completer.future;
  } finally {
    timer.cancel();
  }
}
