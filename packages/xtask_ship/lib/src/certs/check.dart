/// `certsCheck`.
library;

import 'package:xtask/xtask.dart';

import '../apple_provisioning.dart';
import '../asc_auth.dart';
import '../cert_vault.dart';
import '../crypto.dart';
import '../http_transport.dart';
import '../platform.dart';
import '../secret.dart';
import 'config.dart';
import 'entries.dart';
import 'shared.dart';

/// `do:` verb wrapping [checkCertificates].
Verb certsCheck(
  CertCheckConfig config, {
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  DateTime Function()? now,
  ShipHost? host,
}) =>
    (context) => checkCertificates(
      context,
      config,
      transport: transport,
      jwtSigner: jwtSigner,
      ascBaseUri: ascBaseUri,
      now: now,
      host: host,
    );

/// Audits expiration health across all entries in [CertVault] (Apple, Android,
/// and Windows) and optionally live App Store Connect portal certificates and
/// provisioning profiles when [CertCheckConfig.ascApiKey] is supplied.
///
/// Logs an aligned status table via [VerbContext.log] and returns
/// [ExitCode.success] (`0`) when every entry is valid or
/// [ExitCode.taskFailed] (`1`) if any entry is expired, invalid, or expiring
/// within [CertCheckConfig.warnBeforeExpiry].
Future<int> checkCertificates(
  VerbContext context,
  CertCheckConfig config, {
  ShipHttpTransport? transport,
  JwtSigner? jwtSigner,
  Uri? ascBaseUri,
  DateTime Function()? now,
  ShipHost? host,
  Future<void> Function(Duration delay)? sleep,
}) async {
  if (context.isInterrupted) {
    context.log('certificate check interrupted before starting');
    return ExitCode.taskFailed;
  }
  if (config.warnBeforeExpiry < Duration.zero) {
    context.log('warnBeforeExpiry must not be negative');
    return ExitCode.invalidFile;
  }

  final effectiveHost = host ?? ShipHost.current();
  final clock = now ?? DateTime.now;

  try {
    validateTargets(config.appleTargets);

    final passphrase = await resolveSecretString(
      context,
      config.passphrase,
      host: effectiveHost,
    );
    emitCiMask(context, passphrase, host: effectiveHost);

    final certificateIssues = <String>[];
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
          fastlaneCompatCipher: config.fastlaneCompatCipher,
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
            final profileKeys = {
              for (final target in config.appleTargets)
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
                for (final target in config.appleTargets) target.profileType,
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
            final (status, remaining) = _evaluateExpiry(
              cert.expirationDate,
              currentTime,
              config.warnBeforeExpiry,
            );
            allFindings.add(
              CertAuditFinding(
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
                status: status,
                remaining: remaining,
              ),
            );
          }

          for (final profile in liveProfiles) {
            final (expiryStatus, remaining) = _evaluateExpiry(
              profile.expirationDate,
              currentTime,
              config.warnBeforeExpiry,
            );
            final status = expiryStatus == CertHealthStatus.expired
                ? CertHealthStatus.expired
                : !profile.isActive
                ? CertHealthStatus.invalid
                : expiryStatus;
            allFindings.add(
              CertAuditFinding(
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
                status: status,
                remaining: remaining,
              ),
            );
          }
        },
        host: effectiveHost,
        transport: transport,
        signer: jwtSigner,
        baseUri: ascBaseUri,
        now: clock,
        sleep: sleep,
      );
    }

    allFindings.sort((a, b) {
      final severityCompare = _auditSeverity(
        a.status,
      ).compareTo(_auditSeverity(b.status));
      if (severityCompare != 0) {
        return severityCompare;
      }
      return a.path.compareTo(b.path);
    });

    final report = CertAuditReport(allFindings);
    for (final line in report.formatTable().split('\n')) {
      context.log(line);
    }
    context.log(
      'audit summary: ${report.valid.length} valid, '
      '${report.expiringSoon.length} expiring soon, '
      '${report.expired.length} expired, '
      '${report.invalid.length} invalid',
    );
    for (final issue in certificateIssues) {
      context.log('certsCheck: $issue');
    }
    return report.hasIssues || certificateIssues.isNotEmpty
        ? ExitCode.taskFailed
        : ExitCode.success;
  } on ShipException catch (error) {
    context.log('certsCheck error: ${error.message}');
    return error.exitCode;
  } on FormatException catch (error) {
    context.log('certsCheck invalid data: ${error.message}');
    return ExitCode.invalidFile;
  }
}

(CertHealthStatus, Duration?) _evaluateExpiry(
  DateTime? expiresAt,
  DateTime now,
  Duration warnBefore,
) {
  if (expiresAt == null) {
    return (CertHealthStatus.valid, null);
  }
  final remaining = expiresAt.toUtc().difference(now);
  if (remaining <= Duration.zero) {
    return (CertHealthStatus.expired, remaining);
  }
  if (remaining <= warnBefore) {
    return (CertHealthStatus.expiringSoon, remaining);
  }
  return (CertHealthStatus.valid, remaining);
}

int _auditSeverity(CertHealthStatus status) => switch (status) {
  CertHealthStatus.expired => 0,
  CertHealthStatus.invalid => 1,
  CertHealthStatus.expiringSoon => 2,
  CertHealthStatus.valid => 3,
};
