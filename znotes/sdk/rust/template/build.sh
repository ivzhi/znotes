#!/bin/sh
# Builds the plugin and assembles an installable folder dist/<name>/ (plugin.json + the dylib).
set -eu
cd "$(dirname "$0")"
cargo build --release "$@"
name=$(sed -n 's/^name *= *"\(.*\)"/\1/p' Cargo.toml | head -1)
lib=$(sed -n 's/.*"library": *"\([^"]*\)".*/\1/p' plugin.json)
target=$(cargo metadata --format-version 1 --no-deps | sed -n 's/.*"target_directory":"\([^"]*\)".*/\1/p')
out="dist/$name"
rm -rf "$out"
mkdir -p "$out"
cp plugin.json "$out/"
cp "$target/release/$lib" "$out/$lib"
# arm64 code must be signed. The linker signs ad-hoc already; re-sign after any change of the file.
# With a Developer ID: codesign --force --options runtime --sign "Developer ID Application: …" "$out/$lib"
codesign --force --sign - "$out/$lib" 2>/dev/null
echo "$out"
