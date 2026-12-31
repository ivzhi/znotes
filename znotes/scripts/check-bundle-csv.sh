#!/bin/sh
# On the signed build/znotes.app with a clean profile: the CSV plugin is not a part of the app, but the app installs it from
# its folder and it checks a file.
# Usage: scripts/check-bundle-csv.sh   (after `make app` and `make csv`)
set -eu
cd "$(dirname "$0")/.."
APP=build/znotes.app
PLUGIN=plugins/csv/dist/dev.znotes.csv
[ -x "$APP/Contents/MacOS/znotes" ] || { echo "build the app first: make app" >&2; exit 1; }
[ -f "$PLUGIN/plugin.json" ] || { echo "build the plugin first: make csv" >&2; exit 1; }
fail() { echo "check-bundle-csv: $1" >&2; exit 1; }

inside=$(find "$APP" -iname "*csv*")
[ -z "$inside" ] || fail "the app contains $inside"
[ -s "$PLUGIN/THIRD_PARTY_LICENSES.txt" ] || fail "no licenses"
codesign --verify --strict "$PLUGIN/libznotes_csv.dylib" || fail "bad signature of the plugin"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
printf 'a;b\n1;2\n3\n4;5\n' > "$TMP/a.csv"
cat > "$TMP/script.json" <<JSON
[{"op": "open", "path": "$TMP/a.csv"},
 {"op": "pluginState", "path": "$TMP/before.json"},
 {"op": "installPlugin", "path": "$(pwd)/$PLUGIN"},
 {"op": "ui-wait", "name": "status", "text": "(строка 3, запись 3"},
 {"op": "pluginState", "path": "$TMP/state.json"},
 {"op": "quit"}]
JSON
ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_LANG=ru ZNOTES_TEST_SCRIPT="$TMP/script.json" "$APP/Contents/MacOS/znotes" >/dev/null 2>"$TMP/log" &
pid=$!
i=0
while kill -0 "$pid" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
kill -0 "$pid" 2>/dev/null && { python3 -B scripts/report_hang.py "$pid" install "$TMP/log" || true; kill -9 "$pid"; fail "app did not quit"; }
[ -f "$TMP/state.json" ] || { cat "$TMP/log" >&2; fail "the plugin has not checked the file"; }
! grep -q "dev.znotes.csv" "$TMP/before.json" || fail "the plugin is there before it was installed"
echo "check-bundle-csv: the signed app has no CSV plugin and installs it OK"
