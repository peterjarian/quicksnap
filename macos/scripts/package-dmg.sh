#!/bin/bash
# Wraps a built QuickSnap.app in a drag-to-Applications DMG, the way it's downloaded.
# Usage: scripts/package-dmg.sh [APP] [DMG]
#   APP  default build.noindex/Build/Products/Release/QuickSnap.app (scripts/build.sh makes it)
#   DMG  default build.noindex/QuickSnap.dmg
# The DMG is signed too when the app is Developer ID signed (release builds).
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${1:-build.noindex/Build/Products/Release/QuickSnap.app}"
DMG="${2:-build.noindex/QuickSnap.dmg}"
[ -d "$APP" ] || { echo "error: $APP doesn't exist; run scripts/build.sh first" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/QuickSnap.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
hdiutil create -volname QuickSnap -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null

AUTHORITY="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
case "$AUTHORITY" in
  "Developer ID Application"*)
    codesign --force --sign "$AUTHORITY" --timestamp "$DMG"
    echo "Packaged $DMG (signed: $AUTHORITY)" ;;
  *) echo "Packaged $DMG (unsigned: the app isn't Developer ID signed)" ;;
esac
