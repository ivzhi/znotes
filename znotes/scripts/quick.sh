#!/bin/sh
# Quick check of a branch: the debug build with all the tests, then only the tests that open no window.
# Shows errors of the compiler in a few minutes. Before a pull request: make check.
set -eu
cd "$(dirname "$0")/.."
. scripts/env.sh
swift --version
swift build --arch "$ARCH" --build-tests
# --skip, not --filter: a new test target gets here by itself.
swift test --arch "$ARCH" --skip-build --skip '^ZNotes(App|E2E)Tests\.'
