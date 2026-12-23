#!/bin/sh
# Builds znotes.app (arm64, release) into build/. Usage: scripts/bundle.sh [debug|release]
set -eu
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
. scripts/env.sh

swift build -c "$CONFIG" --arch arm64 --product znotes
BIN="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)/znotes"

APP=build/znotes.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin"
cp "$BIN" "$APP/Contents/MacOS/znotes"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp bin/znotes "$APP/Contents/Resources/bin/znotes"
if [ "$CONFIG" = release ]; then strip -rSTx "$APP/Contents/MacOS/znotes" 2>/dev/null || strip -x "$APP/Contents/MacOS/znotes"; fi
# Ad-hoc signature so the app runs locally; notarized signing comes with the DMG stage.
# Hardened runtime (ready for notarization) + disable-library-validation: plugins are signed by their authors.
codesign --force --options runtime --entitlements Resources/znotes.entitlements --sign - "$APP" >/dev/null
echo "built $APP ($(du -sh "$APP" | cut -f1))"
