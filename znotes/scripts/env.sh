# Sourced by scripts: XCTest needs full Xcode; prefer it when the active developer dir is Command Line Tools.
if [ -z "${DEVELOPER_DIR:-}" ] && xcode-select -p 2>/dev/null | grep -q CommandLineTools; then
  for x in /Applications/Xcode.app /Applications/Xcode-*.app; do
    if [ -d "$x/Contents/Developer" ]; then export DEVELOPER_DIR="$x/Contents/Developer"; break; fi
  done
fi
# znotes is arm64-only. ZNOTES_ARCH=x86_64 is for CI on Intel runners, when GitHub gives no Apple Silicon one.
ARCH=${ZNOTES_ARCH:-arm64}
# Release builds of the app: only `main` is exported. Nothing links to the app, plugins get a table of functions, and the
# names of the others take 200 KB. Crash reports of macOS do not show those names with or without this.
# Here and not in Package.swift: a package with `unsafeFlags` cannot be used by its version, as authors of plugins do.
RELEASE_LINK="-Xlinker -exported_symbol -Xlinker _main"
