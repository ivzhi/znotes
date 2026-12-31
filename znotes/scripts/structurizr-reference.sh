#!/bin/sh
# Rebuilds plugins/markdown/tests/structurizr/expected.txt: what the Structurizr of its authors makes of the examples there.
# The file is committed; run this only after a change of the examples or of the version. Needs a JDK, 17 or later (JAVA_HOME
# or PATH), and the network. The build and the tests need neither.
# Usage: scripts/structurizr-reference.sh
set -eu
cd "$(dirname "$0")/.."
TESTS=plugins/markdown/tests/structurizr
java=${JAVA_HOME:+$JAVA_HOME/bin/}java
javac=${JAVA_HOME:+$JAVA_HOME/bin/}javac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/jars" "$tmp/classes"
# Nothing that is not known is run.
while read -r sum path; do
  jar="$tmp/jars/${path##*/}"
  curl -fsSL "https://repo1.maven.org/maven2/$path" -o "$jar"
  echo "$sum  $jar" | shasum -a 256 -c - >/dev/null || { echo "structurizr-reference: checksum mismatch: $path" >&2; exit 1; }
done <<'JARS'
4c5035574797af60b93c1ba9005c2bfe53114dc287a475479bd98eb3e1331a62 com/structurizr/structurizr-core/5.0.3/structurizr-core-5.0.3.jar
9009fc28d326609e09f39cb06fee9d8f791a705572ed9205bd5831c6af79e951 com/structurizr/structurizr-client/5.0.3/structurizr-client-5.0.3.jar
ca0ce2342acee56c1d7fb96274568c02ef5ae100962d3489e02f75241c9d35c5 com/structurizr/structurizr-component/5.0.3/structurizr-component-5.0.3.jar
32075f8fb083ea37ef77b7bf44558948ffdd26fa7cea5009dc37e11d290aebad com/structurizr/structurizr-export/5.0.3/structurizr-export-5.0.3.jar
16d51b1bcb276edc7d4abd892a36838bab82b6c4df01058cb49f5bb74f0c99ad com/structurizr/structurizr-import/5.0.3/structurizr-import-5.0.3.jar
e87f155a780fd19892d23c37d9f0f4a6a3224b8aafd86abc50f8e8dc35e02dd8 com/structurizr/structurizr-dsl/5.0.3/structurizr-dsl-5.0.3.jar
6d7a744e4027649fbb50895df9497d109f98c766a637062fe8d2eabbb3140ba4 commons-logging/commons-logging/1.3.5/commons-logging-1.3.5.jar
2e1e5d0ccf60d078bac6e3b029076afa8433a6a6d93eefdb46bce50720b58b7d org/apache/httpcomponents/client5/httpclient5/5.5.1/httpclient5-5.5.1.jar
8fb4528d3e970aca440523a1bd698a389fa710ecfea4c5c6096698b86d1669ce org/apache/httpcomponents/core5/httpcore5/5.3.6/httpcore5-5.3.6.jar
959a2ffb2d591436f51f183c6a521fc89347912f711bf0cae008cdf045d95319 com/fasterxml/jackson/core/jackson-annotations/2.20/jackson-annotations-2.20.jar
bc0cf46075877201f8406ee7de2741ae7df6c066f5f0457bd80632a718c06e72 com/fasterxml/jackson/core/jackson-core/2.20.0/jackson-core-2.20.0.jar
a70e146a6bf2cba4f9cd367169787f50adcfbb57122bc2e9c8390cd0b397ac30 com/fasterxml/jackson/core/jackson-databind/2.20.0/jackson-databind-2.20.0.jar
d3ef575e3e4979678dc01bf1dcce51021493b4d11fb7f1be8ad982877c16a1c0 org/slf4j/slf4j-api/1.7.36/slf4j-api-1.7.36.jar
JARS
"$javac" -encoding UTF-8 -cp "$tmp/jars/*" -d "$tmp/classes" scripts/structurizr-reference/Dump.java
LC_ALL=C "$java" -Dfile.encoding=UTF-8 -Dstdout.encoding=UTF-8 -cp "$tmp/classes:$tmp/jars/*" Dump "$TESTS"/own/*.dsl "$TESTS"/upstream/*.dsl "$TESTS"/extend/*.dsl "$TESTS"/include/workspace.dsl > "$tmp/expected.txt"
mv "$tmp/expected.txt" "$TESTS/expected.txt"
echo "wrote $TESTS/expected.txt"
