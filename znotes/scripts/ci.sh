#!/bin/sh
# CI entry point: Rust SDK, build, unit + end-to-end tests, app bundle.
set -eu
cd "$(dirname "$0")/.."
. scripts/env.sh
swift --version
# CrashGuard E2E crash the app on purpose: no "quit unexpectedly" dialogs on the runner (crash reports are still written).
if [ -n "${CI:-}" ]; then defaults write com.apple.CrashReporter DialogType none; fi
# Texts of the interface: every one goes through L (docs/localization.md).
python3 -B scripts/test_l10n.py --quiet
python3 -B scripts/l10n.py check
# Rust SDK first: the E2E tests install the example plugin it builds.
scripts/sdk.sh
scripts/markdown.sh
swift build --arch arm64
ZNOTES_E2E_REQUIRED=1 ZNOTES_RUST_REQUIRED=1 swift test --arch arm64
scripts/bundle.sh release
plutil -lint build/znotes.app/Contents/Info.plist
test "$(plutil -extract CFBundleIconFile raw build/znotes.app/Contents/Info.plist)" = AppIcon
cmp Resources/AppIcon.icns build/znotes.app/Contents/Resources/AppIcon.icns
codesign --verify build/znotes.app
# Signed bundle (hardened runtime + disable-library-validation) loads the ad-hoc signed Rust example.
scripts/check-bundle-plugin.sh
# The built-in Markdown plugin in the same signed app: the web view works, a local image is shown.
scripts/check-bundle-markdown.sh
