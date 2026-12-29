#!/bin/sh
# Rebuilds plugins/markdown/emojis/src/emoji.txt: names of emoji as on GitHub, from the crate `emojis`.
# The file is committed; run this only to update it: the version must be the one Cargo would take for `comrak`.
# Usage: scripts/vendor-emoji.sh
set -eu
cd "$(dirname "$0")/.."
VERSION=0.9.1
# `cksum` of the crate in the index of crates.io.
SHA256=589871e639330783bc20ad89d32ac1b049e02c273d96c907ca27478c8bc674a2
OUT=plugins/markdown/emojis
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "https://static.crates.io/crates/emojis/emojis-$VERSION.crate" -o "$tmp/a.crate"
echo "$SHA256  $tmp/a.crate" | shasum -a 256 -c - >/dev/null || { echo "vendor-emoji: checksum mismatch" >&2; exit 1; }
tar xzf "$tmp/a.crate" -C "$tmp"
p="$tmp/emojis-$VERSION"
python3 -I - "$p/src/gen/mod.rs" "$p/src/gen/shortcode.rs" "$OUT/src/emoji.txt" <<'PY'
import re, sys

source, names, out = sys.argv[1:]
with open(source, encoding="utf-8") as f:
    rows = re.findall(r'^    Emoji \{ emoji: "([^"\\]+)".* shortcodes: (None|Some\(&\[(.*?)\]\)) \},$', f.read(), re.M)
found = [(name, emoji) for emoji, _, codes in rows for name in re.findall(r'"([^"]+)"', codes)]
# The crate has its own table of the names: nothing may be lost here.
with open(names, encoding="utf-8") as f:
    expected = re.findall(r'\("([^"]+)", ?(\d+)\)', f.read())
if not found or sorted(found) != sorted((name, rows[int(i)][0]) for name, i in expected):
    sys.exit("vendor-emoji: the crate looks different now")
with open(out, "w", encoding="utf-8") as f:
    # In the order of bytes: lib.rs looks for a name by halves.
    f.writelines(f"{name} {emoji}\n" for name, emoji in sorted(found, key=lambda pair: pair[0].encode()))
print(f"wrote {out} ({len(found)} names)")
PY
cp "$p/LICENSE-MIT" "$p/LICENSE-UNICODE" "$OUT/"
sed -i '' "s/^version = .*/version = \"$VERSION\"/" "$OUT/Cargo.toml"
