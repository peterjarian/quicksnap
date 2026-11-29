#!/bin/bash
# Notarizes a Developer ID signed DMG with Apple and staples the ticket to it.
# Usage: scripts/notarize.sh DMG
#
# Uses an App Store Connect API key (Users and Access > Integrations > Team Keys, "Developer" role):
#   APPLE_API_KEY_PATH  path to the AuthKey_XXXXXXXXXX.p8 file
#   APPLE_API_KEY_ID    its key ID
#   APPLE_API_ISSUER    the issuer ID shown above the keys list
set -euo pipefail

DMG="${1:?usage: scripts/notarize.sh DMG}"
: "${APPLE_API_KEY_PATH:?set APPLE_API_KEY_PATH}" "${APPLE_API_KEY_ID:?set APPLE_API_KEY_ID}" "${APPLE_API_ISSUER:?set APPLE_API_ISSUER}"

echo "Submitting $DMG for notarization (usually a few minutes)"
RESULT="$(xcrun notarytool submit "$DMG" --wait --timeout 30m --output-format json \
  --key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")"
echo "$RESULT"
STATUS="$(/usr/bin/plutil -extract status raw -o - - <<< "$RESULT")"
if [ "$STATUS" != Accepted ]; then
  ID="$(/usr/bin/plutil -extract id raw -o - - <<< "$RESULT")"
  echo "error: notarization finished as $STATUS. Apple's log:" >&2
  xcrun notarytool log "$ID" --key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER" >&2 || true
  exit 1
fi

xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
echo "Notarized $DMG"
