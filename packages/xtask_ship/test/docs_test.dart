import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:xtask/xtask.dart';
import 'package:xtask_ship/src/vault/backend.dart' show MemoryVaultBackend;
import 'package:xtask_ship/xtask_ship.dart';

import 'guide/sync_then_build.dart' as guide;
import 'guide/sync_then_build_pkg.dart' as pkg;
import 'support/verb_context.dart';

/// What only this package promises of its documents: that every verb has an
/// example, that the README's quick start is `example/`, and that the syncs they
/// show export what their builds read.
///
/// What every package promises — links, YAML, and Dart blocks that are
/// analyzed code of `test/guide/` — is checked for all of them by
/// `packages/xtask/test/docs_test.dart`.
void main() {
  final docPages =
      Directory('doc')
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.md'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final pages = [File('README.md'), ...docPages];

  List<String> dartBlocks(File page) => RegExp(
    r'^```dart\n(.*?)^```',
    multiLine: true,
    dotAll: true,
  ).allMatches(page.readAsStringSync()).map((match) => match[1]!).toList();

  test('every verb has an example in Dart', () {
    final code = pages.expand(dartBlocks).join();
    for (final verb in [
      'appleBuildIpa',
      'appleBuildMacosPkg',
      'appleBuildMacosArchive',
      'appleNotarize',
      'appStoreUpload',
      'androidBuildBundle',
      'androidBuildApk',
      'googlePlayUpload',
      'windowsBuildMsix',
      'windowsBuildInstaller',
      'microsoftStoreUpload',
      'microsoftStoreCliUpload',
      'directReleaseUpload',
      'certsSync',
      'certsCheck',
      'appleDevicesRegister',
    ]) {
      expect(code, contains('$verb('), reason: verb);
    }
  });

  test("the README's quick start is the code in example/", () {
    final readme = File('README.md').readAsStringSync();
    for (final (language, path) in [
      ('dart', 'example/bin/xtask.dart'),
      ('yaml', 'example/xtask.yaml'),
    ]) {
      expect(
        readme,
        contains('```$language\n${File(path).readAsStringSync()}```'),
        reason: path,
      );
    }
  });

  for (final (name, config, app) in [
    ('build', guide.certSync, guide.iosApp),
    ('.pkg', pkg.certSync, pkg.macApp),
  ]) {
    test('the sync of the $name example writes every file its build '
        'reads', () async {
      final root = Directory.systemTemp.createTempSync('xtask_ship_docs_');
      addTearDown(() => root.deleteSync(recursive: true));
      final backend = MemoryVaultBackend();
      for (final (index, target) in config.appleTargets.indexed) {
        await _seedVault(backend, target, id: 'CERT$index');
      }
      final log = <String>[];
      final context = testContext(root: root.path, logs: log);

      final code = await certsSync(
        CertSyncConfig.backend(
          backend: backend,
          passphrase: const InlineSecret('passphrase'),
          appleTargets: config.appleTargets,
          exportDirectory: config.exportDirectory,
        ),
        now: () => DateTime.utc(2026, 12),
      )(context);

      expect(code, ExitCode.success, reason: log.join('\n'));
      final signing = app.signing!;
      final read = [
        signing.certificateP12,
        signing.certificatePassword,
        ?signing.installerCertificateP12,
        ?signing.installerCertificatePassword,
        ...signing.provisioningProfiles,
      ];
      for (final source in read) {
        final path = (source as FileSecret).path;
        expect(
          File(p.join(root.path, path)).existsSync(),
          isTrue,
          reason: path,
        );
      }
    });
  }
}

/// What a sync with `readonly: false` would have left in the vault for
/// [target]: the certificate [id], and the profile of a target that has one.
Future<void> _seedVault(
  VaultBackend backend,
  AppleSyncTarget target, {
  required String id,
}) async {
  final vault = CertVault(backend: backend, passphrase: 'passphrase');
  final type = target.certificateType.apiValue.toLowerCase();
  final certPath = CertVault.appleCertPath(type, id);
  final p12Path = CertVault.appleP12Path(type, id);
  for (final path in [certPath, p12Path, '$p12Path.pass']) {
    await vault.writeBytes(path, Uint8List.fromList([1]));
  }
  await vault.writeMetadata(
    certPath,
    CertMetadata(
      id: id,
      platform: VaultPlatform.apple,
      kind: VaultEntryKind.appleCertificate,
      identifier: target.bundleId,
      displayName: 'Apple Distribution',
      expiresAt: DateTime.utc(2027, 6),
      teamId: target.teamId,
      extra: {
        'certificateType': target.certificateType.apiValue,
        'p12Path': p12Path,
        'p12PassPath': '$p12Path.pass',
      },
    ),
  );
  if (target is! AppleCertSyncTarget) {
    return;
  }
  final profilePath = CertVault.appleProfilePath(
    target.profileType.apiValue.toLowerCase(),
    target.bundleId,
    extension: target.profileType.fileExtension,
  );
  await vault.writeBytes(profilePath, Uint8List.fromList([1]));
  await vault.writeMetadata(
    profilePath,
    CertMetadata(
      id: 'PROF',
      platform: VaultPlatform.apple,
      kind: VaultEntryKind.appleProfile,
      identifier: target.bundleId,
      displayName: target.profileName,
      expiresAt: DateTime.utc(2027, 6),
      teamId: target.teamId,
      extra: {
        'profileType': target.profileType.apiValue,
        'certificateId': id,
      },
    ),
  );
}
