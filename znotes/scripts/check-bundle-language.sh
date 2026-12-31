#!/bin/sh
# On the signed build/znotes.app: the built-in languages are there, and texts of macOS inside znotes (open and save panels, "Undo", errors) are in the language
# chosen in the settings, not in the language of macOS; a restart from the settings window opens the app in the new one.
# A language that Info.plist does not declare comes from the plugin in Tests/Fixtures/lang-de: its panels save and open.
# An executable without a bundle has no Info.plist, so the E2E tests cannot check this.
# Usage: scripts/check-bundle-language.sh   (after `make app`)
set -eu
cd "$(dirname "$0")/.."
APP=$(pwd)/build/znotes.app
[ -x "$APP/Contents/MacOS/znotes" ] || { echo "build the app first: make app" >&2; exit 1; }
TMP=$(mktemp -d)
# After a failure some apps may still run, and one that hangs would stay for good.
trap '{ kill -KILL $(jobs -pr) && wait; } 2>/dev/null || true; rm -rf "$TMP"' EXIT
# The shell of a console gets a home of its own: the profiles of the user can delay it, and the commands would get into the history of the user.
export HOME="$TMP/home"
mkdir -p "$HOME"
for file in .zshenv .zprofile .zshrc .bash_profile; do : > "$HOME/$file"; done
fail() { echo "check-bundle-language: $*" >&2; exit 1; }

# run <name> <languages of macOS> <setting> <steps>
run() {
  mkdir -p "$TMP/$1"
  printf '{"settingsVersion": 1, "language": "%s"}' "$3" > "$TMP/$1/settings.json"
  printf '%s' "$4" > "$TMP/$1.script"
  ZNOTES_SUPPORT_DIR="$TMP/$1" ZNOTES_TEST_SCRIPT="$TMP/$1.script" "$APP/Contents/MacOS/znotes" -AppleLanguages "$2" 2>"$TMP/$1.log" &
  echo $! > "$TMP/$1.pid"
}
texts() { printf '[{"op": "system-texts", "path": "%s"}, {"op": "quit"}]' "$TMP/$1.json"; }
# The same, and `LANG` of the console.
texts_and_lang() {
  printf '[{"op": "system-texts", "path": "%s"}, {"op": "console-toggle"}, {"op": "console-send", "text": "echo L=$LANG=\\n"}, ' "$TMP/$1.json"
  printf '{"op": "console-wait-for", "text": "UTF-8=", "timeout": 60}, {"op": "dump", "path": "%s"}, {"op": "quit"}]' "$TMP/$1.dump"
}
lang() { wait_for "$TMP/$1.dump"; plutil -extract console.activeText raw "$TMP/$1.dump" | sed -n 's/.*L=\([^=$]*UTF-8\)=.*/\1/p' | head -1; }
# Long, for a busy machine; an app that has ended without the file is not waited for.
wait_for() { # <file>: $TMP/<name>.<extension>
  pid=$(basename "$1")
  pid=$(cat "$TMP/${pid%.*}.pid" 2>/dev/null) || pid=
  i=0
  while [ ! -s "$1" ] && [ $i -lt 1800 ]; do
    [ -z "$pid" ] || kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  [ ! -s "$1" ] || return 0
  cat "$TMP"/*.log >&2
  [ $i -ge 1800 ] || fail "no $(basename "$1"): the app has ended without it"
  name=$(basename "$1")
  name=${name%.*}
  [ -z "$pid" ] || python3 -B scripts/report_hang.py "$pid" "$name" "$TMP/$name.log" || true
  # znotes itself starts the app after a restart: whether that one still runs is not known.
  fail "no $(basename "$1") in 3 minutes${pid:+: the app hangs}"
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
run es-on-en '("en")' es "$(texts es-on-en)"
run es-on-ru '("ru")' es "$(texts es-on-ru)"
run system-es '("es-MX")' system "$(texts system-es)"
run pt-BR-on-en '("en")' pt-BR "$(texts pt-BR-on-en)"
run pt-BR-on-ru '("ru")' pt-BR "$(texts pt-BR-on-ru)"
run system-pt-BR '("pt-BR")' system "$(texts system-pt-BR)"
run pt-PT-on-en '("en")' pt-PT "$(texts pt-PT-on-en)"
run pt-PT-on-ru '("ru")' pt-PT "$(texts pt-PT-on-ru)"
run system-pt-PT '("pt-PT")' system "$(texts system-pt-PT)"
run system-de '("de")' system "$(texts system-de)"
run system-de-ru '("de", "ru")' system "$(texts system-de-ru)"
# The likely script of zh-TW is looked up before the language is set.
run system-zh-ru '("zh-TW", "ru")' system "$(texts system-zh-ru)"
expect ru-on-en ru Открыть Сохранить Отменить "Не удалось"
expect en-on-ru en Open Save Undo "couldn"
# A language that comes with znotes: the usual panels of macOS, not those that znotes draws for the other ones.
for name in es-on-en es-on-ru system-es pt-BR-on-en pt-BR-on-ru system-pt-BR pt-PT-on-en pt-PT-on-ru system-pt-PT; do
  case $name in
    *pt-BR*) expect $name pt-BR Abrir Salvar Desfazer "não pôde ser aberto" ;;
    *pt-PT*) expect $name pt-PT Abrir Guardar Desfazer "Não foi possível" ;;
    *) expect $name es Abrir Guardar Deshacer "no ha podido" ;;
  esac
  [ "$(plutil -extract panelInProcess raw "$TMP/$name.json")" = false ] || fail "$name: znotes draws the panel itself"
done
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

# Languages from plugins: German is in macOS, Georgian is not.
mkdir -p "$TMP/lang-ka" "$TMP/files"
printf '{"type": "language", "language": "ka", "name": "ქართული", "version": "1.0.0"}' > "$TMP/lang-ka/plugin.json"
printf '{"format": 1, "strings": {"znotes": {}}}' > "$TMP/lang-ka/strings.json"
printf 'from a file' > "$TMP/files/in.txt"
for name in de ka de-remote; do
  code=${name%-remote}
  plugin=$(pwd)/Tests/Fixtures/lang-de
  [ "$code" = de ] || plugin=$TMP/lang-$code
  run "$name" '("en")' system "[{\"op\": \"installPlugin\", \"path\": \"$plugin\"}, {\"op\": \"quit\"}]"
done
wait
# panels <name> <arguments>: `system-texts`, then the text of a tab is saved and a file is opened through the panels.
panels() {
  name=$1
  shift
  cat > "$TMP/$name.script" <<JSON
[{"op": "system-texts", "path": "$TMP/$name.json"}, {"op": "type", "text": "from a tab"},
 {"op": "file-panel", "name": "save", "path": "$TMP/files/$name.txt", "text": "$TMP/$name.save"},
 {"op": "file-panel", "name": "open", "path": "$TMP/files/in.txt", "text": "$TMP/$name.open"},
 {"op": "dump", "path": "$TMP/$name.state"}, {"op": "quit"}]
JSON
  ZNOTES_LANG=${name%-remote} ZNOTES_SUPPORT_DIR="$TMP/$name" ZNOTES_TEST_SCRIPT="$TMP/$name.script" \
    "$APP/Contents/MacOS/znotes" -AppleLanguages '("en")' "$@" 2>"$TMP/$name.log" &
  echo $! > "$TMP/$name.pid"
}
panels de
panels ka
# The way back to the panels that another process draws: they are in the language of macOS, and the app still works.
panels de-remote -NSUseRemoteSavePanel YES
expect de de Öffnen Sichern Widerrufen "konnte nicht"
expect ka ka Open Save Undo "couldn"
for name in de ka de-remote; do
  # The app itself stops with an error when a panel does not select, save or open the file in time.
  wait_for "$TMP/$name.state"
  drawn=$(plutil -extract panelInProcess raw "$TMP/$name.json")
  if [ "$name" = de-remote ]; then
    [ "$drawn" = false ] || fail "$name: NSUseRemoteSavePanel does not bring the usual panel back"
  else
    [ "$drawn" = true ] || fail "$name: another process draws the panel"
    [ "$(cat "$TMP/files/$name.txt")" = "from a tab" ] || fail "$name: the save panel did not save the file"
    grep -q "from a file" "$TMP/$name.state" || fail "$name: the open panel did not open the file"
  fi
done
grep -q '"Abbrechen"' "$TMP/de.save" && grep -q '"Abbrechen"' "$TMP/de.open" || fail "de: no “Abbrechen” in the panels"
grep -q '"Cancel"' "$TMP/ka.save" || fail "ka: no “Cancel” in the save panel"
wait

LANGUAGES=$(plutil -extract CFBundleLocalizations json -o - "$APP/Contents/Info.plist")
[ "$LANGUAGES" = '["ru","en","es","pt-BR","pt-PT"]' ] || fail "Info.plist declares $LANGUAGES: only languages that znotes has"
for code in es pt-br pt-pt; do
  folder=$APP/Contents/Resources/Plugins/dev.znotes.lang.$code
  [ "$(cd "$folder" && find . -type f | sort | tr '\n' ' ')" = "./plugin.json ./strings.json " ] || fail "$folder must have two files"
  [ -z "$(find "$folder" -type f -perm +111)" ] || fail "$folder has an executable file"
done
# Why macOS asks for access to a folder: in every language, and it is the text macOS finds in the app.
for code in ru en es pt-BR pt-PT; do
  for key in NSDesktopFolderUsageDescription NSDocumentsFolderUsageDescription; do
    text=$(plutil -extract "$key" raw "$APP/Contents/Resources/$code.lproj/InfoPlist.strings") && [ -n "$text" ] ||
      fail "no $key in $code.lproj/InfoPlist.strings"
    english=$(plutil -extract "$key" raw "$APP/Contents/Info.plist") || fail "no $key in Info.plist"
    if [ "$code" = en ]; then [ "$text" = "$english" ] || fail "$key: Info.plist and en.lproj differ"
    else [ "$text" != "$english" ] || fail "$key is in English in $code.lproj"; fi
  done
done
codesign --verify --strict "$APP" || fail "the signature is broken after the runs"
echo "check-bundle-language: texts of macOS follow the language of znotes OK"
