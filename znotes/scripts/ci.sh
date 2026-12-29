#!/bin/sh
# CI entry point: Rust SDK, build, unit + end-to-end tests, app bundle.
set -eu
cd "$(dirname "$0")/.."
. scripts/env.sh
swift --version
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
# What killed runs of the tests left in the temporary folder.
python3 -B scripts/test_clean_test_temp.py --quiet
python3 -B scripts/clean_test_temp.py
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
logs=$(mktemp -d)
rust() { scripts/sdk.sh && scripts/markdown.sh && scripts/csv.sh; }
# shellcheck disable=SC2086 # several options
tests() { swift build $TEST_BUILD && swift build $TEST_BUILD --build-tests; }
# shellcheck disable=SC2086 # several options
release() { swift build -c release --arch "$ARCH" $RELEASE_LINK --product znotes --scratch-path "$RELEASE_BUILD"; }
rust >"$logs/rust" 2>&1 & rust_pid=$!
tests >"$logs/tests" 2>&1 & tests_pid=$!
release >"$logs/release" 2>&1 & release_pid=$!
failed=
wait $rust_pid || failed="$failed rust"
wait $tests_pid || failed="$failed tests"
wait $release_pid || failed="$failed release"
for name in rust tests release; do
  echo "=== build: $name"
  cat "$logs/$name"
done
rm -rf "$logs"
if [ -n "$failed" ]; then echo "ci.sh: build failed:$failed" >&2; exit 1; fi
# The tests run alone: some of them measure delays. A failed test gets one more try, alone; a failed build or a crash does not.
# The names of the repeated tests are the last lines of the output and go to the GitHub summary.
report=$(mktemp)
trap 'cat "$report"; rm -f "$report"' EXIT
# shellcheck disable=SC2086 # several options
ZNOTES_E2E_REQUIRED=1 ZNOTES_RUST_REQUIRED=1 python3 -B scripts/retry_tests.py "$report" swift test $TEST_BUILD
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
