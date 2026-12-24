/// Unified 4-platform encrypted certificate vault (`CertVault`), backend
/// abstraction (`VaultBackend`, `MemoryVaultBackend`, `GitVaultBackend`),
/// Fastlane `match` read compatibility, and expiration auditing.
library;

export 'vault/audit.dart'
    show CertAuditFinding, CertAuditReport, CertHealthStatus;
export 'vault/backend.dart' show MemoryVaultBackend, VaultBackend;
export 'vault/git_backend.dart'
    show
        GitVaultBackend,
        GitVaultConfig,
        VaultPushOutcomeUnknownException,
        withGitVault;
export 'vault/metadata.dart' show CertMetadata, VaultEntryKind, VaultPlatform;
export 'vault/paths.dart' show validateVaultRelativePath;
export 'vault/vault.dart' show CertVault;
