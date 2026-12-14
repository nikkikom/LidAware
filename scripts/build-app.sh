#!/bin/bash
# Compile and bundle only. Shared by local builds, releases, and CI.
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-native}"
case "$MODE" in
    native) ARCH_ARGS=() ;;
    universal) ARCH_ARGS=(--arch arm64 --arch x86_64) ;;
    *) echo "Usage: $0 [native|universal]" >&2; exit 2 ;;
esac

BUILD_ARGS=(--disable-sandbox --cache-path .build/cache --config-path .build/config --security-path .build/security --scratch-path ".build/$MODE" --configuration release)
# Package.swift defines macOS 27 for both architectures.
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
swift build "${BUILD_ARGS[@]}" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}
BIN_DIR=$(swift build "${BUILD_ARGS[@]}" ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)

APP="LidAware.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/Library/LaunchDaemons" "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/LidAware" "$APP/Contents/MacOS/LidAware"
cp "$BIN_DIR/LidAwareHelper" "$APP/Contents/MacOS/LidAwareHelper"
cp scripts/io.github.nikkikom.lidaware.helper.plist "$APP/Contents/Library/LaunchDaemons/"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
xcrun xcstringstool compile Localization/Localizable.xcstrings --output-directory "$APP/Contents/Resources"
codesign --force --identifier io.github.nikkikom.lidaware.helper --sign - "$APP/Contents/MacOS/LidAwareHelper"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"
