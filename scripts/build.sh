#!/usr/bin/env bash
# Builds build/Dropby.app for this Mac with SwiftPM. For a zip to share, use scripts/package.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="build/Dropby.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Dropby" "$APP/Contents/MacOS/Dropby"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signature by default. Set SIGN_IDENTITY to a real certificate so macOS keeps
# Dropby's Keychain access between rebuilds instead of asking again.
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP" >/dev/null
echo "Built $APP"
