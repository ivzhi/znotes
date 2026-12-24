#!/bin/sh
# On the signed build/znotes.app: texts of macOS inside znotes (open and save panels, "Undo", errors) are in the language
# chosen in the settings, not in the language of macOS; a restart from the settings window opens the app in the new one.
# An executable without a bundle has no Info.plist, so the E2E tests cannot check this.
# Usage: scripts/check-bundle-language.sh   (after `make app`)
set -eu
cd "$(dirname "$0")/.."
APP=$(pwd)/build/znotes.app
[ -x "$APP/Contents/MacOS/znotes" ] || { echo "build the app first: make app" >&2; exit 1; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "check-bundle-language: $*" >&2; exit 1; }

# run <name> <languages of macOS> <setting> <steps>
run() {
  mkdir -p "$TMP/$1"
  printf '{"settingsVersion": 1, "language": "%s"}' "$3" > "$TMP/$1/settings.json"
  printf '%s' "$4" > "$TMP/$1.script"
  ZNOTES_SUPPORT_DIR="$TMP/$1" ZNOTES_TEST_SCRIPT="$TMP/$1.script" "$APP/Contents/MacOS/znotes" -AppleLanguages "$2" 2>"$TMP/$1.log" &
}
texts() { printf '[{"op": "system-texts", "path": "%s"}, {"op": "quit"}]' "$TMP/$1.json"; }
# The same, and `LANG` of the console.
texts_and_lang() {
  printf '[{"op": "system-texts", "path": "%s"}, {"op": "console-toggle"}, {"op": "console-send", "text": "echo L=$LANG=\\n"}, ' "$TMP/$1.json"
  printf '{"op": "console-wait-for", "text": "UTF-8="}, {"op": "dump", "path": "%s"}, {"op": "quit"}]' "$TMP/$1.dump"
}
lang() { wait_for "$TMP/$1.dump"; plutil -extract console.activeText raw "$TMP/$1.dump" | sed -n 's/.*L=\([^=$]*UTF-8\)=.*/\1/p' | head -1; }
wait_for() { # <file>
  i=0
  while [ ! -s "$1" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  [ -s "$1" ] || { cat "$TMP"/*.log >&2; fail "no $(basename "$1")"; }
}
# expect <name> <language> <open> <save> <undo> <a word of the error>
expect() {
  wait_for "$TMP/$1.json"
  for pair in "language=$2" "applied=1" "open=$3" "save=$4" "undo=$5"; do
    got=$(plutil -extract "${pair%%=*}" raw "$TMP/$1.json")
    [ "$got" = true ] && got=1
    [ "$got" = "${pair#*=}" ] || { cat "$TMP/$1.json" >&2; fail "$1: ${pair%%=*} is “$got”, not “${pair#*=}”"; }
  done
  plutil -extract error raw "$TMP/$1.json" | grep -q "$6" || { cat "$TMP/$1.json" >&2; fail "$1: the error is not in “$2”"; }
}

run ru-on-en '("en")' ru "$(texts_and_lang ru-on-en)"
run en-on-ru '("ru")' en "$(texts_and_lang en-on-ru)"
run en-on-en '("en")' en "$(texts_and_lang en-on-en)"
run system-de '("de")' system "$(texts system-de)"
run system-de-ru '("de", "ru")' system "$(texts system-de-ru)"
# The likely script of zh-TW is looked up before the language is set.
run system-zh-ru '("zh-TW", "ru")' system "$(texts system-zh-ru)"
expect ru-on-en ru Открыть Сохранить Отменить "Не удалось"
expect en-on-ru en Open Save Undo "couldn"
expect system-de en Open Save Undo "couldn"
expect system-de-ru ru Открыть Сохранить Отменить "Не удалось"
expect system-zh-ru ru Открыть Сохранить Отменить "Не удалось"
RU=$(lang ru-on-en) EN=$(lang en-on-en)
[ -n "$RU" ] && [ "$RU" = "$EN" ] || fail "LANG of the console follows the language of znotes: “$RU” and “$EN”"
wait

texts restarted > "$TMP/restarted.script"
export ZNOTES_TEST_RESTART_SCRIPT="$TMP/restarted.script" ZNOTES_TEST_ALERT_ANSWER=first
run restart '("en")' en '[{"op": "language", "name": "ru"}, {"op": "wait", "ms": 30000}, {"op": "quit"}]'
expect restarted ru Открыть Сохранить Отменить "Не удалось"
wait

LANGUAGES=$(plutil -extract CFBundleLocalizations json -o - "$APP/Contents/Info.plist")
[ "$LANGUAGES" = '["ru","en"]' ] || fail "Info.plist declares $LANGUAGES: only languages that znotes has"
codesign --verify --strict "$APP" || fail "the signature is broken after the runs"
echo "check-bundle-language: texts of macOS follow the language of znotes OK"
