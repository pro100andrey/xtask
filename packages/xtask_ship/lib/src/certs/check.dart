/// `certsCheck`.
library;

import 'package:xtask/xtask.dart';

import '../apple/asc_auth.dart';
import '../apple/asc_connection.dart';
import '../apple/provisioning.dart';
import '../common/errors.dart';
import '../common/platform.dart';
import '../common/secret.dart';
import '../common/ship_verb.dart';
import '../vault/audit.dart';
import '../vault/metadata.dart';
import '../vault/vault.dart';
import 'config.dart';
import 'entries.dart';
import 'shared.dart';

/// `do:` verb wrapping [checkCertificates].
Verb certsCheck(
  CertCheckConfig config, {
  AscConnection connection = const AscConnection(),
  DateTime Function()? now,
  ShipHost? host,
}) => shipVerb(
  'certsCheck',
  (context) => checkCertificates(
    context,
    config,
    connection: connection,
    now: now,
    host: host,
  ),
);

/// Audits expiration health across all entries in [CertVault] (Apple, Android,
/// and Windows) and optionally live App Store Connect portal certificates and
/// provisioning profiles when [CertCheckConfig.ascApiKey] is supplied.
///
/// Logs an aligned status table via [VerbContext.log] and returns the report
/// when every entry is valid. Throws a [ShipException] with
/// [ExitCode.taskFailed] (`1`), whose message is the summary and what the
/// configured targets miss, if any entry is expired, invalid, or expiring
/// within [CertCheckConfig.warnBeforeExpiry].
///
/// Entries expire against [now]; [connection] is how App Store Connect is
/// reached.
Future<CertAuditReport> checkCertificates(
  VerbContext context,
  CertCheckConfig config, {
  AscConnection connection = const AscConnection(),
  DateTime Function()? now,
  ShipHost? host,
}) async {
  if (context.isInterrupted) {
    throw const ShipException('certificate check interrupted before starting');
  }
  if (config.warnBeforeExpiry < Duration.zero) {
    throw const ShipException(
      'warnBeforeExpiry must not be negative',
      exitCode: ExitCode.invalidFile,
    );
  }

  final effectiveHost = host ?? ShipHost.current();
  final clock = now ?? DateTime.now;

  final CertAuditReport report;
  final String summary;
  final certificateIssues = <String>[];
  try {
    validateTargets(config.appleTargets);

    final passphrase = await resolveSecretString(
      context,
      config.passphrase,
      host: effectiveHost,
    );
    emitCiMask(context, passphrase, host: effectiveHost);

    final vaultFindings = await withVaultBackend(
      context,
      config.vault,
      readonly: true,
      host: effectiveHost,
      body: (backend) async {
        final vault = CertVault(
          backend: backend,
          passphrase: passphrase,
          format: config.format,
        );
        final report = await vault.auditExpirations(
          warnBefore: config.warnBeforeExpiry,
          now: clock,
          platform: config.platform,
        );
        if (config.appleTargets.isNotEmpty &&
            (config.platform ?? VaultPlatform.apple) == VaultPlatform.apple) {
          final certEntries = await loadVaultCertificates(
            vault,
            await vault.listMetadata(platform: VaultPlatform.apple),
          );
          // A vault with no certificate of a type has nothing to choose from:
          // targets also just scope the App Store Connect audit.
          certificateIssues.addAll([
            for (final target in config.appleTargets)
              if (certificatesOfType(
                certEntries,
                target.certificateType,
              ).isNotEmpty)
                ?readonlyCertificate(certEntries, target).issue,
          ]);
        }
        return report.findings;
      },
    );

    final allFindings = <CertAuditFinding>[...vaultFindings];

    if (config.ascApiKey case final apiKey?
        when config.platform == null ||
            config.platform == VaultPlatform.apple) {
      await withAscClient<void>(
        context,
        apiKey,
        (ascClient) async {
          final provisioning = AppleProvisioningClient(ascClient);
          final currentTime = clock().toUtc();

          final List<AscCertificate> liveCerts;
          final List<AscProfile> liveProfiles;
          if (config.auditWholeTeam) {
            liveCerts = await provisioning.listCertificates(context);
            liveProfiles = await provisioning.listProfiles(context);
          } else if (config.appleTargets.isEmpty) {
            context.log(
              'no appleTargets configured; skipping the App Store Connect '
              'audit (set auditWholeTeam to audit the whole team)',
            );
            liveCerts = const [];
            liveProfiles = const [];
          } else {
            final certTypes = {
              for (final target in config.appleTargets) target.certificateType,
            };
            final profiled = config.appleTargets
                .whereType<AppleCertSyncTarget>();
            final profileKeys = {
              for (final target in profiled)
                (target.profileType, target.profileName),
            };
            final seenCerts = <String>{};
            liveCerts = [
              for (final type in certTypes)
                for (final cert in await provisioning.listCertificates(
                  context,
                  type: type,
                ))
                  if (seenCerts.add(cert.id)) cert,
            ];
            final seenProfiles = <String>{};
            liveProfiles = [
              for (final profileType in {
                for (final target in profiled) target.profileType,
              })
                for (final profile in await provisioning.listProfiles(
                  context,
                  profileType: profileType,
                ))
                  if (profileKeys.contains((profileType, profile.name)) &&
                      seenProfiles.add(profile.id))
                    profile,
            ];
          }
          for (final cert in liveCerts) {
            allFindings.add(
              CertAuditFinding.evaluate(
                now: currentTime,
                warnBefore: config.warnBeforeExpiry,
                path: 'asc://certificates/${cert.id}',
                metadata: CertMetadata(
                  id: cert.id,
                  platform: VaultPlatform.apple,
                  kind: VaultEntryKind.appleCertificate,
                  identifier: cert.rawCertificateType,
                  displayName: cert.name,
                  serialNumber: cert.serialNumber.isEmpty
                      ? null
                      : cert.serialNumber,
                  expiresAt: cert.expirationDate,
                  extra: {'certificateType': cert.rawCertificateType},
                ),
              ),
            );
          }

          for (final profile in liveProfiles) {
            allFindings.add(
              CertAuditFinding.evaluate(
                now: currentTime,
                warnBefore: config.warnBeforeExpiry,
                path: 'asc://profiles/${profile.id}',
                metadata: CertMetadata(
                  id: profile.id,
                  platform: VaultPlatform.apple,
                  kind: VaultEntryKind.appleProfile,
                  identifier: profile.name,
                  displayName: profile.name,
                  expiresAt: profile.expirationDate,
                  extra: {
                    'profileType': profile.rawProfileType,
                    'profileState': profile.profileState,
                    'uuid': profile.uuid,
                  },
                ),
                active: profile.isActive,
              ),
            );
          }
        },
        host: effectiveHost,
        transport: connection.transport,
        signer: connection.jwtSigner,
        baseUri: connection.baseUri,
        now: connection.now,
        sleep: connection.sleep,
      );
    }

    report = CertAuditReport(allFindings);
    for (final line in report.formatTable().split('\n')) {
      context.log(line);
    }
    summary =
        'audit summary: ${report.valid.length} valid, '
        '${report.expiringSoon.length} expiring soon, '
        '${report.expired.length} expired, '
        '${report.invalid.length} invalid';
  } on ShipException catch (error) {
    throw ShipException(
      'certsCheck error: ${error.message}',
      exitCode: error.exitCode,
      cause: error,
    );
  } on FormatException catch (error) {
    throw ShipException(
      'certsCheck invalid data: ${error.message}',
      exitCode: ExitCode.invalidFile,
      cause: error,
    );
  }

  final verdict = [
    summary,
    for (final issue in certificateIssues) 'certsCheck: $issue',
  ].join('\n');
  if (report.hasIssues || certificateIssues.isNotEmpty) {
    throw ShipException(verdict);
  }
  context.log(verdict);
  return report;
}
