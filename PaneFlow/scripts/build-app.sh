#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
export CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/paneflow-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
if [[ ! -f scripts/AppIcon.icns || Design/RenderIcon.swift -nt scripts/AppIcon.icns ]]; then
  xcrun swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" Design/RenderIcon.swift "$PWD/Design"
  /usr/bin/iconutil --convert icns --output scripts/AppIcon.icns Design/AppIcon.iconset
fi
swift build --disable-sandbox --build-system native -c release --scratch-path .build
APP="$PWD/dist/PaneFlow.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/PaneFlow "$APP/Contents/MacOS/PaneFlow"
cp scripts/Info.plist "$APP/Contents/Info.plist"
if [[ -f scripts/AppIcon.icns ]]; then cp scripts/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi
touch "$APP/Contents" "$APP"
codesign --force --sign - "$APP"
touch "$APP"
print "Built: $APP"
