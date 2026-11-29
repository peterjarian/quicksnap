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
# SwiftPM's Swift Build backend links with the SDK version set to the deployment target (sdk 15.0),
# so macOS runs QuickSnap in macOS 15 compatibility mode: no Liquid Glass, and .glass buttons and
# Form menus draw blank. Stamp the SDK it was really built with.
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
MIN_VERSION="$(otool -l "$APP/Contents/MacOS/quicksnap" | awk '/LC_BUILD_VERSION/ { f = 1 } f && $1 == "minos" { print $2; exit }')"
vtool -set-build-version macos "$MIN_VERSION" "$SDK_VERSION" -replace \
  -output "$APP/Contents/MacOS/quicksnap" "$APP/Contents/MacOS/quicksnap"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# ACP registry snapshot + provider icons (refresh with scripts/update-acp-registry.sh).
cp Resources/acp-registry.json "$APP/Contents/Resources/"
cp -R Resources/ProviderIcons "$APP/Contents/Resources/ProviderIcons"

# App icon: compile the Icon Composer bundle (Liquid Glass on macOS 26+, .icns fallback for older).
xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" \
  --platform macosx --minimum-deployment-target 15.0 --app-icon AppIcon \
  --output-partial-info-plist /dev/null >/dev/null

# ffmpeg for AI edits (blur/redact/trim videos and more). Not in git: bundle one from
# $FFMPEG_PATH, or apps/macos/vendor/ffmpeg/ffmpeg (build it with scripts/build-ffmpeg.sh). Without
# it the app uses an ffmpeg on the user's PATH (e.g. Homebrew); AI edits don't work with neither.
FFMPEG="${FFMPEG_PATH:-}"
[ -z "$FFMPEG" ] && [ -x vendor/ffmpeg/ffmpeg ] && FFMPEG=vendor/ffmpeg/ffmpeg
if [ -n "$FFMPEG" ]; then
  [ -x "$FFMPEG" ] || { echo "error: FFMPEG_PATH=$FFMPEG isn't an executable" >&2; exit 1; }
  if otool -L "$FFMPEG" | tail -n +2 | grep -Eq '/(opt/homebrew|usr/local)/'; then
    echo "warning: $FFMPEG links Homebrew libraries, so it only works on Macs with them installed." >&2
    echo "         Bundle a static build for distribution." >&2
  fi
  cp "$FFMPEG" "$APP/Contents/Resources/ffmpeg"
  chmod 755 "$APP/Contents/Resources/ffmpeg"
  # ffmpeg's license must ship with it (LGPL, or GPL for builds with GPL parts like libx264).
  # Looks next to the binary and one level up (Homebrew keeps them in the keg root).
  FFDIR="$(cd "$(dirname "$(realpath "$FFMPEG")")" && pwd)"
  LICENSES=0
  for f in "$FFDIR"/LICENSE* "$FFDIR"/COPYING* "$FFDIR"/../LICENSE* "$FFDIR"/../COPYING*; do
    [ -f "$f" ] || continue
    cp "$f" "$APP/Contents/Resources/ffmpeg-$(basename "$f")"; LICENSES=1
  done
  [ "$LICENSES" = 1 ] || echo "warning: no LICENSE/COPYING found next to $FFMPEG; add ffmpeg's license to Resources before distributing." >&2
  cp ../../THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
  echo "Bundled ffmpeg from $FFMPEG ($("$FFMPEG" -hide_banner -version | head -1))"
else
  echo "note: no ffmpeg bundled (run scripts/build-ffmpeg.sh or set FFMPEG_PATH). AI edits will use ffmpeg"
  echo "      from the user's PATH if there is one, e.g. \`brew install ffmpeg\`."
fi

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
if [ -f "$APP/Contents/Resources/ffmpeg" ]; then
  # Nested executables are signed first, with the same identity. With a real identity, use the
  # hardened runtime (and a secure timestamp for Developer ID) so the app can be notarized.
  if [ -n "$IDENTITY" ]; then
    TIMESTAMP=()
    case "$IDENTITY" in *"Developer ID"*) TIMESTAMP=(--timestamp) ;; esac
    codesign --force --sign "$IDENTITY" --options runtime ${TIMESTAMP[@]+"${TIMESTAMP[@]}"} \
      "$APP/Contents/Resources/ffmpeg"
  else
    codesign --force --sign - "$APP/Contents/Resources/ffmpeg"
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
