# Sourced by scripts: XCTest needs full Xcode; prefer it when the active developer dir is Command Line Tools.
if [ -z "${DEVELOPER_DIR:-}" ] && xcode-select -p 2>/dev/null | grep -q CommandLineTools; then
  for x in /Applications/Xcode.app /Applications/Xcode-*.app; do
    if [ -d "$x/Contents/Developer" ]; then export DEVELOPER_DIR="$x/Contents/Developer"; break; fi
  done
fi
