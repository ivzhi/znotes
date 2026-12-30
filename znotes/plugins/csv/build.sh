#!/bin/sh
# Builds the plugin into dist/dev.znotes.csv/ (plugin.json, the signed dylib, licenses). It is not a part of the app: install
# this folder in the plugin manager.
set -eu
cd "$(dirname "$0")"
command -v cargo >/dev/null 2>&1 || {
    echo "csv: cargo not found. The CSV plugin is written in Rust: install it from https://rustup.rs" >&2
    exit 1
}
# Panic messages contain paths of the sources: not those of this machine.
export RUSTFLAGS="--remap-path-prefix=$HOME=~ --remap-path-prefix=$(cd ../.. && pwd)=znotes"
cargo build --release --locked
out=dist/dev.znotes.csv
lib=libznotes_csv.dylib
rm -rf "$out"
mkdir -p "$out"
cp plugin.json THIRD_PARTY_LICENSES.txt "$out/"
cp "${CARGO_TARGET_DIR:-target}/release/$lib" "$out/$lib"
# The linker writes into a library the folder it was built in: a neutral name instead. The app loads it by its path, not by
# this name. Before the signature, which the change would break.
install_name_tool -id "@rpath/$lib" "$out/$lib"
codesign --force --options runtime --sign - "$out/$lib" 2>/dev/null
echo "$PWD/$out"
