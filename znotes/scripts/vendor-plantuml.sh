#!/bin/sh
# Takes the engine of PlantUML diagrams from npm and C4-PlantUML from the library of PlantUML into plugins/markdown/assets.
# The files are committed; run this only to update them. Usage: scripts/vendor-plantuml.sh
# After an update: build.rs changes some places of the engine and stops if it does not find them, licenses of what is
# inside have to be read again, and tests/plantuml/webkit.txt is made anew.
set -eu
cd "$(dirname "$0")/.."
VERSION=1.2026.10
# `dist.integrity` of the npm package @plantuml/core.
SHA512=m67zsiUiJGAUfrk7xM2i3b9Y8HPefXder+v7STblGZgW96GUOnJTCBfJAX1d9ElDzV9d7zrEJO9S7/FHfkaGMg==
# A commit of plantuml/plantuml-stdlib with C4-PlantUML 2.14.0. The files of the C4 release itself put a note about their
# address on every diagram.
# The same commit and other names of its libraries are in plugins/markdown/src/includes.rs.
STDLIB=d815e97de48b953b04d9419da344b3e0a5abf2df
OUT=plugins/markdown/assets
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
get() { curl -fsSL "$1" -o "$2"; }
get "https://registry.npmjs.org/@plantuml/core/-/core-$VERSION.tgz" "$tmp/a.tgz"
[ "$(openssl dgst -sha512 -binary "$tmp/a.tgz" | openssl base64 -A)" = "$SHA512" ] || { echo "vendor-plantuml: checksum mismatch" >&2; exit 1; }
mkdir "$tmp/a"
tar xzf "$tmp/a.tgz" -C "$tmp/a"
p="$tmp/a/package"
# viz-global.js has Graphviz in it: its license asks for the source of any change, so it stays as it is.
for file in plantuml.js viz-global.js emoji.js openiconic.js; do cp "$p/$file" "$OUT/$file"; done
# One theme says that its license is GPL 3+. znotes has none of that.
grep -q 'PLANTUML_THEMES\["sunlust"\].*license: GPL' "$p/themes.js" || { echo "vendor-plantuml: look at the licenses of themes again" >&2; exit 1; }
grep -v '^g.PLANTUML_THEMES\["sunlust"\]=' "$p/themes.js" > "$OUT/themes.js"
! grep -q 'license: GPL' "$OUT/themes.js" || { echo "vendor-plantuml: one more theme with GPL" >&2; exit 1; }
mkdir -p "$OUT/c4"
for file in C4 C4_Component C4_Container C4_Context C4_Deployment C4_Dynamic C4_Sequence; do
    get "https://raw.githubusercontent.com/plantuml/plantuml-stdlib/$STDLIB/stdlib/C4/$file.puml" "$OUT/c4/$file.puml"
done
# Every part with its license. Versions are those named in viz-global.js and in its build file.
raw=https://raw.githubusercontent.com
part() { # <title> <address of the license>
    get "$2" "$tmp/text"
    printf '%s\n\n' "---- $1"
    tr -d '\r' < "$tmp/text"
    printf '\n\n'
}
{
    printf 'PlantUML (@plantuml/core %s) and what is in it: the sources are at https://github.com/plantuml/plantuml\n\n' "$VERSION"
    sed 's/^ \* \{0,1\}//; s/^ \*$//' "$p/LICENSE"
    printf '\n\n'
    part "C4-PlantUML 2.14.0, https://github.com/plantuml-stdlib/C4-PlantUML" "$raw/plantuml-stdlib/C4-PlantUML/v2.14.0/LICENSE"
    part "Viz.js 3.24.0, https://github.com/mdaines/viz-js" "$raw/mdaines/viz-js/release-viz-3.24.0/LICENSE"
    part "Graphviz 14.1.1, inside of Viz.js in object code form. The source code is available, unchanged, at https://gitlab.com/graphviz/graphviz/-/tree/14.1.1 under the Eclipse Public License" \
        "https://gitlab.com/graphviz/graphviz/-/raw/14.1.1/LICENSE"
    part "Expat 2.7.3, inside of Viz.js, https://github.com/libexpat/libexpat" "$raw/libexpat/libexpat/R_2_7_3/expat/COPYING"
    part "Themes of puml-themes, https://github.com/bschwarz/puml-themes" "$raw/bschwarz/puml-themes/master/LICENSE"
    part "Emoji are pictures of Twemoji, https://github.com/twitter/twemoji. Copyright 2020 Twitter, Inc and other contributors, licensed under CC-BY 4.0: https://creativecommons.org/licenses/by/4.0/. They are stored as text for PlantUML" \
        "$raw/twitter/twemoji/v14.0.2/LICENSE-GRAPHICS"
    part "The code of Twemoji" "$raw/twitter/twemoji/v14.0.2/LICENSE"
    part "Icons of Open Iconic, https://github.com/iconic/open-iconic" "$raw/iconic/open-iconic/master/ICON-LICENSE"
    part "Themes mars, toy and vibrant of future-architect, https://github.com/future-architect/puml-themes, and the class library of TeaVM, https://github.com/konsoletyper/teavm, Copyright Alexey Andreev" \
        "$raw/konsoletyper/teavm/master/LICENSE"
    printf '%s\n' "---- Themes reddress-*, https://github.com/Drakemor/RedDress-PlantUML, by Drakemor: MIT License, the text is above"
} > "$OUT/plantuml.LICENSE"
# The program reads the version from here (src/diagram_wire.rs), licenses.py too.
printf '%s' "$VERSION" > "$OUT/plantuml.version"
chmod 644 "$OUT"/plantuml.* "$OUT"/viz-global.js "$OUT"/themes.js "$OUT"/emoji.js "$OUT"/openiconic.js "$OUT"/c4/*
(cd "$OUT" && shasum -a 256 plantuml.js plantuml.version viz-global.js themes.js emoji.js openiconic.js c4/*.puml > plantuml.sha256)
echo "wrote $(du -ch "$OUT"/plantuml.js "$OUT"/viz-global.js "$OUT"/themes.js "$OUT"/emoji.js "$OUT"/openiconic.js "$OUT"/c4 | tail -1)"
