#!/bin/sh
# CI entry point: Rust SDK, build, unit + end-to-end tests, app bundle.
set -eu
cd "$(dirname "$0")/.."
. scripts/env.sh
swift --version
# CrashGuard E2E crash the app on purpose: no "quit unexpectedly" dialogs on the runner (crash reports are still written).
if [ -n "${CI:-}" ]; then defaults write com.apple.CrashReporter DialogType none; fi
# Temporary diagnostic run: only the tests of one class, idle and under load.
swift build --arch "$ARCH" --build-tests
swift test --arch "$ARCH" --skip-build --filter HighlightUpdateTests || true
for _ in $(seq 1 $(( $(sysctl -n hw.ncpu) * 2 ))); do sh -c 'while :; do :; done' & done
swift test --arch "$ARCH" --skip-build --filter HighlightUpdateTests || true
kill $(jobs -p)
exit 1
