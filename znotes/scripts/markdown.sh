#!/bin/sh
# The built-in Markdown plugin: format, lints, tests, vendored files, licenses, release build into plugins/markdown/dist.
set -eu
cd "$(dirname "$0")/.."
(cd plugins/markdown && cargo fmt --check && cargo clippy --all-targets --locked -- -D warnings && cargo test --locked)
(cd plugins/markdown/assets && shasum -a 256 -c highlight.sha256)
scripts/licenses.py --check
plugins/markdown/build.sh
