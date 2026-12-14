#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
PLIST=LidAware.app/Contents/Library/LaunchDaemons/io.github.nikkikom.lidaware.helper.plist
plutil -lint "$PLIST"
test "$(plutil -extract BundleProgram raw "$PLIST")" = Contents/MacOS/LidAwareHelper
test "$(plutil -extract Label raw "$PLIST")" = io.github.nikkikom.lidaware.helper
test "$(/usr/libexec/PlistBuddy -c 'Print :MachServices:io.github.nikkikom.lidaware.helper' "$PLIST")" = true
plutil -lint LidAware.app/Contents/Info.plist
test "$(plutil -extract CFBundleIdentifier raw LidAware.app/Contents/Info.plist)" = io.github.nikkikom.lidaware
test "$(plutil -extract AssociatedBundleIdentifiers.0 raw "$PLIST")" = io.github.nikkikom.lidaware
codesign --verify --strict LidAware.app
for lang in en ru; do
    STRINGS="LidAware.app/Contents/Resources/$lang.lproj/Localizable.strings"
    [ -f "$STRINGS" ] || { echo "Missing $STRINGS" >&2; exit 1; }
    plutil -lint "$STRINGS"
done
for BINARY in LidAware.app/Contents/MacOS/{LidAware,LidAwareHelper}; do
    codesign --verify --strict "$BINARY"
    if [ "${1:-}" = universal ]; then
        lipo "$BINARY" -verify_arch arm64
        lipo "$BINARY" -verify_arch x86_64
    elif [ "${1:-}" = native ]; then
        test "$(lipo -archs "$BINARY")" = "$(uname -m)"
    fi
    MINIMUM=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Info.plist)
    for arch in $(lipo -archs "$BINARY"); do
        ACTUAL=$(xcrun vtool -arch "$arch" -show-build "$BINARY" | awk '$1 == "minos" { print $2 }')
        if [ "$ACTUAL" != "$MINIMUM" ]; then
            echo "$arch requires macOS $ACTUAL; expected $MINIMUM" >&2
            exit 1
        fi
    done
done
echo "Bundle, signature, and deployment targets verified."
