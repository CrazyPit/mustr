#!/bin/bash
# Builds macos/build/mustr-<version>.dmg: drag mustr to Applications and open it.
# On its first start the app links the `mustr` command and the agents' skill.
#
# The app is signed ad hoc. On a Mac that downloaded the image, macOS blocks the
# first start until it is allowed in System Settings → Privacy & Security.
set -euo pipefail
cd "$(dirname "$0")"

STAGE="$PWD/build/dmg"
rm -rf "$STAGE"
mkdir -p "$STAGE"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/mustr.app" ./build.sh
ln -s /Applications "$STAGE/Applications"

VERSION="$(plutil -extract CFBundleShortVersionString raw "$STAGE/mustr.app/Contents/Info.plist")"
DMG="$PWD/build/mustr-$VERSION.dmg"
hdiutil create -quiet -ov -volname "mustr $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
hdiutil verify -quiet "$DMG"
echo "built $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '))"
