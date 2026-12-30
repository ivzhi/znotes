#!/bin/sh
# Packs build/znotes.app into build/znotes-<version>-<arch>.dmg and checks the result. Usage: scripts/dmg.sh   (after `make app`)
# In the window of the image: znotes, an arrow and Applications. Only tools of macOS and Xcode are used.
set -eu
cd "$(dirname "$0")/.."
. scripts/env.sh
fail() { echo "dmg.sh: $*" >&2; exit 1; }
APP=build/znotes.app
[ -x "$APP/Contents/MacOS/znotes" ] || fail "build the app first: make app"
codesign --verify --deep --strict "$APP"
VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
DMG=build/znotes-$VERSION-$(lipo -archs "$APP/Contents/MacOS/znotes").dmg
# After a failure there is no image rather than an old one.
rm -f "$DMG"

TMP=$(mktemp -d)
# `swift` leaves an empty folder of its own there.
export TMPDIR="$TMP"
MOUNT=$TMP/mount
mkdir "$MOUNT"
# Other programs, such as Spotlight, may hold a new volume for a moment.
unmount() {
  for _ in 1 2 3 4 5; do
    hdiutil detach "$MOUNT" -quiet 2>/dev/null && return
    sleep 1
  done
  hdiutil detach "$MOUNT" -force -quiet
}
mounted() { mount | grep -qF "$(cd "$TMP" && pwd -P)/mount ("; }
cleanup() {
  code=$?
  trap - EXIT
  # Without -rf over a volume that is still there.
  if mounted && ! unmount; then echo "dmg.sh: cannot unmount $MOUNT" >&2; exit 1; fi
  rm -rf "$TMP"
  exit $code
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# shellcheck disable=SC2046 # several numbers
swift scripts/dmg-background.swift "$TMP/background.tiff" $(python3 -B scripts/dmg_layout.py --places)

# HFS+: the alias of the background in .DS_Store is of this file system. Mounted aside, so Finder does not write there.
SIZE_KB=$(($(du -sk "$APP" | cut -f1) + 10240))
hdiutil create -quiet -size "${SIZE_KB}k" -fs HFS+ -volname znotes -type UDIF "$TMP/draft.dmg"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$MOUNT" "$TMP/draft.dmg"
# Without the extended attributes, which are of this machine: the signature is in the files.
ditto --noextattr --noqtn --noacl "$APP" "$MOUNT/znotes.app"
ln -s /Applications "$MOUNT/Applications"
mkdir "$MOUNT/.background"
cp -X "$TMP/background.tiff" "$MOUNT/.background/background.tiff"
cp -X Resources/AppIcon.icns "$MOUNT/.VolumeIcon.icns"
# The flag "has its own icon" in what Finder knows about the volume.
xattr -wx com.apple.FinderInfo "$(printf '%016d0400%044d' 0 0)" "$MOUNT"
python3 -B scripts/dmg_layout.py "$MOUNT" .background/background.tiff
rm -rf "$MOUNT/.fseventsd" "$MOUNT/.Trashes"
unmount
# As in bundle.sh, and here in the whole volume, before it is compressed: with its free space and .DS_Store.
if LC_ALL=C grep -qaF -e "$HOME/" -e "$(pwd)/" -e "$TMP" "$TMP/draft.dmg"; then fail "a path of this machine is in the image"; fi
# ULMO (LZMA) opens in macOS 10.15 and newer.
hdiutil convert -quiet "$TMP/draft.dmg" -format ULMO -o "$TMP/znotes.dmg"
# A Developer ID later: bundle.sh signs the app with it, and here the image is signed (codesign), sent to Apple
# (notarytool submit --wait) and gets the ticket (stapler staple), before the checks below.

hdiutil verify -quiet "$TMP/znotes.dmg"
hdiutil attach -quiet -nobrowse -noautoopen -readonly -mountpoint "$MOUNT" "$TMP/znotes.dmg"
visible=$(ls "$MOUNT" | tr '\n' ' ')
[ "$visible" = "Applications znotes.app " ] || fail "extra files in the image: $visible"
[ "$(readlink "$MOUNT/Applications")" = /Applications ] || fail "no link to /Applications"
ditto "$MOUNT/znotes.app" "$TMP/znotes.app"
diff -r "$APP" "$TMP/znotes.app" || fail "the app in the image differs from $APP"
codesign --verify --deep --strict "$TMP/znotes.app"
unmount
mv "$TMP/znotes.dmg" "$DMG"
echo "built $DMG ($(du -k "$DMG" | cut -f1) KB)"
