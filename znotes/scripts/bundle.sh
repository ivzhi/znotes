#!/bin/sh
# Builds znotes.app (arm64, release) with the built-in plugins into build/. Usage: scripts/bundle.sh [debug|release]
# Needs cargo: the Markdown plugin is written in Rust. SCRATCH_PATH: the SwiftPM build folder (default .build).
set -eu
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
. scripts/env.sh

# First: without cargo it stops here, not after the long build.
plugins/markdown/build.sh
SCRATCH="${SCRATCH_PATH:-.build}"
swift build -c "$CONFIG" --arch "$ARCH" --product znotes --scratch-path "$SCRATCH"
BIN="$(swift build -c "$CONFIG" --arch "$ARCH" --scratch-path "$SCRATCH" --show-bin-path)/znotes"

APP=build/znotes.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin"
cp "$BIN" "$APP/Contents/MacOS/znotes"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# CI on Intel checks an app of its own architecture (scripts/env.sh).
if [ "$ARCH" != arm64 ]; then plutil -replace LSArchitecturePriority -json "[\"$ARCH\"]" "$APP/Contents/Info.plist"; fi
# When the app was built, in UTC: the "About" window shows it (AboutPanel.swift).
# A string, not a date: plutil of macOS 15 cannot extract JSON from a file that has a date (check-bundle-*.sh).
plutil -insert ZNotesBuildDate -string "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Texts of Info.plist that macOS shows itself, such as why znotes asks for access to a folder.
cp -R Resources/*.lproj "$APP/Contents/Resources/"
cp bin/znotes "$APP/Contents/Resources/bin/znotes"
if [ "$CONFIG" = release ]; then strip -rSTx "$APP/Contents/MacOS/znotes" 2>/dev/null || strip -x "$APP/Contents/MacOS/znotes"; fi
# Built-in plugins. Not in Contents/PlugIns: codesign takes every folder there for a bundle and refuses to sign the app.
# Their libraries are signed by their build scripts, before the app that seals them.
mkdir -p "$APP/Contents/Resources/Plugins"
cp -R plugins/markdown/dist/dev.znotes.markdown "$APP/Contents/Resources/Plugins/"
# The languages that come with znotes: only texts (docs/localization.md).
for folder in plugins/lang-*; do
  [ "$folder" != plugins/lang-template ] || continue
  cp -R "$folder" "$APP/Contents/Resources/Plugins/$(plutil -extract id raw "$folder/plugin.json")"
done
# The template a translator saves from the plugin manager (scripts/l10n.py keeps it up to date).
cp -R plugins/lang-template "$APP/Contents/Resources/lang-template"
cp THIRD_PARTY_LICENSES.txt "$APP/Contents/Resources/THIRD_PARTY_LICENSES.txt"
# Ad-hoc signature so the app runs locally; notarized signing comes with the DMG stage.
# Hardened runtime (ready for notarization) + disable-library-validation: plugins are signed by their authors.
codesign --force --options runtime --entitlements Resources/znotes.entitlements --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"
# The promise of README: the app stays small. Only for arm64: the Intel app is not published, CI only checks it.
SIZE_KB=$(du -sk "$APP" | cut -f1)
if [ "$CONFIG" = release ] && [ "$ARCH" = arm64 ] && [ "$SIZE_KB" -gt 15360 ]; then
  echo "bundle.sh: $APP takes $SIZE_KB KB, the limit is 15 MB" >&2
  exit 1
fi
echo "built $APP ($ARCH, $SIZE_KB KB)"
