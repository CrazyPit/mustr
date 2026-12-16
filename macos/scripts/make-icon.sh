#!/bin/bash
# Builds Resources/AppIcon.icns from Resources/*.svg. Run it after changing them.
# Needs rsvg-convert (brew install librsvg).
set -euo pipefail
cd "$(dirname "$0")/.."

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
SET="$TMP/AppIcon.iconset"
mkdir "$SET"
for points in 16 32 128 256 512; do
  for scale in 1 2; do
    px=$((points * scale))
    svg=Resources/AppIcon.svg
    [[ -f Resources/AppIcon-$px.svg ]] && svg=Resources/AppIcon-$px.svg
    suffix=
    [[ $scale == 2 ]] && suffix=@2x
    rsvg-convert -w $px -h $px "$svg" -o "$SET/icon_${points}x$points$suffix.png"
  done
done
iconutil -c icns "$SET" -o "$TMP/AppIcon.icns"
mv "$TMP/AppIcon.icns" Resources/AppIcon.icns
