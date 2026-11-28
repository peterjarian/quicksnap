#!/bin/bash
# Builds Quicksnap.app. Usage: scripts/build.sh [--install] [--run]
#   --install  copy to /Applications (a stable path keeps macOS permissions attached)
#   --run      launch it afterwards
set -euo pipefail
cd "$(dirname "$0")/.."

INSTALL=0; RUN=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
  esac
done

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Quicksnap"

APP=build/Quicksnap.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Quicksnap"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Sign with a stable identity if there is one, so Screen Recording / Input Monitoring
# grants survive rebuilds. Falls back to ad-hoc signing.
IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  if security find-identity -v -p codesigning | grep -q "Apple Development"; then
    IDENTITY="$(security find-identity -v -p codesigning | grep "Apple Development" | head -1 | sed -E 's/.*"(.*)"/\1/')"
  elif security find-identity -v -p codesigning | grep -q "Quicksnap Dev"; then
    IDENTITY="Quicksnap Dev"
  fi
fi
codesign --force --sign "${IDENTITY:--}" --identifier dev.quicksnap.app "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [ "$INSTALL" = 1 ]; then
  pkill -x Quicksnap 2>/dev/null || true
  rm -rf /Applications/Quicksnap.app
  cp -R "$APP" /Applications/Quicksnap.app
  APP=/Applications/Quicksnap.app
  echo "Installed to $APP"
fi

if [ "$RUN" = 1 ]; then
  pkill -x Quicksnap 2>/dev/null || true
  open "$APP"
fi
