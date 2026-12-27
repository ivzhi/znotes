#!/bin/sh
# The built-in Markdown plugin: format, lints, tests, vendored files, licenses, release build into plugins/markdown/dist.
set -eu
cd "$(dirname "$0")/.."
# The release build shares nothing with the lints and the tests (another profile), so it runs next to them.
log=$(mktemp)
plugins/markdown/build.sh >"$log" 2>&1 & build=$!
checks() {
  (cd plugins/markdown && cargo fmt --check && cargo clippy --all-targets --locked -- -D warnings && cargo test --locked --no-fail-fast) &&
    (cd plugins/markdown/assets && shasum -a 256 -c highlight.sha256 mermaid.sha256 plantuml.sha256) &&
    scripts/licenses.py --check
}
failed=0
checks || failed=1
wait $build || failed=1
cat "$log"
rm -f "$log"
exit $failed
