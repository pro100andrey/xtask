/// What Apple, Android and Windows builds ask of `flutter build`: the options,
/// the one check they pass and the one argv they become.
library;

import 'dart:io';

import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'secret.dart';

final _controlPattern = RegExp(r'[\x00\r\n]');

/// What to pass to `flutter build`, the same for every platform.
///
/// The version is not part of it: each platform spells it in its own way.
final class FlutterBuildOptions {
  /// Creates [FlutterBuildOptions].
  const FlutterBuildOptions({
    this.obfuscate = false,
    this.splitDebugInfo,
    this.dartDefines = const {},
    this.dartDefineFromFile = const [],
    this.target,
    this.flavor,
    this.extraArgs = const [],
  });

  /// `--obfuscate`; needs [splitDebugInfo].
  final bool obfuscate;

  /// Directory for `--split-debug-info`.
  final String? splitDebugInfo;

  /// `--dart-define=KEY=VALUE`, passed in the order of the keys.
  final Map<String, String> dartDefines;

  /// Files for `--dart-define-from-file`.
  final List<String> dartDefineFromFile;

  /// `--target`, the entry point to build instead of `lib/main.dart`.
  final String? target;

  /// `--flavor`. A build of an `AndroidApp` or `AppleApp` takes that app's
  /// flavor when this is null.
  final String? flavor;

  /// Arguments appended as written, after all the others and unchecked.
  ///
  /// Name a value this type has a field for in the field: the build looks for
  /// its output by [flavor], and does not read it from here.
  final List<String> extraArgs;

  /// These options with [fallback] as the flavor where they name none.
  FlutterBuildOptions withDefaultFlavor(String? fallback) =>
      FlutterBuildOptions(
        obfuscate: obfuscate,
        splitDebugInfo: splitDebugInfo,
        dartDefines: dartDefines,
        dartDefineFromFile: dartDefineFromFile,
        target: target,
        flavor: flavor ?? fallback,
        extraArgs: extraArgs,
      );

  /// Throws a [ShipException] with [ExitCode.invalidFile] for a value
  /// `flutter build` must not be given.
  void validate() {
    Never refuse(String message) =>
        throw ShipException(message, exitCode: ExitCode.invalidFile);
    bool isPath(String value) =>
        value.trim().isNotEmpty && !value.contains(_controlPattern);

    if (flavor case final name?) {
      validateFlavorName(name, label: 'flavor');
    }
    if (obfuscate && (splitDebugInfo?.trim().isEmpty ?? true)) {
      refuse(
        '`obfuscate: true` requires a non-empty `splitDebugInfo` directory '
        'path',
      );
    }
    if (splitDebugInfo case final path? when !isPath(path)) {
      refuse('`splitDebugInfo` must be a non-empty single-line path');
    }
    for (final MapEntry(:key, :value) in dartDefines.entries) {
      if (!isPath(key) || key.contains('=')) {
        refuse(
          'invalid `--dart-define` key `$key`: must be non-empty and contain '
          'no `=` or control characters',
        );
      }
      if (value.contains(_controlPattern)) {
        refuse(
          'invalid `--dart-define` value for `$key`: must not contain line '
          'breaks or NUL bytes',
        );
      }
    }
    if (!dartDefineFromFile.every(isPath)) {
      refuse(
        'every `dartDefineFromFile` entry must be a non-empty single-line path',
      );
    }
    if (target case final path?
        when !isPath(path) || path.trim().startsWith('-')) {
      refuse(
        '`target` must be a non-empty single-line path not starting with `-`',
      );
    }
  }

  /// The arguments after `flutter build <what> --release`.
  ///
  /// [withExtraArgs] is false where [extraArgs] are for another program.
  List<String> args({
    String? buildName,
    String? buildNumber,
    bool withExtraArgs = true,
  }) => [
    if (buildName != null) '--build-name=$buildName',
    if (buildNumber != null) '--build-number=$buildNumber',
    if (flavor case final name?) ...['--flavor', name],
    if (obfuscate) '--obfuscate',
    if (splitDebugInfo case final path?) '--split-debug-info=${path.trim()}',
    for (final key in dartDefines.keys.toList()..sort())
      '--dart-define=$key=${dartDefines[key]}',
    for (final file in dartDefineFromFile)
      '--dart-define-from-file=${file.trim()}',
    if (target case final path?) ...['--target', path],
    if (withExtraArgs) ...extraArgs,
  ];
}

/// Throws a [ShipException] with [ExitCode.invalidFile] unless [name] can be
/// a flavor, or the Xcode scheme that stands in for one.
///
/// It is an argument of a command and a directory of the build output, so only
/// what would break either is refused: a hyphen or a space is an ordinary part
/// of a scheme name.
void validateFlavorName(String name, {required String label}) {
  if (name.isEmpty ||
      name.trim() != name ||
      name == '.' ||
      name.startsWith('-') ||
      name.contains('/') ||
      name.contains(r'\') ||
      name.contains('..') ||
      name.contains(_controlPattern)) {
    throw ShipException(
      'invalid $label `$name`: expected a single-line name without surrounding '
      r'spaces, `/`, `\` or `..`, not starting with `-`',
      exitCode: ExitCode.invalidFile,
    );
  }
}

/// The directory of the Flutter project at [projectDir], which must exist
/// inside the repository.
Directory resolveFlutterProject(VerbContext context, String projectDir) {
  final dir = Directory(
    resolveAgainstRoot(
      context,
      projectDir,
      label: 'project directory',
      allowAbsolute: false,
    ),
  );
  if (!dir.existsSync()) {
    throw ShipException(
      'project directory `$projectDir` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }
  return dir;
}
