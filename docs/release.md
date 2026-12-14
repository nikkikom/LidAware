# Apple Silicon release

## Local signing

Local releases require macOS 27+, Xcode 27+, Apple Silicon, a Developer ID Application certificate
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
It uses Apple Silicon, macOS 27+ and automatic signing for the development team.

In Xcode 27, open LidAware.xcodeproj and choose Integrate → Manage Workflows.
The Default workflow runs on changes to main and can also be started manually.
It cancels superseded builds. The required macOS actions are Build, Test and
Archive with the LidAware scheme. Keep Distribution Preparation set to None.
The App Store Connect record uses io.github.nikkikom.lidaware. The separate
Internal TestFlight Build workflow is disabled.

The shared manifest identifies the cloud product. Apple stores workflow settings
and repository permissions outside Git. If reconnecting, follow
[Apple’s GitHub connection steps](https://developer.apple.com/documentation/xcode/connecting-xcode-cloud-to-github)
and grant access only to nikkikom/LidAware. Select an Apple silicon Mac with
macOS 27 or later and compatible Xcode 27 or later.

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

## Publish a GitHub release

Before building, bump CFBundleShortVersionString and CFBundleVersion in Info.plist,
commit the change and push main. Wait for the Xcode Cloud checks on that commit.
Use a clean checkout at the exact commit and a new version tag. Download its
archive and run the signing command above. Set ZIP to the path printed after
"Notarized archive". Review the release notes before running this command.

```bash
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
commit=$(git rev-parse HEAD)
gh release create "v$version" "$ZIP" "$ZIP.sha256" \
  --repo nikkikom/LidAware --target "$commit" --title "LidAware $version" \
  --notes "Requires macOS 27 or later and Apple Silicon. Signed and notarized."
```

This publishes immediately and creates the tag if missing. For a locally built
DMG, run ./release.sh --dmg and substitute LidAware.dmg and LidAware.dmg.sha256
for the two ZIP paths. Use --draft to review the release on GitHub before publishing.
