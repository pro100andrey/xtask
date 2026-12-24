/// Apple (iOS and macOS) build, inside-out code signing, DMG/PKG packaging,
/// notarization, stapling, and offline artifact verification.
library;

export 'apple/build_ios.dart' show appleBuildIpa, buildIosIpa;
export 'apple/build_macos.dart'
    show
        MacosArchiveFormat,
        appleBuildMacosArchive,
        appleBuildMacosPkg,
        buildMacosArchive,
        buildMacosMasPkg;
export 'apple/codesign.dart' show codesignInsideOut;
export 'apple/notarize.dart' show appleNotarize, notarizeMacos;
export 'apple/verify.dart' show AppleArtifactVerification, verifyAppleArtifact;
