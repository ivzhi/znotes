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
if [ "$CONFIG" = release ]; then LINK=$RELEASE_LINK; else LINK=; fi
# shellcheck disable=SC2086 # several options
swift build -c "$CONFIG" --arch "$ARCH" $LINK --product znotes --scratch-path "$SCRATCH"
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
  to="$APP/Contents/Resources/Plugins/$(plutil -extract id raw "$folder/plugin.json")"
  cp -R "$folder" "$to"
  # Without the indents, which are for people: 30 KB less in every language.
  python3 -c '
import json, sys
with open(sys.argv[1], encoding="utf-8") as f: texts = json.load(f)
with open(sys.argv[2], "w", encoding="utf-8") as f: json.dump(texts, f, ensure_ascii=False, separators=(",", ":"))
' "$folder/strings.json" "$to/strings.json"
done
# The template a translator saves from the plugin manager (scripts/l10n.py keeps it up to date).
cp -R plugins/lang-template "$APP/Contents/Resources/lang-template"
cp THIRD_PARTY_LICENSES.txt "$APP/Contents/Resources/THIRD_PARTY_LICENSES.txt"
# Ad-hoc signature so the app runs locally; notarized signing needs a Developer ID (see also dmg.sh).
# Hardened runtime (ready for notarization) + disable-library-validation: plugins are signed by their authors.
codesign --force --options runtime --entitlements Resources/znotes.entitlements --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"
# No file of the published app names folders of the machine that built it: they can tell who did.
# Only in release: a debug build keeps the paths of the sources for the debugger.
if [ "$CONFIG" = release ] && leaked=$(grep -rlaF -e "$HOME/" -e "$(pwd)/" "$APP"); then
  echo "bundle.sh: a path of this machine is in:" >&2
  echo "$leaked" >&2
  exit 1
fi
# The promise of README: the app stays small. The same code takes more place on Intel, by X86_64_EXTRA_KB. That app is not
# published, but a pull request may be checked only there, so its limit catches the growth too. The number is the difference
# of one commit on both runners of CI (1076 KB), rounded down: with a smaller one the check on Intel is stricter, not later.
LIMIT_KB=15360
X86_64_EXTRA_KB=1050
if [ "$ARCH" = x86_64 ]; then LIMIT_KB=$((LIMIT_KB + X86_64_EXTRA_KB)); fi
SIZE_KB=$(du -sk "$APP" | cut -f1)
if [ "$CONFIG" = release ] && [ "$SIZE_KB" -gt "$LIMIT_KB" ]; then
  echo "bundle.sh: $APP takes $SIZE_KB KB, the limit for $ARCH is $LIMIT_KB KB" >&2
  exit 1
fi
echo "built $APP ($ARCH, $SIZE_KB KB)"
if [ "$CONFIG" = release ] && [ $((LIMIT_KB - SIZE_KB)) -lt 300 ]; then
  if [ -n "${GITHUB_ACTIONS:-}" ]; then warning="::warning::"; else warning="warning: "; fi
  echo "${warning}bundle.sh: $((LIMIT_KB - SIZE_KB)) KB are left to the limit of the size ($ARCH, $LIMIT_KB KB)"
fi
