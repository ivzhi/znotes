#!/bin/sh
# On the signed build/znotes.app with a clean profile: the built-in Markdown plugin is there and on, its web view works
# under the hardened runtime, and images are shown: a local one, and after "Load" one from a web server without encryption,
# which gets no request before that.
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

[ "$(plutil -extract NSAppTransportSecurity json -o - "$APP/Contents/Info.plist")" = '{"NSAllowsArbitraryLoads":true}' ] ||
    fail "http images need NSAllowsArbitraryLoads, and only it"

TMP=$(mktemp -d)
server=
# `wait` returns the code of the killed server, which must not become the code of the script.
trap '[ -z "$server" ] || { kill "$server" || true; wait "$server" || true; } 2>/dev/null; rm -rf "$TMP"' EXIT
mkdir "$TMP/Мои заметки" "$TMP/web"
sips -s format png Resources/AppIcon.icns --resampleWidth 64 --out "$TMP/Мои заметки/a b.png" >/dev/null
sips -s format png Resources/AppIcon.icns --resampleWidth 32 --out "$TMP/web/b.png" >/dev/null
cat > "$TMP/server.py" <<'PY'
import functools, http.server, os, socketserver, sys
class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        with open(sys.argv[1] + "/requests", "a") as f: f.write(self.path + "\n")
# Not http.server.ThreadingHTTPServer: it looks up the name of the computer at the start, which can take many seconds.
socketserver.ThreadingTCPServer.daemon_threads = True
server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), functools.partial(Handler, directory=sys.argv[1] + "/web"))
with open(sys.argv[1] + "/port.tmp", "w") as f: f.write(str(server.server_address[1]))
os.rename(sys.argv[1] + "/port.tmp", sys.argv[1] + "/port")
server.serve_forever()
PY
python3 "$TMP/server.py" "$TMP" 2>"$TMP/server.log" &
server=$!
i=0
while [ ! -f "$TMP/port" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
[ -f "$TMP/port" ] || { cat "$TMP/server.log" >&2; fail "no local web server"; }
printf '# Signed\n\n**it works**\n\n![local](Мои%%20заметки/a%%20b.png)\n\n![web](http://127.0.0.1:%s/b.png)\n' "$(cat "$TMP/port")" > "$TMP/a.md"
P=dev.znotes.markdown
cat > "$TMP/script.json" <<JSON
[{"op": "open", "path": "$TMP/a.md"},
 {"op": "pluginCommand", "name": "$P/mode-split"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/text.json", "pattern": "it works", "timeout": 20,
  "text": "document.querySelector('strong').textContent"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/image.json", "pattern": "64",
  "text": "document.querySelector('.pic img[alt=local]').naturalWidth"},
 {"op": "wait", "ms": 500},
 {"op": "pluginCommand", "name": "$P/load-images"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/web.json", "pattern": "32",
  "text": "document.querySelector('.pic img[alt=web]').naturalWidth"},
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
# Other programs of this computer may look into any open port, so only the image counts.
[ "$(grep -cx /b.png "$TMP/requests")" = 1 ] || fail "one request for the image was expected: $(cat "$TMP/requests")"
echo "check-bundle-markdown: signed app shows Markdown, a local image and one from the web OK"
