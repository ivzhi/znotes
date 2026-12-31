#!/bin/sh
# Every file of a release in build/dist: the disk image, an archive of each plugin that is not in the app, SHA256SUMS.txt.
# Usage: scripts/dist.sh   (after `make app`; or everything at once: make dist)
# A plugin is any folder plugins/<name> with plugin.json whose id is not in the app. Its build.sh leaves the folder to install
# in dist/<id>; without build.sh the folder itself is installed (languages). So a new plugin needs no change here.
set -eu
cd "$(dirname "$0")/.."
. scripts/env.sh
fail() { echo "dist.sh: $*" >&2; exit 1; }
APP=build/znotes.app
OUT=build/dist
[ -x "$APP/Contents/MacOS/znotes" ] || fail "build the app first: make app"
# After a failure there are no files rather than old ones.
rm -rf "$OUT"
scripts/dmg.sh
VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")

TMP=$(mktemp -d)
pid=
trap 'if [ -n "$pid" ]; then kill -9 "$pid" 2>/dev/null || :; fi; rm -rf "$TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
mkdir "$TMP/dist"
cp "build/znotes-$VERSION-$ARCH.dmg" "$TMP/dist/"

# The app installs the plugin from this folder with a clean profile, and it loads for a file it is made for.
check_install() {
  folder=$1 id=$2 profile=$TMP/profile-$2
  mkdir "$profile"
  extension=$(plutil -extract activation.extensions.0 raw "$folder/plugin.json" 2>/dev/null) || extension=txt
  echo text > "$profile/a.$extension"
  # An error of the plugin stands between these keys, so the text is not found. Not loaded by itself: a language and a plugin
  # with manual activation.
  expected="\\\"enabled\\\":true,\\\"id\\\":\\\"$id\\\""
  activation=$(plutil -extract activation raw "$folder/plugin.json" 2>/dev/null) || activation=manual
  if [ "$activation" != manual ]; then expected="$expected,\\\"loaded\\\":true"; fi
  cat > "$profile/script.json" <<JSON
[{"op": "installPlugin", "path": "$folder"},
 {"op": "open", "path": "$profile/a.$extension"},
 {"op": "ui-wait", "name": "plugins", "text": "$expected"},
 {"op": "pluginState", "path": "$profile/state.json"},
 {"op": "quit"}]
JSON
  ZNOTES_SUPPORT_DIR="$profile/support" ZNOTES_LANG=en ZNOTES_TEST_SCRIPT="$profile/script.json" \
    "$APP/Contents/MacOS/znotes" >/dev/null 2>"$profile/log" &
  pid=$!
  i=0
  while kill -0 "$pid" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then fail "$id: the app did not quit"; fi
  pid=
  [ -f "$profile/state.json" ] || { cat "$profile/log" >&2; fail "$id: the app cannot install the plugin or it does not load"; }
}

for manifest in plugins/*/plugin.json; do
  source=${manifest%/plugin.json}
  [ "$source" != plugins/lang-template ] || continue
  # A language may have no id, but the folder in the archive is named by it.
  id=$(plutil -extract id raw "$manifest" 2>/dev/null) || fail "$manifest has no id"
  [ ! -d "$APP/Contents/Resources/Plugins/$id" ] || continue
  if [ -f "$source/build.sh" ]; then
    "$source/build.sh"
    folder=$source/dist/$id
  else
    folder=$source
  fi
  [ -f "$folder/plugin.json" ] || fail "$id: no $folder/plugin.json"
  name=$id-$(plutil -extract version raw "$folder/plugin.json")
  if library=$(plutil -extract library raw "$folder/plugin.json" 2>/dev/null); then name=$name-$ARCH; else library=; fi

  # Without what Finder and macOS add to files: .DS_Store, extended attributes, the owner.
  mkdir "$TMP/pack-$id" "$TMP/unpacked-$id"
  ditto --noextattr --noqtn --noacl "$folder" "$TMP/pack-$id/$id"
  find "$TMP/pack-$id" -name .DS_Store -delete
  (cd "$TMP/pack-$id" && zip -qrX "$TMP/dist/$name.zip" "$id")

  # The checks are of the archive, as the user gets it.
  ditto -x -k "$TMP/dist/$name.zip" "$TMP/unpacked-$id"
  [ "$(ls -A "$TMP/unpacked-$id")" = "$id" ] || fail "$name.zip: not one folder $id"
  unpacked=$TMP/unpacked-$id/$id
  diff -r "$TMP/pack-$id/$id" "$unpacked" || fail "$name.zip differs from $folder"
  if [ -n "$library" ]; then
    [ -s "$unpacked/THIRD_PARTY_LICENSES.txt" ] || fail "$name.zip: no licenses"
    [ "$(lipo -archs "$unpacked/$library")" = "$ARCH" ] || fail "$name.zip: $library is not for $ARCH"
    codesign --verify --strict "$unpacked/$library" || fail "$name.zip: bad signature of $library"
  fi
  # As in bundle.sh.
  if leaked=$(grep -rlaF -e "$HOME/" -e "$(pwd)/" "$unpacked"); then fail "$name.zip: a path of this machine is in $leaked"; fi
  check_install "$unpacked" "$id"
  echo "packed $name.zip"
done

(cd "$TMP/dist" && shasum -a 256 -- * > "$TMP/SHA256SUMS.txt" && mv "$TMP/SHA256SUMS.txt" .)
mv "$TMP/dist" "$OUT"
echo "built $OUT:"
cat "$OUT/SHA256SUMS.txt"
