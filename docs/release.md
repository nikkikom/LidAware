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

## GitHub

Protect version tags and restrict the release environment to approved tags and maintainers.
Set its SIGN_IDENTITY variable and supply the following environment secrets.

- P12_BASE64 and P12_PASSWORD for the exported Developer ID Application signing identity
- ASC_KEY_BASE64, ASC_KEY_ID and ASC_ISSUER for the App Store Connect team API key

Run the signed release workflow manually on a protected v-prefixed tag matching Info.plist.
It checks the commit and version, runs tests, signs and notarizes the disk image, validates
the stapled ticket and stages a draft with the hash and build reference. Never expose
signing secrets to pull requests. The ordinary CI workflow needs no credentials.

Before publication, download the draft assets into a fresh directory. Check the digest with
`shasum -a 256 -c LidAware.dmg.sha256`. Verify the attestation with
`gh attestation verify LidAware.dmg --repo nikkikom/LidAware --source-digest COMMIT_SHA`
using the actual owner and full tag commit. Check the displayed signing identity, install
from the quarantined download on a separate Mac, test both languages and Automation consent,
and confirm the location and ownership of the installed app. Publish only after review.

## Choosing a GitHub Actions runner

Shell, plist and localization checks run separately on macos-latest.
Native jobs check the architecture, OS and selected SDK before running tests.
A missing macOS 27 arm64 toolchain fails the job and blocks release.

Set repository variable MACOS_27_RUNNER to a compatible runner label for protected
pushes and MACOS_27_RELEASE_RUNNER for protected release tags. Both default to
macos-latest. Pull requests and unprotected pushes always use GitHub-hosted
macos-latest. Until that image supports the target, run the full suite locally
and expect the native PR job to fail. Use only disposable, isolated, trusted
runners for signing. The release job configures a temporary signing keychain.
Keep it separate from PR workloads and personal Keychains.
