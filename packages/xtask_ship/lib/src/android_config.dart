/// Configuration types for Android signing, builds, and Google Play
/// Developer API v3 releases.
library;

import 'package:xtask/xtask.dart';

import 'common/errors.dart';
import 'platform.dart';
import 'release_notes.dart';
import 'secret.dart';

final _androidPackageNamePattern = RegExp(
  r'^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$',
);
final _playTrackNamePattern = RegExp(
  r'^[A-Za-z0-9][A-Za-z0-9._-]*(?::[A-Za-z0-9][A-Za-z0-9._-]*)?$',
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

/// Authentication strategy for the Google Play Developer API v3.
sealed class GooglePlayAuth {
  const GooglePlayAuth();
}

/// Service account JSON key authentication (RS256 JWT assertion exchanged for
/// an OAuth 2.0 bearer token at `token_uri`).
final class ServiceAccountPlayAuth extends GooglePlayAuth {
  /// Creates a [ServiceAccountPlayAuth] from [serviceAccountJson].
  const ServiceAccountPlayAuth(SecretSource serviceAccountJson)
    : _source = serviceAccountJson,
      _envSpec = null;

  /// Reads the service account JSON from environment variable [envVar].
  const ServiceAccountPlayAuth.env({
    String envVar = 'GOOGLE_PLAY_SERVICE_ACCOUNT_JSON',
    SecretEncoding encoding = SecretEncoding.utf8,
  }) : _source = null,
       _envSpec = (envVar: envVar, encoding: encoding);

  final SecretSource? _source;
  final ({String envVar, SecretEncoding encoding})? _envSpec;

  /// Source of the Google Cloud service account JSON document.
  SecretSource get serviceAccountJson =>
      _source ?? EnvSecret(_envSpec!.envVar, encoding: _envSpec.encoding);

  @override
  String toString() => 'ServiceAccountPlayAuth($serviceAccountJson)';
}

/// Short-lived OAuth 2.0 bearer access token authentication, ideal for GitHub
/// Actions OIDC Workload Identity Federation, with no JSON key stored.
final class OAuthTokenPlayAuth extends GooglePlayAuth {
  /// Creates an [OAuthTokenPlayAuth] from [accessToken].
  const OAuthTokenPlayAuth(SecretSource accessToken)
    : _source = accessToken,
      _envSpec = null;

  /// Reads the OAuth 2.0 access token from environment variable [envVar].
  const OAuthTokenPlayAuth.env({String envVar = 'GOOGLE_PLAY_ACCESS_TOKEN'})
    : _source = null,
      _envSpec = (envVar: envVar);

  final SecretSource? _source;
  final ({String envVar})? _envSpec;

  /// Source of the OAuth 2.0 bearer access token.
  SecretSource get accessToken => _source ?? EnvSecret(_envSpec!.envVar);

  @override
  String toString() => 'OAuthTokenPlayAuth($accessToken)';
}

/// Google Play release track identifier.
final class PlayTrack {
  const PlayTrack._(this.name);

  /// Creates a custom closed-testing or form-factor track identifier (for
  /// example `qa-staging`, `wear:production`, `automotive:beta`, `tv:qa`, or
  /// `google_play_games_pc:production`).
  ///
  /// The track name must be a non-empty safe identifier (`[A-Za-z0-9._-]+`,
  /// optionally prefixed with a single `<formFactor>:` segment, each segment
  /// starting with an alphanumeric character and without `..`). Use [validate]
  /// (invoked automatically by [GooglePlayTarget.validate]) for runtime
  /// enforcement.
  const PlayTrack.custom(this.name)
    : assert(name != '', 'PlayTrack name must not be empty'),
      assert(name != '.', 'PlayTrack name must not be `.`'),
      assert(name != '..', 'PlayTrack name must not be `..`');

  /// Standard internal testing track.
  static const internal = PlayTrack._('internal');

  /// Standard closed alpha track.
  static const alpha = PlayTrack._('alpha');

  /// Standard open beta track.
  static const beta = PlayTrack._('beta');

  /// Standard production track.
  static const production = PlayTrack._('production');

  /// Track name sent to the Google Play Developer API.
  final String name;

  /// Whether [name] is a valid, safe Google Play track identifier.
  bool get isValid =>
      name.isNotEmpty &&
      name.trim() == name &&
      !name.contains('..') &&
      _playTrackNamePattern.hasMatch(name);

  /// Validates [name], throwing a [ShipException] with [ExitCode.invalidFile]
  /// if it is empty or unsafe for URL path interpolation.
  void validate() {
    if (!isValid) {
      throw ShipException(
        'invalid Google Play track name `$name`: must be non-empty, match '
        '`[A-Za-z0-9][A-Za-z0-9._-]*(?::[A-Za-z0-9][A-Za-z0-9._-]*)?`, and '
        'not contain `..`',
        exitCode: ExitCode.invalidFile,
      );
    }
  }

  @override
  bool operator ==(Object other) => other is PlayTrack && other.name == name;

  @override
  int get hashCode => name.hashCode;

  @override
  String toString() => 'PlayTrack($name)';
}

/// Google Play track release status mapped to `androidpublisher/v3` strings.
enum PlayReleaseStatus {
  /// Full rollout (`completed`).
  completed('completed'),

  /// Draft release awaiting manual publishing (`draft`).
  draft('draft'),

  /// Staged rollout in progress (`inProgress`); requires `userFraction`.
  inProgress('inProgress'),

  /// Halted staged rollout (`halted`).
  halted('halted');

  const PlayReleaseStatus(this.apiValue);

  /// Exact enum string expected by Google Play Developer API v3.
  final String apiValue;
}

/// Longest release name Google Play accepts (50 characters; from the Play
/// Console's release-name field, not verified against the API reference).
const googlePlayReleaseNameMaxChars = 50;

/// Target configuration for uploading an Android App Bundle to Google Play.
final class GooglePlayTarget {
  /// Creates a [GooglePlayTarget].
  const GooglePlayTarget({
    required this.packageName,
    required this.auth,
    this.track = PlayTrack.internal,
    this.status = PlayReleaseStatus.completed,
    this.userFraction,
    this.inAppUpdatePriority,
    this.releaseNotes,
    this.mappingFile,
    this.nativeDebugSymbols,
    this.validateOnly = false,
    this.changesNotSentForReview = false,
    this.retryWithoutSendingForReview = false,
    this.cancelChangesInReview = true,
    this.releaseName,
  });

  /// Android application ID (for example `com.example.app`).
  final String packageName;

  /// Credentials used to authenticate with `androidpublisher/v3`.
  final GooglePlayAuth auth;

  /// Release track (defaults to [PlayTrack.internal]).
  final PlayTrack track;

  /// Release status (defaults to [PlayReleaseStatus.completed]).
  final PlayReleaseStatus status;

  /// Fraction of users eligible for a staged rollout (`0.0 < userFraction <
  /// 1.0`), required when [status] is [PlayReleaseStatus.inProgress].
  final double? userFraction;

  /// Optional Google Play in-app update priority (`0..5`).
  final int? inAppUpdatePriority;

  /// Optional localized release notes (validated against the 500-character
  /// Google Play limit before opening an edit).
  final ReleaseNotesSource? releaseNotes;

  /// Optional path to a ProGuard/R8 `mapping.txt` file to upload as a
  /// `proguard` deobfuscation file.
  final String? mappingFile;

  /// Optional path to a native debug symbols `.zip` archive to upload as a
  /// `nativeCode` deobfuscation file.
  final String? nativeDebugSymbols;

  /// When `true`, validates the edit via `:validate` and deletes it instead of
  /// calling `:commit`.
  final bool validateOnly;

  /// When `true`, appends `changesNotSentForReview=true` to `:commit`.
  final bool changesNotSentForReview;

  /// What to do when Google Play refuses the commit with "Changes cannot be
  /// sent for review automatically" (the changes of the app are no longer
  /// sent for review automatically, as after Google rejected an update).
  ///
  /// `false` fails the run and commits nothing. `true` commits the same edit
  /// again with `changesNotSentForReview=true`: the release is committed but
  /// NOT sent for review, and stays waiting for "Send for review" in Play
  /// Console (`GooglePlayUploadResult.sentForReview` is `false`).
  final bool retryWithoutSendingForReview;

  /// What the commit does when the app already has changes in review.
  ///
  /// `true` is Google Play's own default: those changes are taken out of
  /// review and sent again together with this release. `false` sends
  /// `changesInReviewBehavior=ERROR_IF_IN_REVIEW`, so the commit fails instead
  /// and the changes in review are left alone.
  final bool cancelChangesInReview;

  /// Optional human-readable release name shown in Google Play Console.
  final String? releaseName;

  /// Validates all static configuration fields before any API call is made.
  ///
  /// Throws a [ShipException] with [ExitCode.invalidFile] if any setting is
  /// invalid.
  void validate() {
    validateAndroidPackageName(packageName);
    track.validate();

    final fraction = userFraction;
    switch (status) {
      case PlayReleaseStatus.inProgress:
        if (fraction == null ||
            !fraction.isFinite ||
            fraction <= 0.0 ||
            fraction >= 1.0) {
          throw ShipException(
            'Google Play release with status `inProgress` requires '
            '`userFraction` strictly between 0.0 and 1.0, got $fraction',
            exitCode: ExitCode.invalidFile,
          );
        }
      case PlayReleaseStatus.halted:
        if (fraction != null &&
            (!fraction.isFinite || fraction <= 0.0 || fraction >= 1.0)) {
          throw ShipException(
            'Google Play `userFraction` must be strictly between 0.0 and 1.0, '
            'got $fraction',
            exitCode: ExitCode.invalidFile,
          );
        }
      case PlayReleaseStatus.completed:
      case PlayReleaseStatus.draft:
        if (fraction != null) {
          throw ShipException(
            'Google Play `userFraction` is only valid when status is '
            '`inProgress` (or `halted`), not `${status.apiValue}`',
            exitCode: ExitCode.invalidFile,
          );
        }
    }

    if (inAppUpdatePriority case final priority?) {
      if (priority < 0 || priority > 5) {
        throw ShipException(
          'Google Play `inAppUpdatePriority` must be between 0 and 5, got '
          '$priority',
          exitCode: ExitCode.invalidFile,
        );
      }
    }

    if (releaseName case final name?) {
      if (name.trim().isEmpty ||
          name.contains('\n') ||
          name.contains('\r') ||
          name.contains('\x00')) {
        throw const ShipException(
          'Google Play `releaseName` must be a non-empty single-line string',
          exitCode: ExitCode.invalidFile,
        );
      }
      if (name.length > googlePlayReleaseNameMaxChars) {
        throw ShipException(
          'Google Play `releaseName` is ${name.length} characters, over the '
          '$googlePlayReleaseNameMaxChars Google Play allows',
          exitCode: ExitCode.invalidFile,
        );
      }
    }
  }
}

/// Top-level description of an Android application target.
final class AndroidApp {
  /// Creates an [AndroidApp].
  const AndroidApp({
    required this.packageName,
    this.projectDir = '.',
    this.keystore,
    this.flavor,
    this.playTarget,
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

  /// Optional Google Play upload target.
  final GooglePlayTarget? playTarget;
}
