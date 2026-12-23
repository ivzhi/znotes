#!/bin/sh
# Rebuilds plugins/markdown/assets/highlight.min.js: the highlight.js core and the languages the preview colors.
# The file is committed; run this only to update it. Usage: scripts/vendor-highlight.sh
set -eu
cd "$(dirname "$0")/.."
VERSION=11.13.0
# `dist.integrity` of the npm package @highlightjs/cdn-assets.
SHA512=MLjGCvvXhQmBPuCFA0UWl7FGwL8mAsHASG6XJ2PdEq2ZGy/bVwEZRejnUIWzvfbtxUFR0ULNYU0jaw6pHjYJPg==
OUT=plugins/markdown/assets
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "https://registry.npmjs.org/@highlightjs/cdn-assets/-/cdn-assets-$VERSION.tgz" -o "$tmp/a.tgz"
[ "$(openssl dgst -sha512 -binary "$tmp/a.tgz" | openssl base64 -A)" = "$SHA512" ] || { echo "vendor-highlight: checksum mismatch" >&2; exit 1; }
tar xzf "$tmp/a.tgz" -C "$tmp"
p="$tmp/package"
{
    echo "const hljs = (() => {"
    sed 's/;export{\([a-zA-Z]*\) as default};*$/;return \1;/' "$p/es/core.min.js"
    echo "})();"
    for l in xml javascript typescript rust go python sql json; do cat "$p/languages/$l.min.js"; echo; done
} | sed -E '/\(c\)/s/ <[^<>@ ]+@[^<>@ ]+>//' > "$OUT/highlight.min.js" # no email addresses in the repository (leak check); the notice stays
if grep -q "export{" "$OUT/highlight.min.js"; then echo "vendor-highlight: the core module looks different now" >&2; exit 1; fi
cp "$p/LICENSE" "$OUT/highlight.LICENSE"
(cd "$OUT" && shasum -a 256 highlight.min.js > highlight.sha256)
echo "wrote $OUT/highlight.min.js ($(wc -c < "$OUT/highlight.min.js" | tr -d ' ') bytes)"
