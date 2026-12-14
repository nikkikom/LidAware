#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
PLIST=LidAwake.app/Contents/Library/LaunchDaemons/local.lidawake.helper.plist
plutil -lint "$PLIST"
test "$(plutil -extract BundleProgram raw "$PLIST")" = Contents/MacOS/LidAwakeHelper
test "$(plutil -extract Label raw "$PLIST")" = local.lidawake.helper
test "$(/usr/libexec/PlistBuddy -c 'Print :MachServices:local.lidawake.helper' "$PLIST")" = true
plutil -lint LidAwake.app/Contents/Info.plist
codesign --verify --strict LidAwake.app
for lang in en ru; do
    STRINGS="LidAwake.app/Contents/Resources/$lang.lproj/Localizable.strings"
    [ -f "$STRINGS" ] || { echo "Missing $STRINGS" >&2; exit 1; }
    plutil -lint "$STRINGS"
done
for BINARY in LidAwake.app/Contents/MacOS/{LidAwake,LidAwakeHelper}; do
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
