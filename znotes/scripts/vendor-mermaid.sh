#!/bin/sh
# Takes plugins/markdown/assets/mermaid.min.js, the engine of Mermaid diagrams, from npm, as it is.
# The file is committed; run this only to update it. Usage: scripts/vendor-mermaid.sh
set -eu
cd "$(dirname "$0")/.."
VERSION=13.0.0
# `dist.integrity` of the npm package mermaid.
SHA512=0Uk8PJOpT+swi1Pl+tuja0rpeBFNpC8KXNQwFqyBvggxR3ywmM6fA4JJDSJCTjFvPHSjlly7dsuedjHZR4GGIQ==
OUT=plugins/markdown/assets
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "https://registry.npmjs.org/mermaid/-/mermaid-$VERSION.tgz" -o "$tmp/a.tgz"
[ "$(openssl dgst -sha512 -binary "$tmp/a.tgz" | openssl base64 -A)" = "$SHA512" ] || { echo "vendor-mermaid: checksum mismatch" >&2; exit 1; }
mkdir "$tmp/a"
tar xzf "$tmp/a.tgz" -C "$tmp/a"
p="$tmp/a/package"
cp "$p/dist/mermaid.min.js" "$OUT/mermaid.min.js"
{ cat "$p/LICENSE"; printf '\n\n'; cat "$p/THIRD_PARTY_NOTICES"; } > "$OUT/mermaid.LICENSE"
# The program reads the version from here (src/diagram_wire.rs), licenses.py too.
printf '%s' "$VERSION" > "$OUT/mermaid.version"
chmod 644 "$OUT"/mermaid.*
(cd "$OUT" && shasum -a 256 mermaid.min.js mermaid.version > mermaid.sha256)
echo "wrote $OUT/mermaid.min.js ($(wc -c < "$OUT/mermaid.min.js" | tr -d ' ') bytes)"
