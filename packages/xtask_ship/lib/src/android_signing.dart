/// Ephemeral Android keystore materialization, Java `.properties` escaping,
/// `keytool` verification, and APK/AAB signature verification.
///
/// Keystores and optional `key.properties` files are materialized only
/// inside [VerbContext.withScratchDir] with mode `0600` on POSIX hosts and
/// removed automatically when the signing session finishes. Passwords are
/// passed only through per-call process `env:` maps and never appear in
/// command-line arguments, logs, or exception messages.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:xtask/xtask.dart';

import '_internal.dart';
import 'android_config.dart';
import 'platform.dart';
import 'secret.dart';

/// Environment variable name used to pass the keystore password to
/// `keytool -storepass:env`.
const keytoolStorePasswordEnvVar = 'XTASK_KEYTOOL_STOREPASS';

/// Environment variable set alongside `ORG_GRADLE_PROJECT_keyPropertiesPath`
/// when a scratch `key.properties` file is generated for signing/building.
const androidKeyPropertiesPathEnvVar = 'ANDROID_KEY_PROPERTIES_PATH';

/// Gradle project-property environment variable automatically read by Gradle
/// as `-PkeyPropertiesPath=<path>`.
const gradleKeyPropertiesProjectEnvVar = 'ORG_GRADLE_PROJECT_keyPropertiesPath';

/// Active Android release signing session created by [withAndroidSigning].
///
/// Files referenced by this session live inside a temporary scratch directory
/// and are deleted automatically once the [withAndroidSigning] callback
/// completes.
final class AndroidSigningSession {
  /// Creates an [AndroidSigningSession].
  AndroidSigningSession({
    required this.keystoreFile,
    required Map<String, String> env,
    required this.keyAlias,
    this.keyPropertiesFile,
  }) : env = Map.unmodifiable(env);

  /// Materialized keystore binary inside the scratch directory.
  final File keystoreFile;

  /// Per-call environment variables (`storePathEnv`, `storePasswordEnv`,
  /// `keyAliasEnv`, `keyPasswordEnv`, plus [androidKeyPropertiesPathEnvVar] and
  /// [gradleKeyPropertiesProjectEnvVar] when
  /// [AndroidKeystoreConfig.writeScratchKeyProperties] is `true`) safe to pass
  /// to `flutter` or `gradlew`.
  final Map<String, String> env;

  /// Escaped `key.properties` file inside the scratch directory when
  /// [AndroidKeystoreConfig.writeScratchKeyProperties] is `true`.
  final File? keyPropertiesFile;

  /// Resolved signing key alias.
  final String keyAlias;

  /// Never exposes secret environment values or key alias.
  @override
  String toString() =>
      'AndroidSigningSession('
      'keystoreFile: ${keystoreFile.path}, '
      'keyPropertiesFile: ${keyPropertiesFile?.path}, '
      'envKeys: [${env.keys.join(', ')}], '
      'keyAlias: <redacted>)';
}

/// Escapes [value] for safe inclusion as a value in a Java `.properties` file
/// parsed by `java.util.Properties.load`.
///
/// Escapes leading whitespace, backslashes (`\`), `=`, `:`, `#`, `!`, control
/// characters (`\t`, `\n`, `\r`, `\f`), and non-ASCII characters (`\uXXXX`).
String escapeJavaPropertiesValue(String value) {
  final buffer = StringBuffer();
  var leadingWhitespace = true;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code == 0x20) {
      if (leadingWhitespace) {
        buffer.write(r'\ ');
      } else {
        buffer.write(' ');
      }
      continue;
    }
    leadingWhitespace = false;
    switch (code) {
      case 0x5c: // \
        buffer.write(r'\\');
      case 0x09: // \t
        buffer.write(r'\t');
      case 0x0a: // \n
        buffer.write(r'\n');
      case 0x0c: // \f
        buffer.write(r'\f');
      case 0x0d: // \r
        buffer.write(r'\r');
      case 0x3d: // =
        buffer.write(r'\=');
      case 0x3a: // :
        buffer.write(r'\:');
      case 0x23: // #
        buffer.write(r'\#');
      case 0x21: // !
        buffer.write(r'\!');
      default:
        if (code < 0x20 || code > 0x7e) {
          buffer
            ..write(r'\u')
            ..write(code.toRadixString(16).padLeft(4, '0'));
        } else {
          buffer.writeCharCode(code);
        }
    }
  }
  return '$buffer';
}

/// Formats an Android Gradle `key.properties` file using Java `.properties`
/// escaping for every value.
String formatAndroidKeyProperties({
  required String storeFile,
  required String storePassword,
  required String keyAlias,
  required String keyPassword,
}) =>
    'storeFile=${escapeJavaPropertiesValue(storeFile)}\n'
    'storePassword=${escapeJavaPropertiesValue(storePassword)}\n'
    'keyAlias=${escapeJavaPropertiesValue(keyAlias)}\n'
    'keyPassword=${escapeJavaPropertiesValue(keyPassword)}\n';

/// Materializes an Android signing keystore inside an ephemeral scratch
/// directory, optionally writes an escaped `key.properties` file and verifies
/// the keystore via `keytool -list`, executes [body], and deletes all scratch
/// files in `finally`.
///
/// Never mutates files inside the repository. Secrets are masked via
/// [emitCiMask] and passed only via per-call process `env:` maps (including
/// `keytool -storepass:env XTASK_KEYTOOL_STOREPASS`). Preserves
/// [ExitCode.missingTool] (`3`) if `keytool` or `chmod` is absent.
Future<T> withAndroidSigning<T>(
  VerbContext context,
  AndroidKeystoreConfig config,
  Future<T> Function(AndroidSigningSession session) body, {
  bool verifyKeystore = true,
  ShipHost? host,
}) => Future<T>.sync(() {
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted before setting up Android signing session',
    );
  }

  final effectiveHost = host ?? ShipHost.current();
  final storePathEnv = validateAndroidEnvVarName(
    config.storePathEnv,
    field: 'storePathEnv',
  );
  final storePasswordEnv = validateAndroidEnvVarName(
    config.storePasswordEnv,
    field: 'storePasswordEnv',
  );
  final keyAliasEnv = validateAndroidEnvVarName(
    config.keyAliasEnv,
    field: 'keyAliasEnv',
  );
  final keyPasswordEnv = validateAndroidEnvVarName(
    config.keyPasswordEnv,
    field: 'keyPasswordEnv',
  );

  String normalizeEnvKey(String name) =>
      effectiveHost.isWindows ? name.toLowerCase() : name;

  final envNames = <String>{
    normalizeEnvKey(storePathEnv),
    normalizeEnvKey(storePasswordEnv),
    normalizeEnvKey(keyAliasEnv),
    normalizeEnvKey(keyPasswordEnv),
  };
  if (envNames.length != 4) {
    throw const SecretException(
      'Android signing environment variable names (`storePathEnv`, '
      '`storePasswordEnv`, `keyAliasEnv`, `keyPasswordEnv`) must be distinct',
    );
  }
  if (config.writeScratchKeyProperties) {
    if (config.keystoreFileName.trim().toLowerCase() == 'key.properties') {
      throw const SecretException(
        'Android `keystoreFileName` must not be `key.properties` when '
        '`writeScratchKeyProperties` is `true`',
      );
    }
    for (final reserved in const [
      androidKeyPropertiesPathEnvVar,
      gradleKeyPropertiesProjectEnvVar,
    ]) {
      if (envNames.contains(normalizeEnvKey(reserved))) {
        throw SecretException(
          'Android signing environment variable names must not collide with '
          '`$reserved` when `writeScratchKeyProperties` is `true`',
        );
      }
    }
  }

  return context.withScratchDir((scratchDir) async {
    final storePassword = await resolveSecretString(
      context,
      config.storePassword,
      host: effectiveHost,
    );
    if (storePassword.isEmpty || storePassword.contains('\x00')) {
      throw const SecretException(
        'Android keystore `storePassword` must be non-empty and contain no '
        'NUL bytes',
      );
    }

    final rawAlias = await resolveSecretString(
      context,
      config.keyAlias,
      host: effectiveHost,
    );
    final keyAlias = rawAlias.trim();
    if (keyAlias.isEmpty ||
        keyAlias.startsWith('-') ||
        keyAlias.contains('\n') ||
        keyAlias.contains('\r') ||
        keyAlias.contains('\x00')) {
      throw const SecretException(
        'Android keystore `keyAlias` must be a non-empty single-line value '
        'not starting with `-`',
      );
    }

    final keyPassword = await resolveSecretString(
      context,
      config.keyPassword,
      host: effectiveHost,
    );
    if (keyPassword.isEmpty || keyPassword.contains('\x00')) {
      throw const SecretException(
        'Android keystore `keyPassword` must be non-empty and contain no NUL '
        'bytes',
      );
    }

    emitCiMask(context, storePassword, host: effectiveHost);
    emitCiMask(context, keyPassword, host: effectiveHost);
    emitCiMask(context, keyAlias, host: effectiveHost);

    final keystoreFile = await materializeSecretFile(
      context,
      config.keystore,
      scratchDir,
      config.keystoreFileName,
      host: effectiveHost,
    );
    if (keystoreFile.lengthSync() == 0) {
      throw const SecretException('Android keystore file is empty');
    }

    File? keyPropertiesFile;
    if (config.writeScratchKeyProperties) {
      final propsText = formatAndroidKeyProperties(
        storeFile: keystoreFile.path,
        storePassword: storePassword,
        keyAlias: keyAlias,
        keyPassword: keyPassword,
      );
      keyPropertiesFile = await materializeSecretFile(
        context,
        InlineSecret(propsText),
        scratchDir,
        'key.properties',
        host: effectiveHost,
      );
    }

    if (verifyKeystore) {
      await _verifyKeystoreWithKeytool(
        context,
        scratchDir: scratchDir,
        keystoreFile: keystoreFile,
        keyAlias: keyAlias,
        storePassword: storePassword,
        keyPassword: keyPassword,
      );
    }

    final signingEnv = <String, String>{
      storePathEnv: keystoreFile.path,
      storePasswordEnv: storePassword,
      keyAliasEnv: keyAlias,
      keyPasswordEnv: keyPassword,
      if (keyPropertiesFile != null) ...{
        androidKeyPropertiesPathEnvVar: keyPropertiesFile.path,
        gradleKeyPropertiesProjectEnvVar: keyPropertiesFile.path,
      },
    };

    final session = AndroidSigningSession(
      keystoreFile: keystoreFile,
      env: signingEnv,
      keyPropertiesFile: keyPropertiesFile,
      keyAlias: keyAlias,
    );
    return body(session);
  }, prefix: 'xtask_android_sign_');
});

/// Verifies the cryptographic signature of an Android `.apk` or `.aab`
/// artifact.
///
/// Uses `apksigner verify` for `.apk` files (with an optional fallback to
/// `jarsigner -verify -strict` when [fallbackToJarsigner] is `true` and
/// `apksigner` is missing) and `jarsigner -verify -strict` for `.aab` files.
/// `apksigner` is looked up on `PATH` first, then in the highest
/// `build-tools/<version>` under `ANDROID_HOME` and `ANDROID_SDK_ROOT`.
/// Preserves [ExitCode.missingTool] (`3`) when the required tool is absent.
Future<void> verifyAndroidSignature(
  VerbContext context,
  String artifactPath, {
  bool fallbackToJarsigner = false,
  ShipHost? host,
}) async {
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted before verifying Android artifact signature',
    );
  }
  final resolvedPath = resolveAgainstRoot(
    context,
    artifactPath,
    label: 'Android artifact path',
  );
  final file = File(resolvedPath);
  if (!file.existsSync()) {
    throw ShipException(
      'Android artifact `$artifactPath` does not exist',
      exitCode: ExitCode.invalidFile,
    );
  }

  final ext = p.extension(resolvedPath).toLowerCase();
  if (ext == '.apk') {
    var apksigner = 'apksigner';
    try {
      apksigner = ensureToolAvailable(
        context,
        'apksigner',
        workingDirectory: context.root,
        installHint:
            'install Android SDK Build-Tools or pass '
            '`fallbackToJarsigner: true` to fall back to `jarsigner`',
      );
    } on ShipException catch (error) {
      if (error.exitCode != ExitCode.missingTool) {
        rethrow;
      }
      // Build-tools is rarely on PATH, but the SDK that holds it is usually
      // named by an environment variable.
      final inSdk = findApksignerInAndroidSdk(
        host ?? ShipHost.current(),
        env: context.env,
      );
      if (inSdk != null) {
        apksigner = inSdk;
      } else if (fallbackToJarsigner) {
        await _verifyWithJarsigner(context, artifactPath, resolvedPath);
        return;
      } else {
        rethrow;
      }
    }
    final result = await context.capture([
      apksigner,
      'verify',
      resolvedPath,
    ], workingDirectory: context.root);
    if (context.isInterrupted) {
      throw const ShipException('interrupted while verifying APK signature');
    }
    if (result.exitCode == ExitCode.success) {
      return;
    }
    if (result.exitCode == ExitCode.missingTool) {
      if (!fallbackToJarsigner) {
        throw const ShipException(
          '`apksigner` was not found on PATH or in the Android SDK '
          'build-tools; install Android SDK Build-Tools or pass '
          '`fallbackToJarsigner: true` to fall back to `jarsigner`',
          exitCode: ExitCode.missingTool,
        );
      }
      await _verifyWithJarsigner(context, artifactPath, resolvedPath);
      return;
    }
    final detail = summarizeProcessOutput(result);
    throw ShipException(
      'APK signature verification failed for `$artifactPath` '
      '(`apksigner verify` exit ${result.exitCode})'
      '${detail.isEmpty ? '' : ': $detail'}',
    );
  }

  if (ext == '.aab') {
    await _verifyWithJarsigner(context, artifactPath, resolvedPath);
    return;
  }

  throw ShipException(
    'unsupported Android artifact `$artifactPath`: expected `.aab` or `.apk`',
    exitCode: ExitCode.invalidFile,
  );
}

Future<void> _verifyKeystoreWithKeytool(
  VerbContext context, {
  required Directory scratchDir,
  required File keystoreFile,
  required String keyAlias,
  required String storePassword,
  required String keyPassword,
}) async {
  ensureToolAvailable(
    context,
    'keytool',
    workingDirectory: scratchDir.path,
    installHint: 'install a JDK or pass `verifyKeystore: false`',
  );
  final result = await context.capture(
    [
      'keytool',
      '-list',
      '-keystore',
      keystoreFile.path,
      '-alias',
      keyAlias,
      '-storepass:env',
      keytoolStorePasswordEnvVar,
    ],
    workingDirectory: scratchDir.path,
    env: {keytoolStorePasswordEnvVar: storePassword},
  );
  if (context.isInterrupted) {
    throw const ShipException('interrupted while verifying Android keystore');
  }
  if (result.exitCode == ExitCode.success) {
    return;
  }
  if (result.exitCode == ExitCode.missingTool) {
    throw const ShipException(
      '`keytool` was not found on PATH; install a JDK or pass '
      '`verifyKeystore: false`',
      exitCode: ExitCode.missingTool,
    );
  }
  final detail = redactSecrets(summarizeProcessOutput(result), [
    storePassword,
    keyPassword,
    keyAlias,
  ]);
  throw SecretException(
    'Android keystore verification failed (`keytool -list` exit '
    '${result.exitCode})${detail.isEmpty ? '' : ': $detail'}',
  );
}

Future<void> _verifyWithJarsigner(
  VerbContext context,
  String displayPath,
  String resolvedPath,
) async {
  ensureToolAvailable(
    context,
    'jarsigner',
    workingDirectory: context.root,
    installHint: 'install a JDK to verify Android signatures',
  );
  final result = await context.capture([
    'jarsigner',
    '-J-Duser.language=en',
    '-J-Duser.country=US',
    '-verify',
    '-strict',
    resolvedPath,
  ], workingDirectory: context.root);
  if (context.isInterrupted) {
    throw const ShipException(
      'interrupted while verifying Android artifact signature',
    );
  }
  if (result.exitCode == ExitCode.missingTool) {
    throw const ShipException(
      '`jarsigner` was not found on PATH; install a JDK to verify Android '
      'signatures',
      exitCode: ExitCode.missingTool,
    );
  }

  final stdoutLower = result.stdout.toLowerCase();
  final combinedLower = '${result.stdout}\n${result.stderr}'.toLowerCase();
  final hasVerified = stdoutLower.contains('jar verified');
  final isUnsigned = combinedLower.contains('jar is unsigned');

  // `jarsigner -verify -strict` exits with a bit mask (OpenJDK 17 and 21,
  // src/jdk.jartool/share/classes/sun/security/tools/jarsigner/Main.java,
  // end of `run`): 4 is any of a disabled algorithm, an invalid certificate
  // chain, an expired or not yet valid certificate, or a self-signed signer
  // (which a real upload keystore is); 8 is a key-usage problem; 16 is
  // unsigned entries; 32 is an alias mismatch; 64 is an invalid TSA chain.
  // Bit 2 is never set, and 1 is any other error. 4 covers expiry as well as
  // self-signing, so the message of the `Error:` section tells them apart:
  // "jar verified, with signer errors." and, for an expired or not yet valid
  // certificate, "... signer certificate has expired." / "... is not yet
  // valid." (Resources.java). A signature made with a disabled algorithm
  // prints "The jar will be treated as unsigned ..." and no "jar verified".
  // Legacy algorithms are warnings without an exit bit, worded "... is
  // considered a security risk. ... will be disabled in a future update."
  const warningBits = 4 | 8;
  if (result.exitCode & ~warningBits == 0 && hasVerified && !isUnsigned) {
    const disallowedWarnings = <String>[
      'has expired',
      'not yet valid',
      'treated as unsigned',
      'considered a security risk',
    ];
    if (!disallowedWarnings.any(combinedLower.contains)) {
      return;
    }
  }

  final detail = summarizeProcessOutput(result);
  throw ShipException(
    'Android signature verification failed for `$displayPath` '
    '(`jarsigner -verify -strict` exit ${result.exitCode})'
    '${detail.isEmpty ? '' : ': $detail'}',
  );
}

/// Finds `apksigner` in the highest `build-tools/<version>` directory that has
/// it, under `ANDROID_HOME` and then `ANDROID_SDK_ROOT`; `null` when there is
/// none.
String? findApksignerInAndroidSdk(ShipHost host, {Map<String, String>? env}) {
  final fileName = host.isWindows ? 'apksigner.bat' : 'apksigner';
  for (final variable in const ['ANDROID_HOME', 'ANDROID_SDK_ROOT']) {
    final sdk = host.envValue(variable, env: env);
    if (sdk == null || sdk.trim().isEmpty) {
      continue;
    }
    final buildTools = Directory(p.join(sdk, 'build-tools'));
    if (!buildTools.existsSync()) {
      continue;
    }
    final versions = <(List<int>, Directory)>[];
    final List<FileSystemEntity> listing;
    try {
      listing = buildTools.listSync();
    } on FileSystemException {
      continue;
    }
    for (final entry in listing.whereType<Directory>()) {
      final parts = p.basename(entry.path).split('.');
      final numbers = parts.map(int.tryParse).toList();
      if (numbers.contains(null)) {
        continue;
      }
      versions.add((numbers.cast<int>(), entry));
    }
    versions.sort((a, b) {
      for (var i = 0; i < a.$1.length && i < b.$1.length; i++) {
        final byPart = b.$1[i].compareTo(a.$1[i]);
        if (byPart != 0) {
          return byPart;
        }
      }
      return b.$1.length.compareTo(a.$1.length);
    });
    for (final (_, dir) in versions) {
      final candidate = File(p.join(dir.path, fileName));
      if (candidate.existsSync()) {
        return candidate.path;
      }
    }
  }
  return null;
}
