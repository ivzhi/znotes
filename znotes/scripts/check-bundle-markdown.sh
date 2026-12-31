#!/bin/sh
# On the signed build/znotes.app with a clean profile: the built-in Markdown plugin is there and on, its web view works
# under the hardened runtime, diagrams of both languages are drawn, and images are shown: a local one, and after "Load" one from a web server without encryption,
# which gets no request before that. The same in WYSIWYG, where the plugin itself loads images; the permission is for both
# modes and ends with the tab and with znotes.
# Usage: scripts/check-bundle-markdown.sh   (after `make app`)
set -eu
cd "$(dirname "$0")/.."
APP=build/znotes.app
[ -x "$APP/Contents/MacOS/znotes" ] || { echo "build the app first: make app" >&2; exit 1; }
fail() { echo "check-bundle-markdown: $1" >&2; exit 1; }

codesign --verify --deep --strict "$APP" || fail "bad signature"
codesign -dv "$APP" 2>&1 | grep -q "flags=.*runtime" || fail "no hardened runtime"
[ -f "$APP/Contents/Resources/Plugins/dev.znotes.markdown/plugin.json" ] || fail "no built-in plugin"
IMAGE="$APP/Contents/Resources/Plugins/dev.znotes.markdown/znotes-markdown-image"
[ -x "$IMAGE" ] || fail "no program that decodes images"
codesign --verify --strict "$IMAGE" || fail "bad signature of $IMAGE"
codesign -dv "$IMAGE" 2>&1 | grep -q "flags=.*runtime" || fail "no hardened runtime in $IMAGE"
DIAGRAM="$APP/Contents/Resources/Plugins/dev.znotes.markdown/znotes-diagram"
[ -x "$DIAGRAM" ] || fail "no program that draws diagrams"
codesign --verify --strict "$DIAGRAM" || fail "bad signature of $DIAGRAM"
codesign -dv "$DIAGRAM" 2>&1 | grep -q "flags=.*runtime" || fail "no hardened runtime in $DIAGRAM"
[ "$(codesign -d --entitlements - --xml "$DIAGRAM" 2>/dev/null | plutil -convert json -o - -)" = '{"com.apple.security.cs.allow-jit":true}' ] ||
    fail "$DIAGRAM needs allow-jit, and only it"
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
cp "$TMP/web/b.png" "$TMP/web/c.png"
cat > "$TMP/server.py" <<'PY'
import functools, http.server, os, socketserver, sys, time
class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        with open(sys.argv[1] + "/requests", "a") as f: f.write(f"{self.path} {time.time()}\n")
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
printf '# Signed\n\n**it works**\n\n![local](Мои%%20заметки/a%%20b.png)\n\n![web](http://127.0.0.1:%s/b.png)\n\n```mermaid\ngraph TD; A-->B\n```\n\n```plantuml\n!include https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML/master/C4_Container.puml\nPerson(u, "User")\n```\n' "$(cat "$TMP/port")" > "$TMP/a.md"
printf 'top\n\n![local](Мои%%20заметки/a%%20b.png)\n\n![web](http://127.0.0.1:%s/c.png)\n' "$(cat "$TMP/port")" > "$TMP/w.md"
P=dev.znotes.markdown
state() { printf '{"op": "pluginUntil", "name": "%s/test-state", "path": "%s/s.json", "pattern": "%s", "timeout": 20}' "$P" "$TMP" "$1"; }
FRAME=$(state 'c.png\":\"frame+')
IMAGE=$(state 'c.png\":\"image (32')
# run <scenario>: the app with the script $TMP/<scenario>.json, to its end.
run() {
    ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_LANG=ru ZNOTES_TEST_SCRIPT="$TMP/$1.json" "$APP/Contents/MacOS/znotes" >"$TMP/log" 2>&1 &
    pid=$!
    i=0
    while kill -0 "$pid" 2>/dev/null && [ $i -lt 450 ]; do sleep 0.1; i=$((i + 1)); done
    kill -0 "$pid" 2>/dev/null && { python3 -B scripts/report_hang.py "$pid" "$1" "$TMP/log" || true; kill -9 "$pid"; fail "the app did not quit: $1"; }
    wait "$pid" || { tail -20 "$TMP/log" >&2; fail "no page or no image: $1"; }
}
# Other programs of this computer may look into any open port, so only the images count.
requests() { grep -c "^/$1 " "$TMP/requests" || true; }
cat > "$TMP/split.json" <<JSON
[{"op": "open", "path": "$TMP/a.md"},
 {"op": "pluginCommand", "name": "$P/mode-split"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/text.json", "pattern": "it works", "timeout": 20,
  "text": "document.querySelector('strong').textContent"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/image.json", "pattern": "64",
  "text": "document.querySelector('.pic img[alt=local]').naturalWidth"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/diagram.json", "pattern": "true", "timeout": 20,
  "text": "[...document.querySelectorAll('.diagram img')].filter(i => i.naturalWidth > 50).length === 2"},
 {"op": "wait", "ms": 500},
 {"op": "pluginCommand", "name": "$P/load-images"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/web.json", "pattern": "32",
  "text": "document.querySelector('.pic img[alt=web]').naturalWidth"},
 {"op": "pluginState", "path": "$TMP/state.json"},
 {"op": "quit"}]
JSON
run split
grep -q '"enabled" : true' "$TMP/state.json" || fail "the plugin is off in a clean profile"
[ "$(requests b.png)" = 1 ] || fail "one request for the image was expected: $(cat "$TMP/requests")"

cat > "$TMP/wysiwyg.json" <<JSON
[{"op": "open", "path": "$TMP/w.md"},
 {"op": "pluginCommand", "name": "$P/mode-wysiwyg"},
 $(state 'b.png\":\"image (64'), $FRAME,
 {"op": "wait", "ms": 1000},
 {"op": "mark", "path": "$TMP/load"},
 {"op": "pluginCommand", "name": "$P/load-images"},
 $IMAGE,
 {"op": "pluginCommand", "name": "$P/mode-split"},
 {"op": "pluginUntil", "name": "$P/test-eval", "path": "$TMP/both.json", "pattern": "32", "timeout": 20,
  "text": "document.querySelector('.pic img[alt=web]').naturalWidth"},
 {"op": "pluginCommand", "name": "$P/mode-wysiwyg"},
 $IMAGE,
 {"op": "quit"}]
JSON
run wysiwyg
before=$(awk -v load="$(cat "$TMP/load")" '$1 == "/c.png" && $2 < load' "$TMP/requests")
[ -z "$before" ] || fail "a request before \"Load\": $before"
count=$(requests c.png)
[ "$count" -ge 1 ] || fail "no request for the image in WYSIWYG"
# After a restart, and again after ⌘⇧T, there are frames and no requests.
cat > "$TMP/again.json" <<JSON
[$FRAME, {"op": "wait", "ms": 1000},
 {"op": "action", "name": "closeTab:"}, {"op": "wait", "ms": 300}, {"op": "action", "name": "reopenClosedTab:"},
 $FRAME, {"op": "wait", "ms": 1000}, {"op": "quit"}]
JSON
run again
[ "$(requests c.png)" = "$count" ] || fail "a request without the permission: $(cat "$TMP/requests")"
echo "check-bundle-markdown: signed app shows Markdown, diagrams, a local image and one from the web in both modes OK"
