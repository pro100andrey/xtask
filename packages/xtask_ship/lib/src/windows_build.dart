/// Windows MSIX manifest generation, MSIX packaging (`MakeAppx.exe` /
/// `dart run msix:create`), Inno Setup / WiX installer builds, and `.msix` /
/// `.msixbundle` / `.exe` / `.msi` artifact verification.
library;

export 'windows/msix_manifest.dart' show generateAppxManifestXml;
export 'windows/windows_artifact.dart'
    show WindowsArtifactInfo, verifyWindowsArtifact;
export 'windows/windows_installer.dart'
    show buildWindowsInstaller, windowsBuildInstaller;
export 'windows/windows_msix.dart' show buildWindowsMsix, windowsBuildMsix;
