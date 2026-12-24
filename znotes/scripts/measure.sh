#!/bin/sh
# Launch time (process start → first window ready for typing) and memory footprint of build/znotes.app.
# Usage: scripts/measure.sh [runs]        (default 7). Uses an empty, temporary session directory.
#        scripts/measure.sh --with-plugin [runs]   the Rust example (make example-plugin) is installed and enabled;
#                  also reports the time until enabled plugins are loaded (pluginsReadyMs; they load after the window).
#        scripts/measure.sh --console [runs]   memory with one open console tab (median of the runs; not a gate).
#        scripts/measure.sh --markdown off|source [runs]   the built-in Markdown plugin is off, or on with three .md tabs in
#                  "Source". With BASELINE=<another znotes.app>, runs of both apps alternate and both medians are printed.
#        scripts/measure.sh --language CODE [runs]   the interface in this language next to the English one of the same app,
#                  or of BASELINE=<another znotes.app>; the runs alternate.
set -eu
cd "$(dirname "$0")/.."
CONSOLE=0
WITH_PLUGIN=0
if [ "${1:-}" = "--console" ]; then CONSOLE=1; shift; fi
MARKDOWN=
if [ "${1:-}" = "--markdown" ]; then MARKDOWN="$2"; shift 2; fi
LANGUAGE=
if [ "${1:-}" = "--language" ]; then LANGUAGE="$2"; shift 2; BASELINE="${BASELINE:-build/znotes.app}"; fi
if [ "${1:-}" = "--with-plugin" ]; then WITH_PLUGIN=1; shift; fi
RUNS="${1:-7}"
APP=build/znotes.app/Contents/MacOS/znotes
[ -x "$APP" ] || { echo "build the app first: make app" >&2; exit 1; }
TMP="$(mktemp -d)"
mkdir -p "$TMP/home"
trap 'rm -rf "$TMP"' EXIT

if [ "$CONSOLE" = 1 ]; then
  cat > "$TMP/script.json" <<'JSON'
[{"op": "console-toggle"},
 {"op": "console-send", "text": "echo __ZN_OK''_1__\n"},
 {"op": "console-wait-for", "text": "__ZN_OK_1__"},
 {"op": "wait", "ms": 1500},
 {"op": "dump", "path": "DUMP"},
 {"op": "quit"}]
JSON
  i=1
  while [ "$i" -le "$RUNS" ]; do
    rm -rf "$TMP/support"
    sed "s#DUMP#$TMP/d$i.json#" "$TMP/script.json" > "$TMP/s$i.json"
    HOME="$TMP/home" ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_TEST_SCRIPT="$TMP/s$i.json" "$APP" >/dev/null 2>&1 || true
    i=$((i + 1))
  done
  grep -h '"footprintMB"' "$TMP"/d*.json | sed -E 's/.*: ([0-9.]+).*/\1/' | sort -n | awk '
    { v[NR] = $1 }
    END { printf "memory with one console tab: median %.1f MB (min %.1f, max %.1f, runs %d)\n", v[int((NR + 1) / 2)], v[1], v[NR], NR }'
  exit 0
fi

if [ -n "$MARKDOWN$LANGUAGE" ]; then
  case "$MARKDOWN" in
    "") steps='{"op": "wait", "ms": 100}' ;;
    off) steps='{"op": "disablePlugin", "name": "dev.znotes.markdown"}' ;;
    source)
      steps=
      for n in 1 2 3; do
        printf '# File %s\n\nSome *text*.\n' "$n" > "$TMP/$n.md"
        steps="$steps{\"op\": \"open\", \"path\": \"$TMP/$n.md\"},"
      done
      steps="$steps{\"op\": \"wait\", \"ms\": 300}" ;;
    *) echo "usage: measure.sh --markdown off|source [runs]" >&2; exit 1 ;;
  esac
  echo "[$steps, {\"op\": \"quit\"}]" > "$TMP/seed.json"
  # One support directory for each app: the profile is not new at every launch.
  for name in znotes baseline; do
    app="$APP"
    if [ "$name" = baseline ]; then
      [ -n "${BASELINE:-}" ] || continue
      app="$BASELINE/Contents/MacOS/znotes"
    fi
    ZNOTES_SUPPORT_DIR="$TMP/$name" ZNOTES_TEST_SCRIPT="$TMP/seed.json" "$app" >/dev/null 2>&1
  done
  i=0 # the first round is not counted: macOS checks a new binary then
  while [ "$i" -le "$RUNS" ]; do
    for name in znotes baseline; do
      app="$APP"
      if [ "$name" = baseline ]; then
        [ -n "${BASELINE:-}" ] || continue
        app="$BASELINE/Contents/MacOS/znotes"
      fi
      # An unknown code, such as the empty one, counts as not set.
      language="$LANGUAGE"
      if [ -n "$LANGUAGE" ] && [ "$name" = baseline ]; then language=en; fi
      ZNOTES_LANG="$language" \
        ZNOTES_SUPPORT_DIR="$TMP/$name" ZNOTES_LAUNCH_METRICS="$TMP/m.json" ZNOTES_EXIT_AFTER_METRICS=1 "$app" >/dev/null 2>&1
      if [ "$i" -gt 0 ]; then cat "$TMP/m.json" >> "$TMP/$name.txt"; fi
    done
    i=$((i + 1))
  done
  echo "${MARKDOWN:+Markdown plugin: $MARKDOWN}${LANGUAGE:+language: $LANGUAGE, baseline: en}; $(sysctl -n machdep.cpu.brand_string), macOS $(sw_vers -productVersion), runs: $RUNS"
  for name in znotes baseline; do
    [ -f "$TMP/$name.txt" ] || continue
    for key in launchMs footprintMB; do
      sed -E "s/.*\"$key\": ([0-9.]+).*/\1/" "$TMP/$name.txt" | sort -n |
        awk -v n="$name" -v k="$key" '{ v[NR] = $1 } END { printf "%-9s %-12s median %.1f (min %.1f, max %.1f)\n", n, k, v[int((NR + 1) / 2)], v[1], v[NR] }'
    done
  done
  exit 0
fi

if [ "$WITH_PLUGIN" = 1 ]; then
  PLUGIN="$(pwd)/sdk/rust/examples/uppercase/dist/uppercase"
  [ -f "$PLUGIN/plugin.json" ] || { echo "build the example first: make example-plugin" >&2; exit 1; }
  # Install once through the app itself. Runs reuse that support directory (only the session is cleared): a fresh
  # copy of the dylib per run would add macOS's one-time check of a new binary, which a real launch does not pay.
  printf '[{"op": "installPlugin", "path": "%s"}, {"op": "quit"}]' "$PLUGIN" > "$TMP/install.json"
  ZNOTES_SUPPORT_DIR="$TMP/seed" ZNOTES_TEST_SCRIPT="$TMP/install.json" "$APP" >/dev/null 2>&1
  grep -q '"enabled" *: *true' "$TMP/seed/plugins/state.json" || { echo "plugin install failed" >&2; exit 1; }
fi

i=1
while [ "$i" -le "$RUNS" ]; do
  if [ "$WITH_PLUGIN" = 1 ]; then
    rm -rf "$TMP/seed/session"
    SUPPORT="$TMP/seed"
  else
    rm -rf "$TMP/support"
    SUPPORT="$TMP/support"
  fi
  ZNOTES_SUPPORT_DIR="$SUPPORT" ZNOTES_LAUNCH_METRICS="$TMP/m$i.json" ZNOTES_EXIT_AFTER_METRICS=1 "$APP" >/dev/null 2>&1
  i=$((i + 1))
done

# First run is reported separately: right after a build it includes macOS's one-time check of the new binary.
cat "$TMP"/m*.json | sed -E 's/.*"launchMs": ([0-9.]+), "footprintMB": ([0-9.]+)(, "pluginsReadyMs": ([0-9.]+))?.*/\1 \2 \4/' > "$TMP/all"
first=$(head -1 "$TMP/all")
sort -n "$TMP/all" | awk -v plugins="$WITH_PLUGIN" -v first="$first" -v cpu="$(sysctl -n machdep.cpu.brand_string)" -v os="$(sw_vers -productVersion)" '
  { t[NR] = $1; m[NR] = $2; p[NR] = $3 }
  END {
    split(first, f, " ")
    printf "machine:            %s, macOS %s\n", cpu, os
    printf "runs:               %d\n", NR
    printf "first run:          %.0f ms, %.1f MB\n", f[1], f[2]
    printf "launch median:      %.0f ms (min %.0f, max %.0f)\n", t[int((NR + 1) / 2)], t[1], t[NR]
    max = 0; n = 0; for (i = 1; i <= NR; i++) { if (m[i] > max) max = m[i]; s[++n] = m[i] }
    for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (s[j] < s[i]) { x = s[i]; s[i] = s[j]; s[j] = x }
    printf "memory (footprint): %.1f MB median, %.1f MB max\n", s[int((n + 1) / 2)], max
    if (plugins) {
      n = 0; for (i = 1; i <= NR; i++) if (p[i] != "") { n++; pr[n] = p[i] }
      asort_n = n; for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (pr[j] < pr[i]) { x = pr[i]; pr[i] = pr[j]; pr[j] = x }
      if (n > 0) printf "plugins ready:      %.0f ms median (max %.0f)\n", pr[int((n + 1) / 2)], pr[n]
    }
  }'
du -sh build/znotes.app | awk '{ printf "app size:           %s\n", $1 }'
