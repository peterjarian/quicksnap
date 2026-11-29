#!/bin/bash
# Builds QuickSnap.app from quicksnap.xcodeproj with xcodebuild. Usage: scripts/build.sh [options]
#
#   --dev                Debug configuration: "QuickSnap Dev" (dev.quicksnap.app.dev), which lives
#                        next to a release install instead of replacing it (`pnpm mac:dev`).
#                        Without it: Release, "QuickSnap" (dev.quicksnap.app), universal.
#   --install            copy to a stable path, which keeps macOS permissions attached:
#                        /Applications/QuickSnap.app, or ~/Applications/QuickSnap Dev.app with --dev
#   --run                launch it afterwards
#   --version X.Y.Z      set CFBundleShortVersionString (default: MARKETING_VERSION in the project)
#   --build-number N     set CFBundleVersion (default: CURRENT_PROJECT_VERSION in the project)
#   --require-ffmpeg     fail instead of building without a bundled ffmpeg (releases)
#
# The app lands in build.noindex/Build/Products/<Release|Debug>/. Xcode assembles and signs the
# bundle; scripts/bundle-ffmpeg.sh (a build phase) adds ffmpeg from $FFMPEG_PATH or vendor/ffmpeg.
#
# Signing: $SIGN_IDENTITY if set, else the first of "Developer ID Application" (not with --dev),
# "Apple Development" and "QuickSnap Dev" (scripts/setup-dev-signing.sh makes that one) in your
# keychain, else ad hoc. Ad hoc builds lose Screen Recording and Input Monitoring on every rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."

DEV=0; INSTALL=0; RUN=0; REQUIRE_FFMPEG=NO; VERSION=""; BUILD_NUMBER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dev) DEV=1 ;;
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
    --require-ffmpeg) REQUIRE_FFMPEG=YES ;;
    --version) VERSION="${2:?--version needs a value}"; shift ;;
    --build-number) BUILD_NUMBER="${2:?--build-number needs a value}"; shift ;;
    *) echo "error: unknown option $1 (see the top of $0)" >&2; exit 1 ;;
  esac
  shift
done

# The names and bundle IDs are the project's (PRODUCT_NAME, PRODUCT_BUNDLE_IDENTIFIER per configuration).
if [ "$DEV" = 1 ]; then
  CONFIG=Debug; NAME="QuickSnap Dev"
  INSTALL_PATH="$HOME/Applications/QuickSnap Dev.app"
else
  CONFIG=Release; NAME=QuickSnap
  INSTALL_PATH=/Applications/QuickSnap.app
fi

# --- Signing identity -----------------------------------------------------------------------------
# A stable identity keeps Screen Recording / Input Monitoring grants across rebuilds: macOS ties
# them to the signing certificate, and an ad hoc signature changes with every build.
# Identities are matched by name without -v, so an untrusted self-signed "QuickSnap Dev" counts.
find_identity() {
  { security find-identity -p codesigning || true; } | { grep -F "\"$1" || true; } | head -1 | sed -E 's/.*"(.*)".*/\1/'
}
IDENTITY="${SIGN_IDENTITY:-}"
if [ "$IDENTITY" = - ]; then
  IDENTITY=""   # asked for ad hoc
elif [ -z "$IDENTITY" ]; then
  CANDIDATES=("Apple Development" "QuickSnap Dev")
  [ "$DEV" = 0 ] && CANDIDATES=("Developer ID Application" "${CANDIDATES[@]}")
  for c in "${CANDIDATES[@]}"; do
    IDENTITY="$(find_identity "$c")"
    [ -n "$IDENTITY" ] && break
  done
fi

# --- Build ----------------------------------------------------------------------------------------
# build.noindex is the derived data folder: .noindex keeps Spotlight/Launchpad from listing a
# second QuickSnap. Build settings given here override the project's.
SETTINGS=(CODE_SIGN_IDENTITY="${IDENTITY:--}" REQUIRE_FFMPEG="$REQUIRE_FFMPEG")
# Notarization requires a secure timestamp (Xcode leaves it out of plain builds) next to the
# hardened runtime, which the Release configuration always turns on.
case "$IDENTITY" in "Developer ID Application"*) SETTINGS+=(OTHER_CODE_SIGN_FLAGS=--timestamp) ;; esac
[ -n "${FFMPEG_PATH:-}" ] && SETTINGS+=(FFMPEG_PATH="$FFMPEG_PATH")
[ -n "$VERSION" ] && SETTINGS+=(MARKETING_VERSION="$VERSION")
[ -n "$BUILD_NUMBER" ] && SETTINGS+=(CURRENT_PROJECT_VERSION="$BUILD_NUMBER")
# The destination names this Mac; Release still builds both architectures (ONLY_ACTIVE_ARCH = NO).
xcodebuild build -quiet -project quicksnap.xcodeproj -scheme quicksnap -configuration "$CONFIG" \
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath build.noindex "${SETTINGS[@]}"

APP="build.noindex/Build/Products/$CONFIG/$NAME.app"
codesign --verify --strict "$APP"
if [ -f "$APP/Contents/Resources/ffmpeg" ]; then
  FFMPEG_NOTE="$("$APP/Contents/Resources/ffmpeg" -hide_banner -version | head -1 | cut -d' ' -f1-3)"
else
  FFMPEG_NOTE="no ffmpeg"
  echo "note: no ffmpeg bundled (run scripts/build-ffmpeg.sh or set FFMPEG_PATH). AI edits will use ffmpeg"
  echo "      from the user's PATH if there is one, e.g. \`brew install ffmpeg\`."
fi
echo "Built $APP ($(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")," \
  "$(lipo -archs "$APP/Contents/MacOS/quicksnap"), $FFMPEG_NOTE, signed: ${IDENTITY:-ad hoc})"
if [ -z "$IDENTITY" ]; then
  echo "warning: signed ad hoc, so macOS asks for Screen Recording and Input Monitoring again after" >&2
  echo "         every rebuild. Run scripts/setup-dev-signing.sh once to fix that." >&2
fi

# --- Install and run ------------------------------------------------------------------------------
quit_quicksnap() { for p in quicksnap QuickSnap Quicksnap; do pkill -x "$p" 2>/dev/null || true; done; }

if [ "$INSTALL" = 1 ]; then
  quit_quicksnap
  mkdir -p "$(dirname "$INSTALL_PATH")"
  rm -rf "$INSTALL_PATH"
  cp -R "$APP" "$INSTALL_PATH"
  APP="$INSTALL_PATH"
  echo "Installed to $APP"
fi

if [ "$RUN" = 1 ]; then
  # Quits every QuickSnap, the release one too: two copies would both answer ⌘⌘.
  quit_quicksnap
  open "$APP"
fi
