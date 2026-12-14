#!/bin/bash
# These checks need the full checkout and only run on the macOS build host.
set -euo pipefail
cd "${CI_PRIMARY_REPOSITORY_PATH:-$(dirname "$0")/..}"
./scripts/check-toolchain.sh
./scripts/check-strings.sh
./scripts/test-recovery.sh
