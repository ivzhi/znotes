#!/bin/sh
# Rust SDK: bindings up to date, format, lints, tests, the example plugin and a plugin generated from the template.
# Needs: cargo (stable), cargo-generate; bindgen-cli of the version pinned in gen-abi.sh (skipped with SKIP_GEN_ABI=1).
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)
if [ "${SKIP_GEN_ABI:-0}" != "1" ]; then scripts/gen-abi.sh --check; fi
cd sdk/rust
cargo --version
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
# The workspace build above turns `appkit` on (the example uses it): check the SDK alone, without and with it.
cargo clippy -p znotes-plugin --all-targets -- -D warnings
cargo clippy -p znotes-plugin --all-targets --features appkit -- -D warnings
if [ -n "$(cargo tree -p znotes-plugin -e normal --prefix none | tail -n +2)" ]; then
    echo "sdk.sh: znotes-plugin must have no dependencies without the appkit feature" >&2
    exit 1
fi
examples/uppercase/build.sh

# cargo generate --path znotes/sdk/rust/template --name hello → ./build.sh → dist/hello/
gen=$(mktemp -d)
trap 'rm -rf "$gen"' EXIT
(cd "$gen" && cargo generate --path "$root/sdk/rust/template" --name hello --silent --vcs none \
    --define plugin_id=com.example.hello --define sdk_path="$root/sdk/rust/znotes-plugin")
CARGO_TARGET_DIR="$root/sdk/rust/target/template" "$gen/hello/build.sh" >/dev/null
test -f "$gen/hello/dist/hello/plugin.json"
test -f "$gen/hello/dist/hello/libhello.dylib"
codesign --verify "$gen/hello/dist/hello/libhello.dylib"
echo "sdk.sh: template → dist/hello OK"
