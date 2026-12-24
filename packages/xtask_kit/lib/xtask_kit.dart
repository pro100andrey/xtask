/// `xtask_kit` — verbs for `xtask` that projects otherwise write again each.
///
/// A verb here is configured in Dart and registered like a project's own:
///
/// ```dart
/// exitCode = await runXtask(args, verbs: {
///   'install': linuxAppInstall(app),
///   'uninstall': linuxAppUninstall(app),
/// });
/// ```
///
/// What it installs is data the project hands over — names and paths — and
/// what the task file says is still only `do: install`. Building is a task of
/// its own, which the install `needs:`.
library;

export 'src/bash.dart' show bashScript, findBash, findGitBash, runBashScript;
export 'src/bundle_conflicts.dart' show conflictingLibraries;
export 'src/changelog.dart' show changelogEntry, changelogNames;
export 'src/cli.dart'
    show
        cliInstall,
        cliUninstall,
        installCli,
        uninstallCli,
        uninstallCliWithOutcome;
export 'src/dart_cli.dart'
    show
        CliPlaces,
        CliStep,
        CliUninstallStep,
        DartCli,
        ForeignRetired,
        Uninstalled;
export 'src/drift.dart'
    show
        FileSnapshot,
        SnapshotDiff,
        assertFilesUnchanged,
        diffSnapshots,
        sha256Bytes,
        sha256Hex,
        snapshotFiles;
export 'src/home.dart' show dataHome, homeOf;
export 'src/linux_app.dart'
    show
        IconFiles,
        IconTree,
        LinuxApp,
        LinuxAppPlaces,
        LinuxIcons,
        installedDesktopEntry,
        linuxAppInstall,
        linuxAppUninstall,
        missingFromBundle;
export 'src/on_path.dart' show onPathLine;
export 'src/ownership.dart'
    show
        EarlierInstall,
        markDirectory,
        notALink,
        notOurDirectory,
        notOurLink,
        ownerMark,
        pointLink;
export 'src/package_tests.dart' show packageTests, runPackageTests, usesFlutter;
export 'src/pub_ready.dart'
    show
        PubReadyIssue,
        PubReadyOptions,
        checkPubReady,
        inspectPubPackage,
        pubReady;
export 'src/publish.dart'
    show
        AlreadyServed,
        PubPackage,
        PublishPolicy,
        RegistryProbe,
        RegistryUnavailable,
        askRegistry,
        needsUnserved,
        pubGetProbe,
        pubPublish,
        publishToPub,
        publishedFiles,
        registryWaits,
        servedVersions,
        uncommittedRefusal,
        untrackedRefusal;
export 'src/publish_workspace.dart'
    show
        WorkspacePublishOptions,
        pubPublishWorkspace,
        publishWorkspace,
        workspacePublishOrder;
export 'src/pubspec.dart' show manifestField;
export 'src/release_tag.dart'
    show ReleaseTag, pubTagRelease, releaseTag, releaseTagPattern, tagRelease;
export 'src/replace.dart' show replaceDirectory;
export 'src/versions.dart'
    show
        VersionBump,
        VersionFile,
        applyVersionBump,
        bumpVersions,
        checkVersions,
        nextVersion,
        parseNextVersion,
        updatePubspecVersion,
        verifyVersions;
export 'src/vscode.dart'
    show
        ProfileNames,
        VsCodeExtension,
        VsCodeManifest,
        installVsCodeExtension,
        installedVersion,
        profileArgs,
        readProfileNames,
        uninstallVsCodeExtension,
        vsCodeInstall,
        vsCodeProfiles,
        vsCodeUninstall,
        vsCodeUserDir;
