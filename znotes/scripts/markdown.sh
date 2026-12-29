#!/bin/sh
# The built-in Markdown plugin: format, lints, tests, vendored files, licenses, release build into plugins/markdown/dist.
set -eu
cd "$(dirname "$0")/.."
# The release build shares nothing with the lints and the tests (another profile), so it runs next to them.
log=$(mktemp)
plugins/markdown/build.sh >"$log" 2>&1 & build=$!
# With another version of `emojis` in comrak the [patch] of Cargo.toml silently stops working, and the app grows by 470 KB.
own_emoji() {
  awk '/^\[\[package\]\]/ { ours = 0 }
    $0 == "name = \"emojis\"" { ours = 1; found = 1 }
    ours && /^source = / { other = 1 }
    END { exit !(found && !other) }' plugins/markdown/Cargo.lock ||
    { echo "markdown.sh: Cargo.lock takes emojis from crates.io, not from plugins/markdown/emojis: run scripts/vendor-emoji.sh with the new version" >&2; return 1; }
}
checks() {
  own_emoji &&
  (cd plugins/markdown && cargo fmt --check -p znotes-markdown -p emojis && cargo clippy --workspace --all-targets --locked -- -D warnings && cargo test --workspace --locked --no-fail-fast) &&
    (cd plugins/markdown/assets && shasum -a 256 -c highlight.sha256 mermaid.sha256 plantuml.sha256) &&
    scripts/licenses.py --check
}
failed=0
checks || failed=1
wait $build || failed=1
cat "$log"
rm -f "$log"
exit $failed
