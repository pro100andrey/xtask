// The example in `doc/apple.md`. `packages/xtask/test/docs_test.dart` holds the
// page to the lines below the marker.
// --- example
import 'dart:io';

import 'package:xtask/xtask.dart';
import 'package:xtask_ship/xtask_ship.dart';

const teamId = 'ABCDE12345';
const bundleId = 'com.example.myapp';
const apiKey = AscApiKey.env();

/// Every CI run gets a build number of its own.
const buildNumber = EnvBuildNumber('GITHUB_RUN_NUMBER');

const iosApp = AppleApp(
  bundleId: bundleId,
  teamId: teamId,
  platform: ApplePlatform.ios,
  ascApiKey: apiKey,
  signing: AppleSigningConfig(
    certificateP12: EnvSecret(
      'APPLE_DIST_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    certificatePassword: EnvSecret('APPLE_DIST_P12_PASSWORD'),
    provisioningProfiles: [
      EnvSecret(
        'APPLE_PROVISIONING_PROFILE_BASE64',
        encoding: SecretEncoding.base64,
      ),
    ],
  ),
);

/// The macOS app as the Mac App Store takes it.
const macStoreApp = AppleApp(
  bundleId: bundleId,
  teamId: teamId,
  platform: ApplePlatform.macos,
  ascApiKey: apiKey,
  signing: AppleSigningConfig(
    certificateP12: EnvSecret(
      'APPLE_DIST_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    certificatePassword: EnvSecret('APPLE_DIST_P12_PASSWORD'),
    signingIdentity: 'Apple Distribution: Example Inc (ABCDE12345)',
    installerCertificateP12: EnvSecret(
      'APPLE_INSTALLER_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    installerCertificatePassword: EnvSecret('APPLE_INSTALLER_P12_PASSWORD'),
    installerIdentity:
        '3rd Party Mac Developer Installer: Example Inc (ABCDE12345)',
    provisioningProfiles: [
      EnvSecret(
        'APPLE_MAC_PROVISIONING_PROFILE_BASE64',
        encoding: SecretEncoding.base64,
      ),
    ],
  ),
);

/// The macOS app as you distribute it yourself.
const macDirectApp = AppleApp(
  bundleId: bundleId,
  teamId: teamId,
  platform: ApplePlatform.macos,
  exportMethod: AppleExportMethod.developerId,
  signing: AppleSigningConfig(
    certificateP12: EnvSecret(
      'APPLE_DEVELOPER_ID_P12_BASE64',
      encoding: SecretEncoding.base64,
    ),
    certificatePassword: EnvSecret('APPLE_DEVELOPER_ID_P12_PASSWORD'),
    signingIdentity: 'Developer ID Application: Example Inc (ABCDE12345)',
  ),
);

Future<void> main(List<String> args) async {
  exitCode = await runXtask(
    args,
    verbs: {
      'build-ipa': appleBuildIpa(iosApp, buildNumber: buildNumber),
      'testflight': appStoreUpload(
        iosApp,
        artifactPath: 'build/ios/ipa/myapp.ipa',
        buildNumber: buildNumber,
        testFlight: const TestFlightOptions(
          betaGroups: ['Internal Testers'],
          releaseNotes: ChangelogReleaseNotes(),
          // The app owner's answer about encryption, not a default:
          // see "Export compliance" in doc/apple.md.
          usesNonExemptEncryption: false,
        ),
      ),
      'release-ios': appStoreUpload(
        iosApp,
        artifactPath: 'build/ios/ipa/myapp.ipa',
        buildNumber: buildNumber,
        appStoreRelease: const AppStoreReleaseOptions(
          releaseNotes: ChangelogReleaseNotes(),
          submitForReview: true,
          phasedRelease: true,
          // The app owner's answer about encryption, not a default:
          // see "Export compliance" in doc/apple.md.
          usesNonExemptEncryption: false,
        ),
      ),
      'build-pkg': appleBuildMacosPkg(
        macStoreApp,
        outputPkgPath: 'build/MyApp.pkg',
        buildNumber: buildNumber,
      ),
      'build-dmg': appleBuildMacosArchive(
        macDirectApp,
        outputPath: 'build/MyApp.dmg',
        buildNumber: buildNumber,
      ),
      'notarize-dmg': appleNotarize(
        'build/MyApp.dmg',
        const NotarizationOptions(ascApiKey: apiKey),
      ),
    },
  );
}
