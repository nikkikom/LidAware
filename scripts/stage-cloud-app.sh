#!/bin/bash
# Stage only the two executables and translations from a reviewed Xcode archive.
# Use the local checkout for metadata and never copy development profiles.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
archive=${1:?Expected a trusted LidAware.xcarchive path}
source_app="$archive/Products/Applications/LidAware.app/Contents"
CI_ARCHIVE_PATH="$archive" CI_XCODEBUILD_ACTION=archive CI_XCODEBUILD_EXIT_CODE=0 \
    "$root/ci_scripts/ci_post_xcodebuild.sh"
for key in CFBundleIdentifier CFBundleExecutable CFBundleShortVersionString LSMinimumSystemVersion; do
    test "$(plutil -extract "$key" raw "$source_app/Info.plist")" = "$(plutil -extract "$key" raw "$root/Info.plist")" || {
        echo "Archive differs from checkout at $key" >&2
        exit 1
    }
done
dest=LidAware.app/Contents
mkdir LidAware.app
mkdir -p "$dest/MacOS" "$dest/Resources" "$dest/Library/LaunchDaemons"
cp "$root/Info.plist" "$dest/"
cp "$root/AppIcon.icns" "$dest/Resources/"
cp "$root/scripts/io.github.nikkikom.lidaware.helper.plist" "$dest/Library/LaunchDaemons/"
for name in LidAware LidAwareHelper; do
    install -m 755 "$source_app/MacOS/$name" "$dest/MacOS/$name"
done
for lang in en ru; do
    mkdir "$dest/Resources/$lang.lproj"
    install -m 644 "$source_app/Resources/$lang.lproj/Localizable.strings" "$dest/Resources/$lang.lproj/"
done
