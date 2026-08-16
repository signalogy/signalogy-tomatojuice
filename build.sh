#!/bin/bash
# Builds TomatoJuice.app into ./build and ad-hoc signs it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
CONFIG="${1:-release}"

# The `swift` on PATH may be a standalone toolchain without the macOS SDK; always
# build with the one shipped inside Xcode.
unset TOOLCHAINS || true
SWIFT="$(xcrun -f swift)"

echo "==> Building ($CONFIG) with $SWIFT"
"$SWIFT" build -c "$CONFIG" --package-path "$ROOT"

BINARY="$("$SWIFT" build -c "$CONFIG" --package-path "$ROOT" --show-bin-path)/TomatoJuice"
APP="$ROOT/build/TomatoJuice.app"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/TomatoJuice"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

echo "==> Signing (ad-hoc)"
codesign --force --sign - --timestamp=none "$APP"

echo "==> Done: $APP"
