#!/usr/bin/env bash
# Builds Dropby.app for Apple silicon and zips it for sharing.
# Output: dist/Dropby-<version>.zip
set -euo pipefail
cd "$(dirname "$0")/.."

TRIPLE="arm64-apple-macosx26.0"
SCRATCH=".build/dist-arm64"
swift build -c release --triple "$TRIPLE" --scratch-path "$SCRATCH"
BIN="$(swift build -c release --triple "$TRIPLE" --scratch-path "$SCRATCH" --show-bin-path)/Dropby"

APP="dist/Dropby.app"
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Dropby"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# No extended attributes inside the bundle, so the zip carries no ._ files.
xattr -cr "$APP"
# Ad-hoc signature. Without a Developer ID, macOS asks the tester to allow it once.
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP" >/dev/null

VERSION="$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "dist/Dropby-$VERSION.zip"
echo "Packaged dist/Dropby-$VERSION.zip"
