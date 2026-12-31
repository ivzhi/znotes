#!/bin/sh
# On the signed build/znotes.app (hardened runtime, library validation on unless the entitlement is there):
# install the ad-hoc signed Rust example, run its command and check the result.
# Usage: scripts/check-bundle-plugin.sh   (after `make app` and `make example-plugin`)
set -eu
cd "$(dirname "$0")/.."
APP=build/znotes.app
PLUGIN=sdk/rust/examples/uppercase/dist/uppercase
[ -x "$APP/Contents/MacOS/znotes" ] || { echo "build the app first: make app" >&2; exit 1; }
[ -f "$PLUGIN/plugin.json" ] || { echo "build the example first: make example-plugin" >&2; exit 1; }

codesign -d --entitlements - "$APP" 2>/dev/null | grep -q "com.apple.security.cs.disable-library-validation" \
    || { echo "check-bundle-plugin: entitlement missing" >&2; exit 1; }
codesign -dv "$APP" 2>&1 | grep -q "flags=.*runtime" || { echo "check-bundle-plugin: no hardened runtime" >&2; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/script.json" <<JSON
[{"op": "type", "text": "hello"},
 {"op": "installPlugin", "path": "$(pwd)/$PLUGIN"},
 {"op": "select", "range": [0, 5]},
 {"op": "pluginCommand", "name": "dev.znotes.uppercase/upper"},
 {"op": "pluginState", "path": "$TMP/state.json"},
 {"op": "quit"}]
JSON
ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_LANG=ru ZNOTES_TEST_SCRIPT="$TMP/script.json" "$APP/Contents/MacOS/znotes" >"$TMP/log" 2>&1 &
pid=$!
i=0
while kill -0 "$pid" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
kill -0 "$pid" 2>/dev/null && { python3 -B scripts/report_hang.py "$pid" command "$TMP/log" || true; kill -9 "$pid"; echo "check-bundle-plugin: app did not quit" >&2; exit 1; }
grep -q '"text" : "HELLO"' "$TMP/state.json" || { echo "check-bundle-plugin: plugin command did not run" >&2; cat "$TMP/state.json" >&2; exit 1; }
grep -q '"loaded" : true' "$TMP/state.json" || { echo "check-bundle-plugin: plugin not loaded" >&2; exit 1; }
echo "check-bundle-plugin: signed app loads the ad-hoc signed example plugin OK"
