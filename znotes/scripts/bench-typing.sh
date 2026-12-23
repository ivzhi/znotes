#!/bin/sh
# Typing latency in a large file: generates a ~50 MB source file, opens it in the release app and types
# keystrokes in the middle, at the end and into a 20-line block selection; then, in a second tab, in the middle of a
# 10 000-character line with the find bar open and 2 500 visible matches highlighted (regex editor PR, IVZH-30). For every keystroke it measures key → text view → window redrawn,
# plus how late a 4 ms main-thread heartbeat fires (stalls). Usage: scripts/bench-typing.sh [size_mb] (default 50).
set -eu
cd "$(dirname "$0")/.."
SIZE_MB="${1:-50}"
APP=build/znotes.app/Contents/MacOS/znotes
[ -x "$APP" ] || { echo "build the app first: make app" >&2; exit 1; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

perl -e '
  srand(1);
  my @w = qw(func let var return if else for while struct class import the of and to in is that with);
  my $limit = $ARGV[0] * 1024 * 1024; my $n = 0;
  while ($n < $limit) {
    my $l = "    " x int(rand(4));
    $l .= join(" ", map { $w[int(rand(@w))] } 1 .. (3 + int(rand(12))));
    $l .= " { x = 42; \"str\" } // note\n";
    print $l; $n += length($l);
  }' "$SIZE_MB" > "$TMP/big.swift"

perl -e 'print "first\nsecond\n", "ab " x 3333, "x\nthird\nfourth\n"' > "$TMP/longline.txt"

cat > "$TMP/script.json" <<JSON
[{"op":"mark","path":"$TMP/t0"},{"op":"open","path":"$TMP/big.swift"},{"op":"mark","path":"$TMP/t1"},
 {"op":"wait","ms":1500},
 {"op":"bench","count":200,"at":0.5,"intervalMs":30,"path":"$TMP/middle.json"},
 {"op":"bench","count":200,"at":1.0,"intervalMs":30,"path":"$TMP/end.json"},
 {"op":"block","range":[400000,8,400019,8]},
 {"op":"bench","count":100,"at":-1,"intervalMs":30,"path":"$TMP/block.json"},
 {"op":"open","path":"$TMP/longline.txt"},{"op":"find","path":"ab"},{"op":"wait","ms":500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"path":"$TMP/findline.json"},
 {"op":"quit"}]
JSON
ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_TEST_SCRIPT="$TMP/script.json" "$APP" >/dev/null 2>&1 &
PID=$!
i=0
while [ ! -f "$TMP/findline.json" ] && [ $i -lt 400 ]; do sleep 0.5; i=$((i + 1)); done
sleep 0.5
kill "$PID" 2>/dev/null || true
[ -f "$TMP/findline.json" ] || { echo "benchmark did not finish" >&2; exit 1; }

printf 'machine:   %s, macOS %s\n' "$(sysctl -n machdep.cpu.brand_string)" "$(sw_vers -productVersion)"
printf 'file:      %s MB\n' "$(du -m "$TMP/big.swift" | cut -f1)"
awk -v a="$(cat "$TMP/t0")" -v b="$(cat "$TMP/t1")" 'BEGIN { printf "open:      %.0f ms (read, decode, line index, editor)\n", (b - a) * 1000 }'
for f in middle end block findline; do
  printf '%-10s' "$f:"
  sed -nE 's/.*"((latency|heartbeat)[A-Za-z0-9]*)" : ([0-9.]+).*/\1=\3/p' "$TMP/$f.json" |
    awk -F= '{ printf "%s %.1f ms  ", $1, $2 } END { print "" }'
done
