/// Which saved certificates and profiles a target may take.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:xtask/xtask.dart';

import '../apple/provisioning.dart';
import '../common/errors.dart';
import '../crypto/common.dart';
import '../crypto/der.dart';
import '../vault/audit.dart' show CertHealthStatus, expiryStatus;
import '../vault/metadata.dart';
import '../vault/vault.dart';
import 'config.dart';

final class VaultEntry {
  const VaultEntry({
    required this.path,
    required this.metadata,
    required this.teamId,
  });

  final String path;
  final CertMetadata metadata;

  /// The Apple team this entry is of, or `null` when nothing says.
  final String? teamId;
}

/// A saved Apple certificate and the other files its metadata names.
final class AppleVaultCertificate {
  AppleVaultCertificate.fromEntry(VaultEntry entry)
    : path = entry.path,
      keyPath = entry.metadata.extra['keyPath'],
      p12Path = entry.metadata.extra['p12Path'],
      p12PassPath = entry.metadata.extra['p12PassPath'];

  /// The vault path of the certificate itself.
  final String path;
  final String? keyPath;
  final String? p12Path;
  final String? p12PassPath;

  /// Reads every file the certificate consists of and answers with those that
  /// are absent or empty.
  Future<List<({String what, String path})>> missingBlobs(
    CertVault vault,
  ) async {
    final missing = <({String what, String path})>[];
    for (final blob in [
      (what: 'certificate', path: path),
      if (keyPath case final path?) (what: 'private key', path: path),
      if (p12Path case final path?) (what: 'PKCS#12', path: path),
      if (p12PassPath case final path?) (what: 'PKCS#12 password', path: path),
    ]) {
      final bytes = await vault.readBytes(blob.path);
      if (bytes == null || bytes.isEmpty) {
        missing.add(blob);
      }
    }
    return missing;
  }
}

final class ResolvedAppleTarget {
  const ResolvedAppleTarget({
    required this.target,
    required this.certificate,
    this.profilePath,
  });

  final AppleSyncTarget target;
  final AppleVaultCertificate certificate;

  /// `null` for a target that has no profile.
  final String? profilePath;
}

final _fileNameTeam = RegExp(r'^[A-Za-z0-9]+$');

/// Refuses targets whose names cannot be file names, targets of a certificate
/// their kind does not take, and targets that would write over or delete one
/// another.
void validateTargets(List<AppleSyncTarget> targets) {
  Never refuse(String message) =>
      throw ShipException(message, exitCode: ExitCode.invalidFile);

  String describe(int i) {
    final what = switch (targets[i]) {
      AppleCertSyncTarget(:final profileName) => '`$profileName`',
      AppleCertOnlySyncTarget(:final certificateType) =>
        certificateType.apiValue,
    };
    return 'target ${i + 1} (`${targets[i].bundleId}`, $what)';
  }

  for (var i = 0; i < targets.length; i++) {
    final target = targets[i];
    switch (target) {
      case AppleCertSyncTarget():
        if (target.certificateType ==
            AppleCertificateType.macInstallerDistribution) {
          refuse(
            '${describe(i)} asks for a profile of an installer certificate, '
            'and Apple has none for it; declare it as an '
            '`AppleCertOnlySyncTarget`',
          );
        }
        // Refuses a bundle id that is not one segment of a path.
        vaultProfilePath(target);
      case AppleCertOnlySyncTarget():
        _refuseCertificateOnlyType(target, describe(i), refuse);
        // It is saved in the certificate's metadata, which refuses an empty
        // one only after Apple has issued the certificate.
        if (target.bundleId.trim().isEmpty) {
          refuse('${describe(i)} has an empty `bundleId`');
        }
    }
    final team = trimmedTeamId(target.teamId);
    if (team != null && !_fileNameTeam.hasMatch(team)) {
      refuse(
        '${describe(i)} has `teamId` `$team`; a team id is letters and digits',
      );
    }
  }

  for (var j = 1; j < targets.length; j++) {
    for (var i = 0; i < j; i++) {
      final a = targets[i];
      final b = targets[j];
      final teamA = trimmedTeamId(a.teamId);
      final teamB = trimmedTeamId(b.teamId);
      // Two spellings are two teams to the vault and one file name to a file
      // system that ignores case.
      if (a.certificateType == b.certificateType &&
          teamA != teamB &&
          teamA?.toLowerCase() == teamB?.toLowerCase()) {
        refuse(
          '${describe(i)} and ${describe(j)} name the teams `$teamA` and '
          '`$teamB`, whose certificate files would be one; write the team id '
          'the same way in both',
        );
      }
      if (a is! AppleCertSyncTarget ||
          b is! AppleCertSyncTarget ||
          a.profileType != b.profileType) {
        continue;
      }
      // Case-insensitive, as Apple's bundle ids and macOS file names are.
      if (a.bundleId.toLowerCase() == b.bundleId.toLowerCase()) {
        refuse(
          '${describe(i)} and ${describe(j)} are both the '
          '${a.profileType.apiValue} profile of one bundle id, saved to one '
          'vault path; keep one of them',
        );
      }
      if (a.profileName == b.profileName) {
        refuse(
          '${describe(i)} and ${describe(j)} share a '
          '${a.profileType.apiValue} profile name, so creating one would '
          'delete the other; give each its own `profileName`',
        );
      }
    }
  }
}

/// Only an installer certificate is both without a profile and one an API key
/// can create.
void _refuseCertificateOnlyType(
  AppleCertOnlySyncTarget target,
  String described,
  Never Function(String message) refuse,
) {
  final type = target.certificateType;
  if (type == AppleCertificateType.macInstallerDistribution) {
    return;
  }
  if (type == AppleCertificateType.developerIdApplication ||
      type == AppleCertificateType.developerIdApplicationG2) {
    refuse(
      '$described: only the Account Holder can create a Developer ID '
      'certificate and no App Store Connect API key can act as one; create it '
      'in Xcode or the developer portal, export it as a `.p12` and give that '
      'to `AppleSigningConfig.certificateP12`',
    );
  }
  refuse(
    '$described: `AppleCertOnlySyncTarget` takes `macInstallerDistribution`; '
    'declare a certificate that has a provisioning profile as an '
    '`AppleCertSyncTarget`',
  );
}

String? trimmedTeamId(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

bool isOtherTeam(String? entryTeam, String? team) =>
    entryTeam != null && team != null && entryTeam != team;

final _teamIdPattern = RegExp(r'^[A-Z0-9]{10}$');

/// The team id Apple puts in the organizational unit of a signing
/// certificate's subject, or `null` if [der] holds none.
String? certificateTeamId(Uint8List der) {
  try {
    final certificate = parseDerSequence(parseDer(der).value);
    if (certificate.isEmpty) {
      return null;
    }
    final fields = parseDerSequence(certificate.first.value);
    // Serial, signature algorithm, issuer and validity precede the subject,
    // after the version when there is one.
    final subject = fields.isNotEmpty && fields.first.tag == 0xa0 ? 5 : 4;
    if (fields.length <= subject) {
      return null;
    }
    for (final name in parseDerSequence(fields[subject].value)) {
      for (final attribute in parseDerSequence(name.value)) {
        final parts = parseDerSequence(attribute.value);
        if (parts.length == 2 && derElementToOid(parts.first) == '2.5.4.11') {
          final unit = utf8.decode(parts.last.value, allowMalformed: true);
          if (_teamIdPattern.hasMatch(unit)) {
            return unit;
          }
        }
      }
    }
  } on CryptoException {
    return null;
  }
  return null;
}

/// Every certificate entry, with the team its certificate names or, failing
/// that, the one recorded when it was saved.
Future<List<VaultEntry>> loadVaultCertificates(
  CertVault vault,
  Map<String, CertMetadata> entries,
) async {
  final result = <VaultEntry>[];
  for (final MapEntry(key: path, value: meta) in entries.entries) {
    if (meta.kind != VaultEntryKind.appleCertificate) {
      continue;
    }
    Uint8List? der;
    try {
      der = await vault.readBytes(path);
    } on ShipException {
      // An entry that cannot be read may be another team's; whoever needs it
      // fails when reading it.
      der = null;
    }
    result.add(
      VaultEntry(
        path: path,
        metadata: meta,
        teamId:
            (der == null ? null : certificateTeamId(der)) ??
            trimmedTeamId(meta.teamId),
      ),
    );
  }
  return result;
}

/// Entries of [type], the furthest known expiration first, so that renewed
/// certificates take precedence over older or undated ones.
List<VaultEntry> certificatesOfType(
  List<VaultEntry> entries,
  AppleCertificateType type,
) {
  final expectedPrefix = 'apple/certs/${type.apiValue.toLowerCase()}/';
  return [
    for (final entry in entries)
      if (entry.metadata.extra['certificateType'] == type.apiValue ||
          (entry.metadata.extra['certificateType'] == null &&
              entry.path.startsWith(expectedPrefix)))
        entry,
  ]..sort((a, b) {
    final aExp = a.metadata.expiresAt;
    final bExp = b.metadata.expiresAt;
    if (aExp == null && bExp == null) {
      return a.path.compareTo(b.path);
    }
    if (aExp == null) {
      return 1;
    }
    if (bExp == null) {
      return -1;
    }
    final cmp = bExp.compareTo(aExp);
    return cmp != 0 ? cmp : a.path.compareTo(b.path);
  });
}

/// What a sync without App Store Connect may take for [team] out of [ofType];
/// ambiguous when taking any would be a guess.
({List<VaultEntry> candidates, bool ambiguous}) _readonlyCandidates(
  List<VaultEntry> ofType,
  String? team,
) {
  if (team == null) {
    return ofType.map((entry) => entry.teamId).toSet().length > 1
        ? (candidates: const [], ambiguous: true)
        : (candidates: ofType, ambiguous: false);
  }
  final same = [
    for (final entry in ofType)
      if (entry.teamId == team) entry,
  ];
  if (same.isNotEmpty) {
    return (candidates: same, ambiguous: false);
  }
  final unknown = [
    for (final entry in ofType)
      if (entry.teamId == null) entry,
  ];
  return unknown.isNotEmpty && unknown.length < ofType.length
      ? (candidates: const [], ambiguous: true)
      : (candidates: unknown, ambiguous: false);
}

/// The certificate a sync without App Store Connect takes for [target], or why
/// it takes none; `passedOver` are the entries the target team rules out.
({VaultEntry? certificate, String? issue, List<VaultEntry> passedOver})
readonlyCertificate(
  List<VaultEntry> certEntries,
  AppleSyncTarget target,
) {
  final team = trimmedTeamId(target.teamId);
  final ofType = certificatesOfType(certEntries, target.certificateType);
  final (:candidates, :ambiguous) = _readonlyCandidates(ofType, team);
  if (ambiguous) {
    final remedy = team == null
        ? 'set `teamId` on the target'
        : 'run `certsSync` with `readonly: false` to settle it against App '
              'Store Connect';
    return (
      certificate: null,
      issue:
          'cannot tell which ${target.certificateType.apiValue} certificate is '
          'of the team of `${target.bundleId}`: '
          '${ofType.map(_describeCandidate).join(', ')}; $remedy',
      passedOver: const [],
    );
  }
  final certificate = candidates.firstOrNull;
  return (
    certificate: certificate,
    issue: certificate == null
        ? 'missing ${target.certificateType.apiValue} certificate for '
              '`${target.bundleId}`'
        : null,
    passedOver: [
      if (team != null)
        for (final entry in ofType)
          if (!candidates.contains(entry)) entry,
    ],
  );
}

String _describeCandidate(VaultEntry entry) =>
    '`${entry.path}` (team ${entry.teamId ?? 'unknown'})';

String leftEntry(
  VaultEntry entry,
  String? team, {
  required String unproven,
}) {
  final why = entry.teamId != null && team != null && entry.teamId != team
      ? 'it is of team `${entry.teamId}`, not `$team`'
      : unproven;
  return 'leaving `${entry.path}` in the vault: $why';
}

/// The team of a saved profile: the certificate it names says it best.
String? savedProfileTeam(CertMetadata profile, List<VaultEntry> certificates) {
  final boundId = profile.extra['certificateId'];
  for (final entry in certificates) {
    if (entry.metadata.id == boundId && entry.teamId != null) {
      return entry.teamId;
    }
  }
  return trimmedTeamId(profile.teamId);
}

String vaultProfilePath(AppleCertSyncTarget target) =>
    CertVault.appleProfilePath(
      target.profileType.apiValue.toLowerCase(),
      target.bundleId,
      extension: target.profileType.fileExtension,
    );

VaultEntry? findVaultProfile(
  Map<String, CertMetadata> entries,
  AppleCertSyncTarget target, {
  required bool Function(CertMetadata profile) isForeign,
}) {
  VaultEntry found(String path, CertMetadata meta) => VaultEntry(
    path: path,
    metadata: meta,
    teamId: trimmedTeamId(meta.teamId),
  );

  final expectedPath = vaultProfilePath(target);
  if (entries[expectedPath] case final direct? when !isForeign(direct)) {
    return found(expectedPath, direct);
  }
  for (final MapEntry(key: path, value: meta) in entries.entries) {
    if (meta.kind == VaultEntryKind.appleProfile &&
        meta.identifier == target.bundleId &&
        meta.extra['profileType'] == target.profileType.apiValue &&
        !isForeign(meta)) {
      return found(path, meta);
    }
  }
  return null;
}

bool isExpired(DateTime? expiresAt, DateTime now) =>
    expiryStatus(expiresAt, now, Duration.zero).$1 == CertHealthStatus.expired;

bool isExpiringSoon(DateTime? expiresAt, DateTime now, Duration warnBefore) =>
    expiryStatus(expiresAt, now, warnBefore).$1 ==
    CertHealthStatus.expiringSoon;
