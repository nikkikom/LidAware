#!/bin/bash
# Signed and notarized Apple Silicon distribution.
set -euo pipefail
cd "$(dirname "$0")"

APP="LidAware.app"
DMG="LidAware.dmg"
VOLNAME="LidAware"
STAGING="dmg-staging"

usage() {
    echo "Usage: ./release.sh [--setup | --check | --sign-only | --app | --ci-app | --dmg]"
    echo "Default: build, sign and submit a DMG to Apple. --app submits a zipped app instead."
    echo "--setup stores validated credentials in Keychain. --check checks access without uploading."
    echo "--sign-only builds a signed app without submitting it."
}
mode="${1:---dmg}"
if [ "$#" -gt 1 ]; then usage >&2; exit 2; fi
case "$mode" in
    --setup|--check|--sign-only|--app|--ci-app|--dmg) ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
test "$(uname -m)" = arm64 || { echo "Requires Apple Silicon" >&2; exit 1; }
xcrun --find xcstringstool >/dev/null
xcrun --find notarytool >/dev/null
xcrun --find stapler >/dev/null
NOTARY_PROFILE="${NOTARY_PROFILE:-LidAwake}"
identities=$(security find-identity -v -p codesigning)
matches=$(printf '%s\n' "$identities" | awk -F '"' -v wanted="${SIGN_IDENTITY:-}" '
    $2 ~ /^Developer ID Application: / && $3 !~ /CSSMERR/ {
        split($1, fields, " ")
        if (wanted == "" || wanted == fields[2] || wanted == $2) print fields[2], $2
    }')
if [ -z "$matches" ] || [ "$(printf '%s\n' "$matches" | wc -l)" -ne 1 ]; then
    echo "Expected one valid Developer ID Application certificate. Set SIGN_IDENTITY to its SHA-1 fingerprint." >&2
    exit 1
fi
SIGN_IDENTITY="${matches%% *}"
team=$(printf '%s\n' "$matches" | sed -nE 's/.*\(([A-Z0-9]{10})\)$/\1/p')
test -n "$team" || { echo "Cannot determine Team ID" >&2; exit 1; }
echo "Team $team · Developer ID $SIGN_IDENTITY"
if [ "$mode" = --setup ]; then
    read -r -p "Developer Apple Account email: " apple_id
    test -n "$apple_id" || exit 2
    # notarytool prompts securely. Never pass the password in arguments or environment.
    exec xcrun notarytool store-credentials "$NOTARY_PROFILE" --apple-id "$apple_id" --team-id "$team" --validate
fi
if [ "$mode" != --sign-only ]; then
    if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" --output-format json >/dev/null; then
        echo "Check network and Keychain profile '$NOTARY_PROFILE'. Run ./release.sh --setup to configure it." >&2
        exit 1
    fi
    echo "Apple notary service accepted profile '$NOTARY_PROFILE'."
    if [ "$mode" = --check ]; then exit 0; fi
fi

notarize() {
    local archive=$1 target=$2 report submission status
    mkdir -p .build/notary
    report=$(mktemp .build/notary/submission.XXXXXXXX)
    echo "Submitting $archive to Apple. Report: $report"
    if ! xcrun notarytool submit "$archive" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$report"; then
        echo "Submission failed or was interrupted. Check $report and notarytool history." >&2
        return 1
    fi
    status=$(plutil -extract status raw "$report")
    submission=$(plutil -extract id raw "$report")
    echo "Submission $submission: $status"
    if [ "$status" != Accepted ]; then
        xcrun notarytool log "$submission" "$report.log.json" --keychain-profile "$NOTARY_PROFILE" || true
        echo "No ticket attached. See $report and the Apple log if available." >&2
        return 1
    fi
    xcrun stapler staple "$target"
    xcrun stapler validate "$target"
    codesign --verify --strict "$target"
}

if [ "$mode" = --ci-app ]; then
    root="$PWD"
    sha=$(git rev-parse HEAD)
    test -z "$(git status --porcelain)" || { echo "Use a clean checkout of the reviewed commit." >&2; exit 1; }
    mkdir -p .build
    workdir=$(mktemp -d "$root/.build/ci-sign.XXXXXXXX")
    cd "$workdir"
    "$root/scripts/fetch-ci-app.sh" "$CI_RUN_ID" "$sha"
    cmp "$root/Info.plist" "$APP/Contents/Info.plist"
    cmp "$root/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
    cmp "$root/scripts/io.github.nikkikom.lidaware.helper.plist" "$APP/Contents/Library/LaunchDaemons/io.github.nikkikom.lidaware.helper.plist"
    mkdir scripts
    cp "$root/scripts/check-build.sh" "$root/scripts/LidAware.entitlements" scripts/
    cp "$root/Info.plist" .
    ./scripts/check-build.sh native
    echo "Signing verified GitHub build in $workdir"
else
    ./scripts/build-app.sh native
fi
test "$(lipo -archs "$APP/Contents/MacOS/LidAware")" = arm64
codesign --force --options runtime --identifier io.github.nikkikom.lidaware.helper --timestamp --sign "$SIGN_IDENTITY" "$APP/Contents/MacOS/LidAwareHelper"
codesign --force --options runtime --entitlements scripts/LidAware.entitlements --timestamp --sign "$SIGN_IDENTITY" "$APP"
./scripts/check-build.sh native
# Verify the same peer requirements that the two XPC endpoints enforce.
for peer in "$APP" "$APP/Contents/MacOS/LidAwareHelper"; do
    identifier=io.github.nikkikom.lidaware
    if [ "$peer" != "$APP" ]; then identifier=io.github.nikkikom.lidaware.helper; fi
    codesign --verify --strict -R="anchor apple generic and identifier \"$identifier\" and certificate leaf[subject.OU] = \"$team\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" "$peer"
    codesign -dv --verbose=4 "$peer" 2>&1 | grep '^Authority=Developer ID Application:'
done


if [ "$mode" = --sign-only ]; then exit 0; fi
if [ "$mode" = --app ] || [ "$mode" = --ci-app ]; then
    work=$(mktemp -d)
    trap 'rm -f "$work/submission.zip"; rmdir "$work"' EXIT
    ditto -c -k --keepParent "$APP" "$work/submission.zip"
    notarize "$work/submission.zip" "$APP"
    spctl -a -t exec -vv "$APP"
    if [ "$mode" = --ci-app ]; then
        zip="LidAware-arm64-$sha.zip"
        ditto -c -k --keepParent "$APP" "$zip"
        shasum -a 256 "$zip" > "$zip.sha256"
        echo "Notarized archive: $PWD/$zip"
    fi
    echo "Notarized $APP"
    exit 0
fi

# ---- Styled DMG: gradient background with a drag-to-Applications arrow ----
WIN_W=620; WIN_H=400          # Finder window content size, in points
echo "Packaging ${DMG}…"
rm -rf "$STAGING" "$DMG" rw.dmg
mkdir -p "$STAGING/.background"

# Render the background at 1x and 2x, then combine into a HiDPI TIFF.
cat > "$STAGING/.bg.swift" <<SWIFT
import Cocoa
let W: CGFloat = $WIN_W, H: CGFloat = $WIN_H
func render(_ scale: CGFloat, _ path: String) {
    let pw = Int(W*scale), ph = Int(H*scale)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let g = ctx.cgContext
    g.scaleBy(x: scale, y: scale)
    // Warm diagonal gradient (gold → coral).
    NSGradient(starting: NSColor(srgbRed: 0.98, green: 0.86, blue: 0.45, alpha: 1),
               ending:   NSColor(srgbRed: 0.96, green: 0.62, blue: 0.58, alpha: 1))!
        .draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: -45)
    // Brown right-pointing arrow, centred between the two icons.
    let cy = H * 0.52
    let brown = NSColor(srgbRed: 0.42, green: 0.30, blue: 0.22, alpha: 0.70)
    brown.set()
    let shaftX0 = W*0.43, shaftX1 = W*0.52, headX = W*0.575
    let sh: CGFloat = 16, hh: CGFloat = 40
    let p = NSBezierPath()
    p.move(to: NSPoint(x: shaftX0, y: cy - sh))
    p.line(to: NSPoint(x: shaftX1, y: cy - sh))
    p.line(to: NSPoint(x: shaftX1, y: cy - hh))
    p.line(to: NSPoint(x: headX,   y: cy))
    p.line(to: NSPoint(x: shaftX1, y: cy + hh))
    p.line(to: NSPoint(x: shaftX1, y: cy + sh))
    p.line(to: NSPoint(x: shaftX0, y: cy + sh))
    p.close()
    p.fill()
    let png = rep.representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: path))
}
render(1, CommandLine.arguments[1])
render(2, CommandLine.arguments[2])
SWIFT
swiftc "$STAGING/.bg.swift" -o "$STAGING/.bg" -framework Cocoa
"$STAGING/.bg" "$STAGING/bg1.png" "$STAGING/bg2.png"
tiffutil -cathidpicheck "$STAGING/bg1.png" "$STAGING/bg2.png" \
    -out "$STAGING/.background/background.tiff" >/dev/null
rm -f "$STAGING/.bg" "$STAGING/.bg.swift" "$STAGING/bg1.png" "$STAGING/bg2.png"

cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

# Only detach the device returned by our own attach operation.
WORK=$(mktemp -d)
MOUNT="$WORK/image"
DEVICE=""
cleanup() {
    if [ -n "$DEVICE" ]; then diskutil eject "$DEVICE" || return 1; fi
    rm -f "$WORK/attach.plist"
    if [ -d "$MOUNT" ]; then rmdir "$MOUNT"; fi
    rmdir "$WORK"
}
trap cleanup EXIT
mkdir "$MOUNT"
# Writable image so Finder can record the view layout, then compress.
os_version=$(sw_vers -productVersion)
if [ "${os_version%%.*}" -ge 27 ]; then
    diskutil image create from --volumeName "$VOLNAME" --format UDRW "$PWD/$STAGING" "$PWD/rw.dmg" >/dev/null
    diskutil image attach --mountPoint "$MOUNT" --plist "$PWD/rw.dmg" > "$WORK/attach.plist"
else
    hdiutil create -volname "$VOLNAME" -srcfolder "$STAGING" -fs HFS+ -format UDRW rw.dmg >/dev/null
    hdiutil attach -readwrite -noautoopen -mountpoint "$MOUNT" -plist rw.dmg > "$WORK/attach.plist"
fi
candidate=$(/usr/libexec/PlistBuddy -c 'Print :system-entities:0:dev-entry' "$WORK/attach.plist")
[[ "$candidate" =~ ^(/dev/)?disk[0-9]+$ ]] || exit 1
DEVICE=$candidate
test -d "$MOUNT/LidAware.app"
sleep 1

if [ "${GITHUB_ACTIONS:-}" != true ]; then
osascript - "$MOUNT" "$WIN_W" "$WIN_H" <<'APPLESCRIPT' || echo "Finder layout skipped. See the AppleScript error above." >&2
on run argv
    set mountedImage to POSIX file (item 1 of argv) as alias
    set rightEdge to 200 + (item 2 of argv as integer)
    set bottomEdge to 140 + (item 3 of argv as integer)
    tell application "Finder"
        set imageWindow to make new Finder window to mountedImage
        try
            tell imageWindow
                set current view to icon view
                set toolbar visible to false
                set statusbar visible to false
                set bounds to {200, 140, rightEdge, bottomEdge}
                delay 1
                set opts to the icon view options of imageWindow
                set imageFolder to the target of imageWindow
            end tell
            set arrangement of opts to not arranged
            set icon size of opts to 112
            set background picture of opts to file ".background:background.tiff" of imageFolder
            set position of item "LidAware.app" of imageFolder to {150, 205}
            set position of item "Applications" of imageFolder to {470, 205}
            update imageFolder without registering applications
            delay 2
            close imageWindow
        on error msg number code
            try
                close imageWindow
            end try
            error msg number code
        end try
    end tell
end run
APPLESCRIPT
fi

sync
diskutil eject "$DEVICE" >/dev/null
DEVICE=""
if [ "${os_version%%.*}" -ge 27 ]; then
    diskutil image create from --format UDZO "$PWD/rw.dmg" "$PWD/$DMG" >/dev/null
else
    hdiutil convert rw.dmg -format UDZO -o "$DMG" >/dev/null
fi
rm -f rw.dmg
rm -rf "$STAGING"

codesign --timestamp --sign "$SIGN_IDENTITY" "$DMG"
notarize "$DMG" "$DMG"
spctl -a -t open --context context:primary-signature -vv "$DMG"
shasum -a 256 "$DMG" > "$DMG.sha256"
echo "Built $DMG ($(du -h "$DMG" | cut -f1))"
