# Apple Silicon release

## Local signing

Local releases require macOS 26+, Xcode 26+, Apple Silicon, a Developer ID Application certificate
with its private key in Keychain and access to Apple's notary service. GitHub is optional.
The script selects the sole valid Developer ID Application identity and infers the Team ID.
If there are multiple identities, set SIGN_IDENTITY to the exact name or SHA-1 fingerprint.

1. With two-factor authentication enabled, create an [app-specific password](https://support.apple.com/en-us/102654)
   for the developer account. Run ./release.sh --setup in Terminal. Enter the account email
   and paste the app-specific password only at Apple's secure prompt. The command validates
   and saves credentials in the LidAwake Keychain profile (kept for compatibility). It updates that profile if present.
   To reuse another notarytool profile, export NOTARY_PROFILE with its name instead.
2. Run ./release.sh --check to check tools, identity and access to Apple without uploading.
3. Choose one build command from the project root.

| Command | Output | Sent to Apple for notarization |
| --- | --- | --- |
| ./release.sh --sign-only | Signed LidAware.app | No |
| ./release.sh --app | Signed LidAware.app with stapled ticket | Temporary ZIP containing the app |
| ./release.sh --dmg or ./release.sh | Signed LidAware.dmg with stapled ticket and SHA-256 file | DMG containing the app |

Build commands replace the local app bundle. The helper is signed before the outer bundle. Both must satisfy the same-team Developer ID XPC requirements. Signing requests a secure timestamp.
For a DMG release distribute the DMG. For a standalone app use --app, which attaches
the ticket to the app itself. The script waits for acceptance and checks the ticket,
signature and Gatekeeper assessment. Submission reports and rejection logs go under
.build/notary. Never put passwords or API key material into the repository.
See [Apple’s notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow).
Local builds have no GitHub attestation and are never published automatically.

## Xcode Cloud

GitHub hosts the source and runs static checks on Linux. Native builds use the
committed LidAware.xcodeproj and shared LidAware scheme. The project includes
the app, embedded command-line helper, static core library and unit tests.
It uses Apple Silicon, macOS 26+ and automatic signing for the development team.

1. In Xcode, open LidAware.xcodeproj, choose LidAware and use Product → Xcode Cloud →
   Create Workflow. Select the macOS app with bundle ID io.github.nikkikom.lidaware.
   Choose or create the matching App Store Connect record. No App Store release is required.
2. Follow [Apple’s GitHub connection steps](https://developer.apple.com/documentation/xcode/connecting-xcode-cloud-to-github).
   Grant access only to nikkikom/LidAware. The Apple team and repository permissions
   are configured outside of Git.
3. Configure a main branch change trigger. Select macOS 26 or later, compatible
   Xcode 26 or later, and a Mac with Apple silicon. Add Test on macOS and Archive
   for macOS using the shared scheme. Disable distribution and store uploads.
   Use a separate test-only workflow for reviewed PRs if desired.
4. Save, run the workflow, and inspect both actions in Xcode or App Store Connect.
   The post-clone hook checks the toolchain, strings and simulated crash recovery.
   The post-build hook validates the archive structure and deployment targets.
   No Apple credentials or signing keys belong in the repository or CI scripts.

## Direct distribution from a cloud archive

Download the original .xcarchive for a successful, reviewed main build from Xcode
Cloud. Compare the build's commit with your clean local checkout before signing.
The script checks bundle properties and structure. It cannot authenticate the
source of an arbitrary archive. Only use a trusted download from your Apple team.

    XCARCHIVE_PATH="/path/to/LidAware.xcarchive" ./release.sh --ci-app

The script stages the archived binaries and translations with the checkout's
metadata and entitlements. It signs both binaries with local Developer ID,
submits the app to Apple, staples the ticket and checks Gatekeeper. The final
ZIP and SHA-256 stay in the printed .build/ci-sign.* directory. Nothing is
published automatically. The local --app and --dmg modes still build from source.
