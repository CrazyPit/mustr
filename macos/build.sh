#!/bin/bash
# Builds macos/build/mustr.app. Needs the Command Line Tools and rustup; no Xcode.
#   ./build.sh            release build
#   ./build.sh debug      adds the scripted test driver (see Sources/TestDriver.swift)
# APP=<path> puts the bundle there instead. To install, see install.sh and dmg.sh.
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-release}"

# A Homebrew rustc on PATH may be older than this crate needs.
if command -v rustup >/dev/null; then
  PATH="$(dirname "$(rustup which --toolchain stable cargo)"):$PATH"
fi

scripts/fetch-ghostty.sh
MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --release --manifest-path ../Cargo.toml -p mustr -p mustr-ffi
TARGET="$(cargo metadata --manifest-path ../Cargo.toml --format-version 1 --no-deps |
  sed -E 's/.*"target_directory":"([^"]+)".*/\1/')/release"

NAME=mustr.app
[[ "$MODE" == debug ]] && NAME=mustr-debug.app
APP="${APP:-$PWD/build/$NAME}"
if pgrep -af "^$APP/Contents/MacOS/" >/dev/null; then
  echo "$APP is running. Quit it first: its agents use the files inside." >&2
  exit 1
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"

FLAGS=(-O -whole-module-optimization)
[[ "$MODE" == debug ]] && FLAGS+=(-D DEBUG)
swiftc "${FLAGS[@]}" -swift-version 5 -target arm64-apple-macos14.0 -module-name MustrApp \
  -I vendor/ghostty/include -I ../ffi/include Sources/*.swift \
  -Xlinker vendor/ghostty/libghostty.a -Xlinker "$TARGET/libmustr_ffi.a" -lc++ \
  -framework AppKit -framework Metal -framework QuartzCore -framework CoreText -framework Carbon \
  -framework IOSurface -framework CoreVideo -framework IOKit -framework UniformTypeIdentifiers \
  -framework UserNotifications \
  -Xlinker -dead_strip -o "$APP/Contents/MacOS/mustr-app"

cp "$TARGET/mustr" "$APP/Contents/Helpers/mustr"
cp Resources/Info.plist "$APP/Contents/"
cp -R Resources/launch.sh Resources/AppIcon.icns Resources/skills "$APP/Contents/Resources/"
VERSION="$(sed -nE 's/^version = "(.*)"/\1/p' ../Cargo.toml | head -1)"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$(git rev-list --count HEAD 2>/dev/null || echo 1)" "$APP/Contents/Info.plist"
[[ "$MODE" == debug ]] && plutil -replace CFBundleIdentifier -string dev.mustr.app.debug "$APP/Contents/Info.plist"
[[ "$MODE" == release ]] && strip -x "$APP/Contents/MacOS/mustr-app"
codesign --force --sign - "$APP/Contents/Helpers/mustr"
codesign --force --sign - "$APP"
echo "built $APP ($(du -sh "$APP" | cut -f1))"
