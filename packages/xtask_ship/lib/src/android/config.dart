/// Configuration types for Android signing, builds, and Google Play
/// Developer API v3 releases.
library;

import 'package:xtask/xtask.dart';

import '../common/errors.dart';
import '../common/platform.dart';
import '../common/secret.dart';

final _androidPackageNamePattern = RegExp(
  r'^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$',
);
final _envVarNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// Environment variable set alongside `ORG_GRADLE_PROJECT_keyPropertiesPath`
/// when a scratch `key.properties` file is generated for signing/building.
const androidKeyPropertiesPathEnvVar = 'ANDROID_KEY_PROPERTIES_PATH';

/// Gradle project-property environment variable automatically read by Gradle
/// as `-PkeyPropertiesPath=<path>`.
const gradleKeyPropertiesProjectEnvVar = 'ORG_GRADLE_PROJECT_keyPropertiesPath';

/// Validates an Android application ID / package name (for example
/// `com.example.app`).
///
/// Throws a [ShipException] with [ExitCode.invalidFile] when invalid.
String validateAndroidPackageName(String packageName) {
  final trimmed = packageName.trim();
  if (trimmed != packageName ||
      trimmed.isEmpty ||
      !_androidPackageNamePattern.hasMatch(trimmed)) {
    throw ShipException(
      'invalid Android packageName `$packageName`: expected a dot-separated '
      'application ID such as `com.example.app`',
      exitCode: ExitCode.invalidFile,
    );
  }
  return trimmed;
}

/// Validates a POSIX/Windows environment variable name used for injecting
/// signing secrets into child processes.
String validateAndroidEnvVarName(String name, {required String field}) {
  if (name.isEmpty || !_envVarNamePattern.hasMatch(name)) {
    throw SecretException(
      'invalid environment variable name `$name` for `$field`: expected '
      '`[A-Za-z_][A-Za-z0-9_]*`',
    );
  }
  return name;
}

/// Android release keystore credential and environment-variable configuration.
///
/// Secrets are resolved at signing time and injected into per-call child
/// process environments (never command-line arguments), optionally alongside a
/// temporary `key.properties` inside the scratch directory so the repository
/// working tree is never mutated.
final class AndroidKeystoreConfig {
  /// Creates an [AndroidKeystoreConfig] from explicit [SecretSource]s.
  const AndroidKeystoreConfig({
    required SecretSource keystore,
    required SecretSource storePassword,
    required SecretSource keyAlias,
    required SecretSource keyPassword,
    this.storePathEnv = defaultStorePathEnv,
    this.storePasswordEnv = defaultStorePasswordEnv,
    this.keyAliasEnv = defaultKeyAliasEnv,
    this.keyPasswordEnv = defaultKeyPasswordEnv,
    this.writeScratchKeyProperties = false,
    this.keystoreFileName = defaultKeystoreFileName,
  }) : _sources = (
         keystore: keystore,
         storePassword: storePassword,
         keyAlias: keyAlias,
         keyPassword: keyPassword,
       ),
       _envSpec = null;

  /// Creates an [AndroidKeystoreConfig] reading signing secrets from
  /// environment variables.
  ///
  /// Defaults to base64-encoded `ANDROID_KEYSTORE_BASE64`,
  /// `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, and
  /// `ANDROID_KEY_PASSWORD`.
  const AndroidKeystoreConfig.env({
    String keystore = defaultKeystoreBase64Env,
    SecretEncoding keystoreEncoding = SecretEncoding.base64,
    String storePassword = defaultStorePasswordEnv,
    String keyAlias = defaultKeyAliasEnv,
    String keyPassword = defaultKeyPasswordEnv,
    this.storePathEnv = defaultStorePathEnv,
    this.storePasswordEnv = defaultStorePasswordEnv,
    this.keyAliasEnv = defaultKeyAliasEnv,
    this.keyPasswordEnv = defaultKeyPasswordEnv,
    this.writeScratchKeyProperties = false,
    this.keystoreFileName = defaultKeystoreFileName,
  }) : _sources = null,
       _envSpec = (
         keystore: keystore,
         keystoreEncoding: keystoreEncoding,
         storePassword: storePassword,
         keyAlias: keyAlias,
         keyPassword: keyPassword,
       );

  /// Default environment variable holding a base64-encoded keystore in CI.
  static const defaultKeystoreBase64Env = 'ANDROID_KEYSTORE_BASE64';

  /// Default environment variable exported with the materialized keystore path.
  static const defaultStorePathEnv = 'ANDROID_KEYSTORE_PATH';

  /// Default environment variable for the keystore password.
  static const defaultStorePasswordEnv = 'ANDROID_KEYSTORE_PASSWORD';

  /// Default environment variable for the signing key alias.
  static const defaultKeyAliasEnv = 'ANDROID_KEY_ALIAS';

  /// Default environment variable for the signing key password.
  static const defaultKeyPasswordEnv = 'ANDROID_KEY_PASSWORD';

  /// Default flat file name for the materialized keystore inside scratch.
  static const defaultKeystoreFileName = 'release.keystore';

  final ({
    SecretSource keystore,
    SecretSource storePassword,
    SecretSource keyAlias,
    SecretSource keyPassword,
  })?
  _sources;

  final ({
    String keystore,
    SecretEncoding keystoreEncoding,
    String storePassword,
    String keyAlias,
    String keyPassword,
  })?
  _envSpec;

  /// Source of the JKS or PKCS#12 keystore binary.
  SecretSource get keystore =>
      _sources?.keystore ??
      EnvSecret(_envSpec!.keystore, encoding: _envSpec.keystoreEncoding);

  /// Source of the keystore password (`storePassword`).
  SecretSource get storePassword =>
      _sources?.storePassword ?? EnvSecret(_envSpec!.storePassword);

  /// Source of the signing key alias (`keyAlias`).
  SecretSource get keyAlias =>
      _sources?.keyAlias ?? EnvSecret(_envSpec!.keyAlias);

  /// Source of the signing key password (`keyPassword`).
  SecretSource get keyPassword =>
      _sources?.keyPassword ?? EnvSecret(_envSpec!.keyPassword);

  /// Environment variable name populated with the materialized keystore path.
  final String storePathEnv;

  /// Environment variable name populated with the keystore password.
  final String storePasswordEnv;

  /// Environment variable name populated with the key alias.
  final String keyAliasEnv;

  /// Environment variable name populated with the key password.
  final String keyPasswordEnv;

  /// Whether to also write an escaped `key.properties` file inside the scratch
  /// directory (mode `0600` on POSIX) for Gradle builds that read a properties
  /// file via `ANDROID_KEY_PROPERTIES_PATH`,
  /// `ORG_GRADLE_PROJECT_keyPropertiesPath`, or `-PkeyPropertiesPath=...`.
  final bool writeScratchKeyProperties;

  /// Flat file name used when materializing [keystore] inside scratch.
  final String keystoreFileName;

  /// Refuses variable names and a [keystoreFileName] no signing session can
  /// use, before any secret is read. [host] decides whether the names are
  /// compared without regard to case, and defaults to the current one.
  ///
  /// Throws a [SecretException].
  void validate({ShipHost? host}) {
    final isWindows = (host ?? ShipHost.current()).isWindows;
    validateAndroidEnvVarName(
      storePathEnv,
      field: 'storePathEnv',
    );
    validateAndroidEnvVarName(
      storePasswordEnv,
      field: 'storePasswordEnv',
    );
    validateAndroidEnvVarName(
      keyAliasEnv,
      field: 'keyAliasEnv',
    );
    validateAndroidEnvVarName(
      keyPasswordEnv,
      field: 'keyPasswordEnv',
    );

    String normalizeEnvKey(String name) =>
        isWindows ? name.toLowerCase() : name;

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
    if (writeScratchKeyProperties) {
      if (keystoreFileName.trim().toLowerCase() == 'key.properties') {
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
  }

  @override
  String toString() =>
      'AndroidKeystoreConfig('
      'storePathEnv: $storePathEnv, '
      'storePasswordEnv: $storePasswordEnv, '
      'keyAliasEnv: $keyAliasEnv, '
      'keyPasswordEnv: $keyPasswordEnv, '
      'writeScratchKeyProperties: $writeScratchKeyProperties)';
}

/// Top-level description of an Android application target.
final class AndroidApp {
  /// Creates an [AndroidApp].
  const AndroidApp({
    required this.packageName,
    this.projectDir = '.',
    this.keystore,
    this.flavor,
  });

  /// Android application ID (for example `com.example.app`).
  final String packageName;

  /// Path to the Flutter or Android project directory relative to
  /// [VerbContext.root] (defaults to `'.'`).
  final String projectDir;

  /// Optional release signing configuration.
  final AndroidKeystoreConfig? keystore;

  /// Optional Gradle product flavor name.
  final String? flavor;
}
