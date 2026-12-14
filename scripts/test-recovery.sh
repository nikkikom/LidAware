#!/bin/bash
# Exercise real parent/child death with file-backed power settings, never pmset.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
swiftc -D RECOVERY_TEST -target arm64-apple-macos27.0 Sources/LidAwareCore/*.swift Tests/LidAwareCoreTests/PipeRecoveryFixture.swift Tests/RecoveryProcess/main.swift \
    -module-cache-path "$CLANG_MODULE_CACHE_PATH" -o "$WORK/recovery-test"
for mode in quit handover crash crash-during-write crash-before-write both-die; do
    export LIDAWARE_RECOVERY_TEST_DIR="$WORK/$mode"
    mkdir -m 700 "$LIDAWARE_RECOVERY_TEST_DIR"
    printf 0 > "$LIDAWARE_RECOVERY_TEST_DIR/awake"
    if [ "$mode" = crash-before-write ]; then export LIDAWARE_TEST_BEFORE_WRITE=1; else unset LIDAWARE_TEST_BEFORE_WRITE; fi
    if [ "$mode" = both-die ]; then export LIDAWARE_TEST_BOTH_DIE=1; else unset LIDAWARE_TEST_BOTH_DIE; fi
    if "$WORK/recovery-test" "$mode"; then
        if [ "$mode" != quit ] && [ "$mode" != handover ]; then echo "Expected simulated GUI death" >&2; exit 1; fi
    else
        status=$?
        if [ "$mode" = quit ] || [ "$mode" = handover ] || [ "$status" != 137 ]; then exit "$status"; fi
    fi
    if [ "$mode" = both-die ]; then
        test -s "$LIDAWARE_RECOVERY_TEST_DIR/restore-sleep"
        test "$(cat "$LIDAWARE_RECOVERY_TEST_DIR/awake")" = 1
        "$WORK/recovery-test" recover-only
    fi
    recovered=false
    for attempt in {1..50}; do
        if [ "$(cat "$LIDAWARE_RECOVERY_TEST_DIR/awake")" = 0 ] && [ ! -s "$LIDAWARE_RECOVERY_TEST_DIR/restore-sleep" ]; then
            recovered=true
            break
        fi
        sleep 0.1
    done
    if [ "$recovered" != true ]; then echo "Recovery failed: $mode" >&2; exit 1; fi
    echo "Restored sleep after $mode."
done
