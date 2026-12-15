#!/bin/bash
# Downloads the pinned prebuilt libghostty (arm64 macOS slice only) into
# macos/vendor/ghostty and verifies its checksum.
#
# The build is the one cmux v0.65.2.2 ships with. libghostty's embedding API is
# internal to Ghostty and unstable: bump SHA and SUM together, then recheck
# Sources/Ghostty*.swift against the new ghostty.h.
set -euo pipefail

SHA=cb1ef7091cdef0b581ee2cbd83742b653253523e
SUM=413515af9e3739068f91bae98bc33fa1d89d4ea20b35d0fa96b317379bb17ae2
URL="https://github.com/manaflow-ai/ghostty/releases/download/xcframework-$SHA-crashsubdir-cmux-crash-sentry-off-noi18n-v2/GhosttyKit.xcframework.tar.gz"

DEST="$(cd "$(dirname "$0")/.." && pwd)/vendor/ghostty"
[[ "$(cat "$DEST/.sha" 2>/dev/null || true)" == "$SHA" ]] && exit 0

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "fetching libghostty ${SHA:0:12}…"
curl -fL --retry 3 -sS -o "$TMP/kit.tar.gz" "$URL"
echo "$SUM  $TMP/kit.tar.gz" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch" >&2; exit 1; }

SLICE="$(tar -tzf "$TMP/kit.tar.gz" | grep -oE '[^/]+/macos-[^/]+/' | head -1)"
[[ -n "$SLICE" ]] || { echo "no macOS slice in archive" >&2; exit 1; }
tar -xzf "$TMP/kit.tar.gz" -C "$TMP" "$SLICE"
LIB="$(find "$TMP/$SLICE" -name '*.a' | head -1)"

rm -rf "$DEST"
mkdir -p "$DEST/include"
if lipo -info "$LIB" | grep -q 'Non-fat'; then
  cp "$LIB" "$DEST/libghostty.a"
else
  lipo "$LIB" -thin arm64 -output "$DEST/libghostty.a"
fi
cp -R "$(find "$TMP/$SLICE" -type d -name Headers | head -1)/" "$DEST/include/"
echo "$SHA" > "$DEST/.sha"
