#!/bin/sh
# On the signed build/znotes.app with a clean profile: the built-in Markdown plugin is there and on, its web view works
# under the hardened runtime, and a local image is shown.
# Usage: scripts/check-bundle-markdown.sh   (after `make app`)
set -eu
cd "$(dirname "$0")/.."
APP=build/znotes.app
[ -x "$APP/Contents/MacOS/znotes" ] || { echo "build the app first: make app" >&2; exit 1; }
fail() { echo "check-bundle-markdown: $1" >&2; exit 1; }

codesign --verify --deep --strict "$APP" || fail "bad signature"
codesign -dv "$APP" 2>&1 | grep -q "flags=.*runtime" || fail "no hardened runtime"
[ -f "$APP/Contents/Resources/Plugins/dev.znotes.markdown/plugin.json" ] || fail "no built-in plugin"
[ -s "$APP/Contents/Resources/THIRD_PARTY_LICENSES.txt" ] || fail "no licenses"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
printf '# Signed\n\n**it works**\n' > "$TMP/a.md"
mkdir "$TMP/Мои заметки"
sips -s format png Resources/AppIcon.icns --resampleWidth 64 --out "$TMP/Мои заметки/a b.png" >/dev/null
P=dev.znotes.markdown
cat > "$TMP/script.json" <<JSON
[{"op": "open", "path": "$TMP/a.md"},
 {"op": "pluginCommand", "name": "$P/mode-split"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/text.json", "pattern": "it works", "timeout": 20,
  "text": "document.querySelector('strong').textContent"},
 {"op": "pluginCommand", "name": "$P/test-image", "text": "$TMP/Мои заметки/a b.png"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/image.json", "pattern": "64",
  "text": "document.getElementById('test').naturalWidth"},
 {"op": "pluginState", "path": "$TMP/state.json"},
 {"op": "quit"}]
JSON
ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_LANG=ru ZNOTES_TEST_SCRIPT="$TMP/script.json" "$APP/Contents/MacOS/znotes" >"$TMP/log" 2>&1 &
pid=$!
i=0
while kill -0 "$pid" 2>/dev/null && [ $i -lt 450 ]; do sleep 0.1; i=$((i + 1)); done
kill -0 "$pid" 2>/dev/null && { kill -9 "$pid"; fail "the app did not quit"; }
[ -f "$TMP/state.json" ] || { tail -20 "$TMP/log" >&2; fail "no page or no image in the web view"; }
grep -q '"enabled" : true' "$TMP/state.json" || fail "the plugin is off in a clean profile"
echo "check-bundle-markdown: signed app shows Markdown and a local image OK"
