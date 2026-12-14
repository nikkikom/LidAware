#!/bin/bash
# Archive actions may run without access to the repository.
set -euo pipefail
[ "${CI_XCODEBUILD_ACTION:-}" = archive ] || exit 0
[ "${CI_XCODEBUILD_EXIT_CODE:-0}" = 0 ] || exit 0
app="${CI_ARCHIVE_PATH:?Archive path is required}/Products/Applications/LidAware.app/Contents"
label=io.github.nikkikom.lidaware
daemon="$app/Library/LaunchDaemons/$label.helper.plist"
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$label"
test "$(plutil -extract LSMinimumSystemVersion raw "$app/Info.plist")" = 27.0
test "$(plutil -extract BundleProgram raw "$daemon")" = Contents/MacOS/LidAwareHelper
test "$(plutil -extract Label raw "$daemon")" = "$label.helper"
test "$(plutil -extract AssociatedBundleIdentifiers.0 raw "$daemon")" = "$label"
test "$(/usr/libexec/PlistBuddy -c "Print :MachServices:$label.helper" "$daemon")" = true
for name in LidAware LidAwareHelper; do
    binary="$app/MacOS/$name"
    test -x "$binary"
    test "$(lipo -archs "$binary")" = arm64
    test "$(xcrun vtool -show-build "$binary" | awk '$1 == "minos" {print $2}')" = 27.0
done
test -f "$app/Resources/AppIcon.icns"
plutil -lint "$app/Resources/"{en,ru}.lproj/Localizable.strings
echo "Verified LidAware arm64 archive, helper, daemon and localizations."
