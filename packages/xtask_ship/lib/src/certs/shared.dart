/// What more than one certificate verb needs.
library;

import 'package:xtask/xtask.dart';

import '../cert_vault.dart';
import '../platform.dart';
import 'config.dart';

Future<T> withVaultBackend<T>(
  VerbContext context,
  CertVaultSource source, {
  required bool readonly,
  required ShipHost host,
  required Future<T> Function(VaultBackend backend) body,
}) => switch (source) {
  GitCertVaultSource(:final config) => withGitVault(
    context,
    config.copyWith(readonly: readonly),
    body,
    host: host,
  ),
  BackendCertVaultSource(:final backend) => body(backend),
};
