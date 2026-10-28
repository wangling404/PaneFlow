#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
export CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/paneflow-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
swift test --disable-sandbox --build-system native
./scripts/build-app.sh
OUT="${${TMPDIR:-/tmp}%/}/paneflow-smoke-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
./dist/PaneFlow.app/Contents/MacOS/PaneFlow --smoke-test "$OUT"
print "Smoke evidence: $OUT"
