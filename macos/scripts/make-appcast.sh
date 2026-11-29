#!/bin/bash
# Writes the Sparkle appcast for one release: the feed QuickSnap checks for updates
# (App/Updater.swift). Usage: scripts/make-appcast.sh [options] DOWNLOAD_URL
#
#   DOWNLOAD_URL       where the DMG will be downloaded from, e.g.
#                      https://github.com/peterjarian/quicksnap/releases/download/macos-v0.2.0/QuickSnap.dmg
#   --app PATH         the app inside the DMG, for its version (default: the Release build)
#   --dmg PATH         the DMG to sign (default build.noindex/QuickSnap.dmg); notarize and staple it
#                      first, because stapling changes the file
#   --notes URL        release notes page, shown behind Sparkle's "Version History" button
#   --out PATH         default build.noindex/appcast.xml
#
# The DMG is signed with Sparkle's EdDSA key: from $SPARKLE_ED_PRIVATE_KEY if set (CI), else the
# "quicksnap" account in your keychain (Sparkle's generate_keys --account quicksnap made it). Apps
# only install updates signed with the key matching SUPublicEDKey (SPARKLE_PUBLIC_KEY in the project).
#
# The appcast lists only this release: Sparkle needs nothing else to update from any earlier one.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build.noindex/Build/Products/Release/QuickSnap.app
DMG=build.noindex/QuickSnap.dmg
OUT=build.noindex/appcast.xml
NOTES=""; URL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP="${2:?}"; shift ;;
    --dmg) DMG="${2:?}"; shift ;;
    --notes) NOTES="${2:?}"; shift ;;
    --out) OUT="${2:?}"; shift ;;
    -*) echo "error: unknown option $1 (see the top of $0)" >&2; exit 1 ;;
    *) URL="$1" ;;
  esac
  shift
done
[ -n "$URL" ] || { echo "error: give the DMG's download URL (see the top of $0)" >&2; exit 1; }
[ -f "$DMG" ] || { echo "error: $DMG doesn't exist; run scripts/package-dmg.sh first" >&2; exit 1; }

# Sparkle's tools come with its Swift package, which xcodebuild resolves into build.noindex.
SIGN_UPDATE=build.noindex/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update
[ -x "$SIGN_UPDATE" ] || { echo "error: no $SIGN_UPDATE; run scripts/build.sh first" >&2; exit 1; }

plist() { /usr/libexec/PlistBuddy -c "Print $1" "$APP/Contents/Info.plist"; }
VERSION="$(plist CFBundleShortVersionString)"
BUILD="$(plist CFBundleVersion)"
MIN_OS="$(plist LSMinimumSystemVersion)"

# Prints: sparkle:edSignature="..." length="..."
if [ -n "${SPARKLE_ED_PRIVATE_KEY:-}" ]; then
  SIGNATURE="$(printf '%s' "$SPARKLE_ED_PRIVATE_KEY" | "$SIGN_UPDATE" --ed-key-file - "$DMG")"
else
  SIGNATURE="$("$SIGN_UPDATE" --account quicksnap "$DMG")"
fi
grep -q 'sparkle:edSignature=' <<< "$SIGNATURE" || { echo "error: sign_update didn't sign $DMG" >&2; exit 1; }

xml() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' <<< "$1"; }
NOTES_XML=""
[ -z "$NOTES" ] || NOTES_XML="
      <sparkle:fullReleaseNotesLink>$(xml "$NOTES")</sparkle:fullReleaseNotesLink>"

mkdir -p "$(dirname "$OUT")"
cat > "$OUT" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>QuickSnap</title>
    <item>
      <title>QuickSnap $VERSION</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>$NOTES_XML
      <enclosure url="$(xml "$URL")" type="application/octet-stream" $SIGNATURE />
    </item>
  </channel>
</rss>
XML
xmllint --noout "$OUT"
echo "Wrote $OUT (QuickSnap $VERSION, build $BUILD)"
