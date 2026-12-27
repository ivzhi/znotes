#!/bin/sh
# Builds the plugin into dist/dev.znotes.markdown/ (plugin.json, the signed dylib and the program that decodes images). bundle.sh puts it into the app.
# A debug build of the app finds it with ZNOTES_BUILTIN_PLUGINS_DIR=<this folder>/dist.
set -eu
cd "$(dirname "$0")"
command -v cargo >/dev/null 2>&1 || {
    echo "markdown: cargo not found. The built-in Markdown plugin is written in Rust: install it from https://rustup.rs" >&2
    exit 1
}
# Panic messages contain paths of the sources: not those of this machine.
export RUSTFLAGS="--remap-path-prefix=$HOME=~ --remap-path-prefix=$(cd ../.. && pwd)=znotes"
cargo build --release --locked
out=dist/dev.znotes.markdown
lib=libznotes_markdown.dylib
image=znotes-markdown-image
rm -rf "$out"
mkdir -p "$out"
cp plugin.json "$out/"
for file in "$lib" "$image"; do
    cp "${CARGO_TARGET_DIR:-target}/release/$file" "$out/$file"
    codesign --force --options runtime --sign - "$out/$file" 2>/dev/null
done
echo "$PWD/$out"
