#!/bin/sh
# CI entry point: Rust SDK, build, unit + end-to-end tests, app bundle. Usage: scripts/ci.sh [--changed]
# --changed: only the tests and the steps that the changed files need (scripts/select_tests.py). Without it, everything.
# ZNOTES_TEST_SELECTION: the choice, if the workflow has already made it.
set -eu
case "$#:${1:-}" in
  0:) changed=0 ;;
  1:--changed) changed=1 ;;
  *) echo "usage: scripts/ci.sh [--changed]" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/.."
. scripts/env.sh
# CrashGuard E2E crash the app on purpose: no "quit unexpectedly" dialogs on the runner (crash reports are still written).
if [ -n "${CI:-}" ]; then defaults write com.apple.CrashReporter DialogType none; fi
# Texts of the interface: every one goes through L (docs/localization.md).
python3 -B scripts/test_l10n.py --quiet
python3 -B scripts/l10n.py check
# The znotes command: what it passes to open (a stub).
python3 -B scripts/test_command.py --quiet
# The second try of a failed test (a stub of swift).
python3 -B scripts/test_retry_tests.py --quiet
# The table of make bench-actions (a stub of the app).
python3 -B scripts/test_bench_actions.py --quiet
# Which tests a change needs; the map has no rows without files and no classes that are gone.
python3 -B scripts/test_select_tests.py --quiet
python3 -B scripts/select_tests.py --check-map
# The look of the window of the disk image.
python3 -B scripts/test_dmg_layout.py --quiet
# What killed runs of the tests left in the temporary folder.
python3 -B scripts/test_clean_test_temp.py --quiet
python3 -B scripts/clean_test_temp.py
# The queue of the runs on one Mac.
python3 -B scripts/test_run_queue.py --quiet
# What an app that does not quit is doing (check-bundle-*.sh).
python3 -B scripts/test_report_hang.py --quiet
# This script and make test: an interrupted build, the order of the queue and the build (stubs of the build).
python3 -B scripts/test_ci.py --quiet
temp=$(mktemp -d)
report="$temp/report"
: >"$report"
# Also after Ctrl+C and kill. What is still at work ends before this script does, because its end frees the queue.
finish() {
  trap '' INT TERM HUP
  python3 -B scripts/stop_tree.py $$ || true
  cat "$report"
  rm -rf "$temp"
}
trap finish EXIT
selection=${ZNOTES_TEST_SELECTION:-}
if [ -z "$selection" ]; then
  selection="$temp/selection.json"
  if [ $changed = 1 ]; then all=; else all=--full; fi
  python3 -B scripts/select_tests.py $all --out "$selection"
fi
# SELECTED and RUN_TESTS, RUN_SDK, RUN_MARKDOWN, RUN_CSV, RUN_BUNDLE: 0 or 1.
steps=$(python3 -B scripts/select_tests.py --steps "$selection")
eval "$steps"
if [ $changed = 0 ] && [ "$SELECTED" != full ]; then echo "ci.sh: the choice is not a full one: use --changed" >&2; exit 1; fi
if [ "$RUN_TESTS" = 0 ]; then echo "ci.sh: this change needs no build and no tests"; exit 0; fi
# From here to the end no other working copy on this Mac builds for its tests or runs them. Not in CI. Without: ZNOTES_NO_QUEUE=1
if [ $changed = 1 ]; then name="make check"; else name="make ci"; fi
python3 -B scripts/run_queue.py --owner $$ "$name"
swift --version
# Everything is built first, at the same time: Rust (the E2E tests install the example plugin), the tests, the release app.
# The release build has its own folder: SwiftPM allows one build at a time in a folder.
RELEASE_BUILD=.build/ci-release
# The build and the run of the tests need the same flags: with others `swift test` builds everything again.
TEST_BUILD="--arch $ARCH"
# ZNOTES_OPTIMIZED_TESTS=1 (CI on Intel): the tests and the app they start are optimized, `assert` still works. The tests run faster,
# but the build takes longer: on the Apple Silicon runner nothing is won. Their own folder: `make test` uses the other flags.
if [ "${ZNOTES_OPTIMIZED_TESTS:-0}" = 1 ]; then
  TEST_BUILD="$TEST_BUILD --scratch-path .build/ci-tests -Xswiftc -O -Xswiftc -assert-config -Xswiftc Debug -Xcc -O2"
fi
logs="$temp"
# The tests always need the example plugin, the Markdown and the CSV one; their own checks are needed only after a change there.
rust() {
  if [ "$RUN_SDK" = 1 ]; then scripts/sdk.sh; else sdk/rust/examples/uppercase/build.sh; fi &&
    if [ "$RUN_MARKDOWN" = 1 ]; then scripts/markdown.sh; else plugins/markdown/build.sh; fi &&
    if [ "$RUN_CSV" = 1 ]; then scripts/csv.sh; else plugins/csv/build.sh; fi
}
# shellcheck disable=SC2086 # several options
tests() { swift build $TEST_BUILD && swift build $TEST_BUILD --build-tests; }
# shellcheck disable=SC2086 # several options
release() { [ "$RUN_BUNDLE" = 0 ] || swift build -c release --arch "$ARCH" $RELEASE_LINK --product znotes --scratch-path "$RELEASE_BUILD"; }
# -m: every build has its own process group. Ctrl+C reaches only this script, and `finish` ends the builds with all their processes.
# Otherwise a compiler could lose its parent and work on unseen.
set -m
rust </dev/null >"$logs/rust" 2>&1 & rust_pid=$!
tests </dev/null >"$logs/tests" 2>&1 & tests_pid=$!
release </dev/null >"$logs/release" 2>&1 & release_pid=$!
set +m
failed=
wait $rust_pid || failed="$failed rust"
wait $tests_pid || failed="$failed tests"
wait $release_pid || failed="$failed release"
for name in rust tests release; do
  echo "=== build: $name"
  cat "$logs/$name"
done
if [ -n "$failed" ]; then echo "ci.sh: build failed:$failed" >&2; exit 1; fi
# The tests run alone: some of them measure delays. A failed test gets one more try, alone; a failed build or a crash does not.
# The names of the repeated tests are the last lines of the output and go to the GitHub summary.
# shellcheck disable=SC2086 # several options
ZNOTES_E2E_REQUIRED=1 ZNOTES_RUST_REQUIRED=1 python3 -B scripts/retry_tests.py --selection "$selection" "$report" swift test $TEST_BUILD
if [ "$RUN_BUNDLE" = 0 ]; then exit 0; fi
SCRATCH_PATH="$RELEASE_BUILD" scripts/bundle.sh release
plutil -lint build/znotes.app/Contents/Info.plist
test "$(plutil -extract CFBundleIconFile raw build/znotes.app/Contents/Info.plist)" = AppIcon
plutil -extract ZNotesBuildDate raw -expect string build/znotes.app/Contents/Info.plist
cmp Resources/AppIcon.icns build/znotes.app/Contents/Resources/AppIcon.icns
codesign --verify build/znotes.app
# Signed bundle (hardened runtime + disable-library-validation) loads the ad-hoc signed Rust example.
scripts/check-bundle-plugin.sh
# The built-in Markdown plugin in the same signed app: the web view works, a local image is shown.
scripts/check-bundle-markdown.sh
# The CSV plugin is not in the app, but the signed app can install it.
scripts/check-bundle-csv.sh
# Texts of macOS in the signed app follow the language chosen in znotes, not the one of macOS.
scripts/check-bundle-language.sh
# The files of a release, with their own checks: the disk image with the same app and the archives of the plugins.
scripts/dist.sh
