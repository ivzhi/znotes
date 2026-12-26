#!/bin/sh
# Typing latency in a large file: generates a ~50 MB source file, opens it in the release app and types
# keystrokes in the middle, at the end and into a 20-line block selection. Then, in other tabs:
#   comment    middle of a JS file of the same size with templates and comments: keys that open and close a comment
#   jsline     middle and end of a JS line of 10 000 characters, the longest one with syntax colors
#   json50k    middle and end of a JSON line of 50 000 characters; json50k-check: with pauses, so it is checked
#   json       middle of a JSON file of the same size, keys 600 ms apart: each one starts a check of the whole file
#   words      middle of the JS file and of the JSON line of 50 000 characters, typing words the list of completions
#              opens for (in the long line it does not open by itself)
#   tags       middle of an HTML file of the same size: tags that get their closing ones, words with snippets in the list
#   findline   middle of a line of 10 000 characters with 2 500 visible matches of the find bar; nomatch: with none.
#              Both also with line wrapping off (-nowrap).
# For every keystroke it measures key → text view → window redrawn, plus how late a 4 ms main-thread heartbeat fires
# (stalls). Usage: scripts/bench-typing.sh [size_mb] (default 50).
#
# At the end, and alone with scripts/bench-typing.sh --breaks [size_mb]: files with LF, CRLF, CR and mixed line breaks
# (scripts/bench-breaks.py).
#
# scripts/bench-typing.sh --one-line [size_mb] [txt|json|swift|emoji]   the whole file is one line. Median of 3 runs
# (RUNS=n): opening, typing at the start, in the middle and at the end, Tab at the end, a 20-line block that includes the
# long line, session restore (process start → tab ready), replacing the whole text as one edit. Peak memory is
# ledger_phys_footprint_peak of the process: one value for opening and typing, another for opening and replacing.
#
# scripts/bench-typing.sh --lists   200 times Enter at the start of a numbered list: 1 000 items, 9 790 items of 30 and
# of 100 characters, and as many lines where every tenth item has a nested one. With the 200 new items these lists stay
# within 10 000 lines, where every key counts the whole list. p95 and the growth of the peak memory (the undo
# history keeps the rest of the list for every key). Median of 3 runs (RUNS=n).
set -eu
cd "$(dirname "$0")/.."
ONE_LINE=0
LISTS=0
if [ "${1:-}" = "--lists" ]; then LISTS=1; shift; fi
if [ "${1:-}" = "--breaks" ]; then shift; exec python3 -B scripts/bench-breaks.py "$@"; fi
if [ "${1:-}" = "--one-line" ]; then ONE_LINE=1; shift; fi
SIZE_MB="${1:-50}"
KIND="${2:-txt}"
APP=build/znotes.app/Contents/MacOS/znotes
[ -x "$APP" ] || { echo "build the app first: make app" >&2; exit 1; }
# The app runs in the background here: after about 30 s App Nap would slow it down several times.
NO_NAP="-NSAppSleepDisabled YES"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [ "$LISTS" = 1 ]; then
  printf 'machine:   %s, macOS %s\n' "$(sysctl -n machdep.cpu.brand_string)" "$(sw_vers -productVersion)"
  for kind in "1000 30 0" "9790 30 0" "9790 100 0" "9790 30 10"; do
    set -- $kind
    perl -e 'my ($n, $length, $nested) = @ARGV;
      for (1 .. $n) { print "$_. ", "t" x $length, "\n"; print " " x (2 + length $_), "- nested\n" if $nested && $_ % $nested == 0 }' \
      "$1" "$2" "$3" > "$TMP/list.txt"
    head -n "$1" "$TMP/list.txt" > "$TMP/cut" && mv "$TMP/cut" "$TMP/list.txt"
    r=1
    while [ "$r" -le "${RUNS:-3}" ]; do
      rm -rf "$TMP/support"
      cat > "$TMP/script.json" <<JSON
[{"op":"open","path":"$TMP/list.txt"},{"op":"wait","ms":500},{"op":"memory","path":"$TMP/before$r"},
 {"op":"select","range":[3,0]},
 {"op":"bench","count":200,"at":-1,"intervalMs":10,"name":"insertNewline:","path":"$TMP/enter$r.json"},
 {"op":"memory","path":"$TMP/after$r"},{"op":"quit"}]
JSON
      ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_TEST_SCRIPT="$TMP/script.json" "$APP" $NO_NAP >/dev/null 2>&1 &
      PID=$!
      i=0
      while kill -0 "$PID" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.2; i=$((i + 1)); done
      kill "$PID" 2>/dev/null || true
      [ -f "$TMP/after$r" ] || { echo "benchmark did not finish" >&2; exit 1; }
      r=$((r + 1))
    done
    perl -e '
      sub get { open(my $h, "<", $_[0]) or die $_[0]; local $/; <$h> }
      sub median { my @s = sort { $a <=> $b } @_; $s[$#s / 2] }
      my ($dir, $runs, $n, $length, $nested) = @ARGV;
      my @p95 = map { get("$dir/enter$_.json") =~ /latencyP95Ms" : ([\d.]+)/; $1 } 1 .. $runs;
      my @memory = map { get("$dir/after$_") - get("$dir/before$_") } 1 .. $runs;
      printf "%6d lines, %3d characters%s  Enter p95 %5.1f ms (%s)   memory +%.0f MB\n", $n, $length, $nested ? ", nested" : "        ",
        median(@p95), join(" ", map { sprintf "%.1f", $_ } @p95), median(@memory)' "$TMP" "${RUNS:-3}" "$1" "$2" "$3"
  done
  exit 0
fi

if [ "$ONE_LINE" = 1 ]; then
  # Waits for the file $1 and then for the app to quit.
  run_app() {
    ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_TEST_SCRIPT="$TMP/script.json" "$APP" $NO_NAP >/dev/null 2>&1 &
    PID=$!
    i=0
    while kill -0 "$PID" 2>/dev/null && [ $i -lt 600 ]; do sleep 0.2; i=$((i + 1)); done
    kill "$PID" 2>/dev/null || true
    [ -f "$1" ] || { echo "benchmark did not finish" >&2; exit 1; }
  }
  EXT="$KIND"; [ "$KIND" != emoji ] || EXT=txt
  F="$TMP/line.$EXT"
  perl -e '
    srand(1);
    my ($size, $kind) = ($ARGV[0] * 1024 * 1024, $ARGV[1]); my $out = "";
    my @w = qw(func let var return if else for while struct class import the of and to in is that with);
    @w = ("слово", "漢字", "かな", "😀", "👨‍👩‍👧", "text") if $kind eq "emoji";
    while (length($out) < $size) {
      my ($a, $b, $n) = ($w[rand @w], $w[rand @w], int(rand(100000)));
      $out .= $kind eq "json" ? "{\"$a\":$n,\"$b\":[true,null,\"$a $b\"]}," : $kind eq "swift" ? "$a $b { x = $n; \"$a\" } " : "$a $b, ";
    }
    print $out' "$SIZE_MB" "$KIND" > "$F"
  { perl -e 'print "short line of the block selection\n" x 19'; cat "$F"; } > "$TMP/block.$EXT"
  tr 'a-z' 'A-Z' < "$F" > "$TMP/new"
  r=1
  while [ "$r" -le "${RUNS:-3}" ]; do
    O="$TMP/run$r"; mkdir "$O"; rm -rf "$TMP/support"
    cat > "$TMP/script.json" <<JSON
[{"op":"mark","path":"$O/t0"},{"op":"open","path":"$F"},{"op":"mark","path":"$O/t1"},{"op":"wait","ms":500},
 {"op":"bench","count":200,"at":0,"intervalMs":10,"path":"$O/start.json"},
 {"op":"bench","count":200,"at":0.5,"intervalMs":10,"path":"$O/middle.json"},
 {"op":"bench","count":200,"at":1.0,"intervalMs":10,"path":"$O/end.json"},
 {"op":"memory","path":"$O/peak"},
 {"op":"bench","count":50,"at":1.0,"intervalMs":10,"name":"insertTab:","path":"$O/tab.json"},
 {"op":"select","range":[100000,0]},{"op":"command","name":"moveRight:"},{"op":"wait","ms":1200},{"op":"quit"}]
JSON
    run_app "$O/tab.json"
    perl -MTime::HiRes=time -e 'printf "%.3f", time' > "$O/s0"
    printf '[{"op":"mark","path":"%s"},{"op":"quit"}]' "$O/s1" > "$TMP/script.json"
    run_app "$O/s1"
    rm -rf "$TMP/support"
    cat > "$TMP/script.json" <<JSON
[{"op":"open","path":"$TMP/block.$EXT"},{"op":"wait","ms":300},{"op":"block","range":[0,8,19,8]},
 {"op":"bench","count":50,"at":-1,"intervalMs":10,"path":"$O/block.json"},{"op":"quit"}]
JSON
    run_app "$O/block.json"
    rm -rf "$TMP/support"
    cat > "$TMP/script.json" <<JSON
[{"op":"open","path":"$F"},{"op":"wait","ms":300},{"op":"replace-all","path":"$TMP/new","name":"$O/replace"},
 {"op":"memory","path":"$O/peak2"},{"op":"quit"}]
JSON
    run_app "$O/peak2"
    r=$((r + 1))
  done
  printf 'machine:   %s, macOS %s\n' "$(sysctl -n machdep.cpu.brand_string)" "$(sw_vers -productVersion)"
  printf 'file:      one line, %s MB, %s; median of %s runs\n' "$SIZE_MB" "$KIND" "${RUNS:-3}"
  perl -e '
    sub get { my ($f) = @_; open(my $h, "<", $f) or die $f; local $/; my $t = <$h>; $t }
    sub median { my @s = sort { $a <=> $b } @_; $s[$#s / 2] }
    my @runs = @ARGV;
    sub show { my ($name, $unit, $f) = @_; my @v = map { $f->($_) } @runs;
      printf "%-22s %7.1f %s   (%s)\n", $name, median(@v), $unit, join(" ", map { sprintf "%.1f", $_ } @v) }
    my $p95 = sub { my ($n) = @_; sub { get("$_[0]/$n.json") =~ /latencyP95Ms" : ([\d.]+)/; $1 } };
    show("open", "ms", sub { (get("$_[0]/t1") - get("$_[0]/t0")) * 1000 });
    show("typing p95: $_", "ms", $p95->($_)) for qw(start middle end);
    show("Tab p95: end", "ms", $p95->("tab"));
    show("block p95: 20 lines", "ms", $p95->("block"));
    show("restore", "ms", sub { (get("$_[0]/s1") - get("$_[0]/s0")) * 1000 });
    show("replace all", "ms", sub { get("$_[0]/replace") });
    show("peak: open, typing", "MB", sub { get("$_[0]/peak") });
    show("peak: open, replace", "MB", sub { get("$_[0]/peak2") });
  ' "$TMP"/run*
  exit 0
fi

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
perl -e 'my $l = "const a = `t \${b + 1} if`; /* note */ return foo(\"x\", 12); "; print "// first\n", substr($l x 200, 0, 10000), "\n// last\n"' > "$TMP/jsline.js"
perl -e 'print substr("{\"key\": [1, true, \"text value\"]}, " x 1500, 0, 50000), "\n"' > "$TMP/json50k.json"
perl -e '
  my $l = "function f(a) {\n  /* a comment\n     on two lines */\n  const s = `template \${a + 1}\n    if`;\n  return s / 2; // tail\n}\n";
  print $l x ($ARGV[0] * 1024 * 1024 / length($l))' "$SIZE_MB" > "$TMP/big.js"
perl -e '
  my $l = "  {\"id\": 12345, \"name\": \"some text\", \"tags\": [true, null]},\n";
  print "[\n", $l x ($ARGV[0] * 1024 * 1024 / length($l)), "  0\n]\n"' "$SIZE_MB" > "$TMP/big.json"

perl -e '
  my $l = "<div class=\"row\">\n  <p>some text of a paragraph</p>\n</div>\n";
  print $l x ($ARGV[0] * 1024 * 1024 / length($l))' "$SIZE_MB" > "$TMP/big.html"

cat > "$TMP/script.json" <<JSON
[{"op":"mark","path":"$TMP/t0"},{"op":"open","path":"$TMP/big.swift"},{"op":"mark","path":"$TMP/t1"},
 {"op":"wait","ms":1500},
 {"op":"bench","count":200,"at":0.5,"intervalMs":30,"path":"$TMP/middle.json"},
 {"op":"bench","count":200,"at":1.0,"intervalMs":30,"path":"$TMP/end.json"},
 {"op":"block","range":[400000,8,400019,8]},
 {"op":"bench","count":100,"at":-1,"intervalMs":30,"path":"$TMP/block.json"},
 {"op":"open","path":"$TMP/big.js"},{"op":"wait","ms":1500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"text":"/* a */ ","path":"$TMP/comment.json"},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"text":" ret temp con fun ","path":"$TMP/words.json"},
 {"op":"open","path":"$TMP/jsline.js"},{"op":"wait","ms":500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"path":"$TMP/jsline-middle.json"},
 {"op":"bench","count":100,"at":0.99,"intervalMs":30,"path":"$TMP/jsline-end.json"},
 {"op":"open","path":"$TMP/json50k.json"},{"op":"wait","ms":500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"path":"$TMP/json50k-middle.json"},
 {"op":"bench","count":100,"at":1.0,"intervalMs":30,"path":"$TMP/json50k-end.json"},
 {"op":"bench","count":20,"at":0.5,"intervalMs":600,"path":"$TMP/json50k-check.json"},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"text":" tex val nam ","path":"$TMP/words-line.json"},
 {"op":"open","path":"$TMP/big.html"},{"op":"wait","ms":1500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"text":" <b> ul ta fo ","path":"$TMP/tags.json"},
 {"op":"open","path":"$TMP/big.json"},{"op":"wait","ms":2000},
 {"op":"bench","count":20,"at":0.5,"intervalMs":600,"path":"$TMP/json.json"},
 {"op":"open","path":"$TMP/longline.txt"},{"op":"find","path":"zz"},{"op":"wait","ms":500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"path":"$TMP/nomatch.json"},
 {"op":"find","path":"ab"},{"op":"wait","ms":500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"path":"$TMP/findline.json"},
 {"op":"quit"}]
JSON
# Runs the script and waits for the file $1.
run_script() {
  ZNOTES_SUPPORT_DIR="$TMP/support" ZNOTES_TEST_SCRIPT="$TMP/script.json" "$APP" $NO_NAP >/dev/null 2>&1 &
  PID=$!
  i=0
  while [ ! -f "$1" ] && [ $i -lt 400 ]; do sleep 0.5; i=$((i + 1)); done
  sleep 0.5
  kill "$PID" 2>/dev/null || true
  [ -f "$1" ] || { echo "benchmark did not finish" >&2; exit 1; }
}
run_script "$TMP/findline.json"
# Without the big files: turning wrapping off lays all of them out.
rm -rf "$TMP/support"
cat > "$TMP/script.json" <<JSON
[{"op":"action","name":"toggleWrapLines:"},
 {"op":"open","path":"$TMP/longline.txt"},{"op":"find","path":"zz"},{"op":"wait","ms":500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"path":"$TMP/nomatch-nowrap.json"},
 {"op":"find","path":"ab"},{"op":"wait","ms":500},
 {"op":"bench","count":100,"at":0.5,"intervalMs":30,"path":"$TMP/findline-nowrap.json"},
 {"op":"quit"}]
JSON
run_script "$TMP/findline-nowrap.json"

printf 'machine:   %s, macOS %s\n' "$(sysctl -n machdep.cpu.brand_string)" "$(sw_vers -productVersion)"
printf 'file:      %s MB\n' "$(du -m "$TMP/big.swift" | cut -f1)"
awk -v a="$(cat "$TMP/t0")" -v b="$(cat "$TMP/t1")" 'BEGIN { printf "open:      %.0f ms (read, decode, line index, editor)\n", (b - a) * 1000 }'
for f in middle end block comment words jsline-middle jsline-end json50k-middle json50k-end json50k-check words-line tags json nomatch findline nomatch-nowrap findline-nowrap; do
  printf '%-16s' "$f:"
  sed -nE 's/.*"((latency|heartbeat)[A-Za-z0-9]*)" : ([0-9.]+).*/\1=\3/p' "$TMP/$f.json" |
    awk -F= '{ printf "%s %.1f ms  ", $1, $2 } END { print "" }'
done
echo
python3 -B scripts/bench-breaks.py "$SIZE_MB"
