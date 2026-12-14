#!/bin/bash
set -euo pipefail
os=$(sw_vers -productVersion)
sdk=$(xcrun --sdk macosx --show-sdk-version)
arch=$(uname -m)
echo "Host $os ($arch), macOS SDK $sdk, developer directory $(xcode-select -p)"
xcodebuild -version
if [ "$arch" != arm64 ] || [ "$(echo "$os" | cut -d. -f1)" -lt 27 ] || [ "$(echo "$sdk" | cut -d. -f1)" -lt 27 ]; then
    echo "::error::Tests and releases require Apple Silicon with macOS 27+ and SDK 27+. Select a compatible runner and Xcode. See docs/release.md."
    exit 1
fi
