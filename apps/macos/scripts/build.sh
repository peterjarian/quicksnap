#!/bin/bash
# Builds QuickSnap.app. Usage: scripts/build.sh [--install] [--run]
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
BIN="$(swift build -c release --show-bin-path)/quicksnap"

APP=build.noindex/QuickSnap.app  # .noindex keeps Spotlight/Launchpad from listing a second QuickSnap
ln -sfn build.noindex build  # old path still works
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/quicksnap"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# ACP registry snapshot + provider icons (refresh with scripts/update-acp-registry.sh).
cp Resources/acp-registry.json "$APP/Contents/Resources/"
cp -R Resources/ProviderIcons "$APP/Contents/Resources/ProviderIcons"

# App icon: compile the Icon Composer bundle (Liquid Glass on macOS 26+, .icns fallback for older).
xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" \
  --platform macosx --minimum-deployment-target 15.0 --app-icon AppIcon \
  --output-partial-info-plist /dev/null >/dev/null

# Sign with a stable identity if there is one, so Screen Recording / Input Monitoring
# grants survive rebuilds. Falls back to ad-hoc signing.
IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  if security find-identity -v -p codesigning | grep -q "Apple Development"; then
    IDENTITY="$(security find-identity -v -p codesigning | grep "Apple Development" | head -1 | sed -E 's/.*"(.*)"/\1/')"
  elif security find-identity -v -p codesigning | grep -q "QuickSnap Dev"; then
    IDENTITY="QuickSnap Dev"
  fi
fi
codesign --force --sign "${IDENTITY:--}" --identifier dev.quicksnap.app "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [ "$INSTALL" = 1 ]; then
  for p in quicksnap QuickSnap Quicksnap; do pkill -x "$p" 2>/dev/null || true; done
  rm -rf /Applications/QuickSnap.app
  cp -R "$APP" /Applications/QuickSnap.app
  APP=/Applications/QuickSnap.app
  echo "Installed to $APP"
fi

if [ "$RUN" = 1 ]; then
  for p in quicksnap QuickSnap Quicksnap; do pkill -x "$p" 2>/dev/null || true; done
  open "$APP"
fi
