/// The findings of an expiration audit and their table.
library;

import 'metadata.dart';
import 'vault.dart';

/// Expiration health status reported by [CertVault.auditExpirations].
enum CertHealthStatus {
  /// Certificate or profile is valid beyond the warning threshold (or has no
  /// recorded expiration date).
  valid,

  /// Certificate or profile is still valid but expires within the warning
  /// window.
  expiringSoon,

  /// Certificate or profile is marked invalid (for example an `INVALID`
  /// App Store Connect provisioning profile) even though it has not yet
  /// expired.
  invalid,

  /// Certificate or profile has expired.
  expired,
}

/// A single entry's expiration evaluation produced by
/// [CertVault.auditExpirations].
final class CertAuditFinding {
  /// Creates a [CertAuditFinding].
  const CertAuditFinding({
    required this.path,
    required this.metadata,
    required this.status,
    required this.remaining,
  });

  /// The finding for the artifact at [path] as of [now].
  ///
  /// An [metadata] that expires within [warnBefore] is
  /// [CertHealthStatus.expiringSoon]; one that is not [active] is
  /// [CertHealthStatus.invalid] until it has expired.
  factory CertAuditFinding.evaluate({
    required String path,
    required CertMetadata metadata,
    required DateTime now,
    required Duration warnBefore,
    bool active = true,
  }) {
    final (status, remaining) = expiryStatus(
      metadata.expiresAt,
      now,
      warnBefore,
    );
    return CertAuditFinding(
      path: path,
      metadata: metadata,
      status: status != CertHealthStatus.expired && !active
          ? CertHealthStatus.invalid
          : status,
      remaining: remaining,
    );
  }

  /// Vault-relative path (or portal URI) of the audited artifact.
  final String path;

  /// Parsed metadata for the artifact.
  final CertMetadata metadata;

  /// Evaluated health status.
  final CertHealthStatus status;

  /// Time remaining until [CertMetadata.expiresAt] (negative if expired, or
  /// `null` when no expiration timestamp is recorded).
  final Duration? remaining;

  @override
  String toString() =>
      'CertAuditFinding(path: $path, status: ${status.name}, '
      'remaining: $remaining)';
}

/// Aggregate expiration audit report across a [CertVault].
final class CertAuditReport {
  /// Creates a [CertAuditReport] of [findings], the worst first and those of
  /// one status by path.
  CertAuditReport(List<CertAuditFinding> findings)
    : findings = List.unmodifiable(
        <CertAuditFinding>[...findings]..sort((a, b) {
          final severity = _severityOrder(
            a.status,
          ).compareTo(_severityOrder(b.status));
          return severity != 0 ? severity : a.path.compareTo(b.path);
        }),
      );

  /// All audited findings.
  final List<CertAuditFinding> findings;

  /// Findings whose status is [CertHealthStatus.valid].
  List<CertAuditFinding> get valid => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.valid) finding,
  ];

  /// Findings whose status is [CertHealthStatus.expiringSoon].
  List<CertAuditFinding> get expiringSoon => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.expiringSoon) finding,
  ];

  /// Findings whose status is [CertHealthStatus.invalid].
  List<CertAuditFinding> get invalid => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.invalid) finding,
  ];

  /// Findings whose status is [CertHealthStatus.expired].
  List<CertAuditFinding> get expired => [
    for (final finding in findings)
      if (finding.status == CertHealthStatus.expired) finding,
  ];

  /// Whether any finding is [CertHealthStatus.expiringSoon],
  /// [CertHealthStatus.invalid], or [CertHealthStatus.expired].
  bool get hasIssues =>
      findings.any((finding) => finding.status != CertHealthStatus.valid);

  /// Formats [findings] as an aligned text table suitable for terminal and CI
  /// logs.
  String formatTable() {
    if (findings.isEmpty) {
      return 'No certificates or provisioning profiles found.';
    }

    const headers = <String>[
      'STATUS',
      'PLATFORM',
      'KIND',
      'IDENTIFIER',
      'EXPIRES',
      'REMAINING',
      'PATH',
    ];
    final rows = <List<String>>[
      for (final finding in findings)
        <String>[
          _statusLabel(finding.status),
          finding.metadata.platform.name,
          finding.metadata.kind.name,
          finding.metadata.identifier,
          _formatDate(finding.metadata.expiresAt),
          _formatRemaining(finding.remaining, finding.status),
          finding.path,
        ],
    ];

    final widths = List<int>.generate(
      headers.length,
      (col) {
        var maxLen = headers[col].length;
        for (final row in rows) {
          if (row[col].length > maxLen) {
            maxLen = row[col].length;
          }
        }
        return maxLen;
      },
    );

    String formatRow(List<String> cells) {
      final buf = StringBuffer();
      for (var i = 0; i < cells.length; i++) {
        if (i > 0) {
          buf.write('  ');
        }
        buf.write(
          i == cells.length - 1 ? cells[i] : cells[i].padRight(widths[i]),
        );
      }
      return buf.toString();
    }

    final separator = [
      for (final width in widths) '-' * width,
    ].join('  ');

    final lines = <String>[
      formatRow(headers),
      separator,
      for (final row in rows) formatRow(row),
    ];
    return lines.join('\n');
  }
}

/// Where a certificate that expires at [expiresAt] stands at [now], and how
/// long it has left; one with no date is valid.
(CertHealthStatus, Duration?) expiryStatus(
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

int _severityOrder(CertHealthStatus status) => switch (status) {
  CertHealthStatus.expired => 0,
  CertHealthStatus.invalid => 1,
  CertHealthStatus.expiringSoon => 2,
  CertHealthStatus.valid => 3,
};

String _statusLabel(CertHealthStatus status) => switch (status) {
  CertHealthStatus.valid => 'VALID',
  CertHealthStatus.expiringSoon => 'EXPIRING',
  CertHealthStatus.invalid => 'INVALID',
  CertHealthStatus.expired => 'EXPIRED',
};

String _formatDate(DateTime? timestamp) {
  if (timestamp == null) {
    return 'none';
  }
  final utc = timestamp.toUtc();
  final y = utc.year.toString().padLeft(4, '0');
  final m = utc.month.toString().padLeft(2, '0');
  final d = utc.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

String _formatRemaining(Duration? remaining, CertHealthStatus status) {
  if (remaining == null) {
    return 'n/a';
  }
  if (status == CertHealthStatus.expired || remaining <= Duration.zero) {
    final overdue = remaining.abs();
    if (overdue.inDays >= 1) {
      return '-${overdue.inDays}d';
    }
    if (overdue.inHours >= 1) {
      return '-${overdue.inHours}h';
    }
    return 'expired';
  }
  if (remaining.inDays >= 1) {
    return '${remaining.inDays}d';
  }
  if (remaining.inHours >= 1) {
    return '${remaining.inHours}h';
  }
  return '${remaining.inMinutes}m';
}
