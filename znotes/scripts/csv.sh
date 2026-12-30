#!/bin/sh
# The CSV plugin: format, lints, tests, licenses, release build into plugins/csv/dist. The app does not contain it.
set -eu
cd "$(dirname "$0")/.."
# The release build shares nothing with the lints and the tests (another profile), so it runs next to them.
log=$(mktemp)
plugins/csv/build.sh >"$log" 2>&1 & build=$!
checks() {
  (cd plugins/csv && cargo fmt --check -p znotes-csv && cargo clippy --all-targets --locked -- -D warnings && cargo test --locked --no-fail-fast) &&
    scripts/licenses.py csv --check
}
failed=0
checks || failed=1
wait $build || failed=1
cat "$log"
rm -f "$log"
exit $failed
