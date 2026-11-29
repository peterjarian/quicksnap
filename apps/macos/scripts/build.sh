#!/bin/bash
# Builds QuickSnap.app. Usage: scripts/build.sh [options]
#
#   --dev                debug build of "QuickSnap Dev" (dev.quicksnap.app.dev), which lives next to a
#                        release install instead of replacing it (`pnpm mac:dev`).
#   --install            copy to a stable path, which keeps macOS permissions attached:
#                        /Applications/QuickSnap.app, or ~/Applications/QuickSnap Dev.app with --dev
#   --run                launch it afterwards
#   --universal          build for arm64 and x86_64 (releases)
#   --version X.Y.Z      set CFBundleShortVersionString (default: Resources/Info.plist)
#   --build-number N     set CFBundleVersion (default: Resources/Info.plist)
#   --require-ffmpeg     fail instead of building without a bundled ffmpeg (releases)
#
# Signing: $SIGN_IDENTITY if set, else the first of "Developer ID Application" (not with --dev),
# "Apple Development" and "QuickSnap Dev" (scripts/setup-dev-signing.sh makes that one) in your
# keychain, else ad hoc. Ad hoc builds lose Screen Recording and Input Monitoring on every rebuild.
set -euo pipefail
cd "$(dirname "$0")/.."

DEV=0; INSTALL=0; RUN=0; UNIVERSAL=0; REQUIRE_FFMPEG=0; VERSION=""; BUILD_NUMBER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dev) DEV=1 ;;
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
    --universal) UNIVERSAL=1 ;;
    --require-ffmpeg) REQUIRE_FFMPEG=1 ;;
    --version) VERSION="${2:?--version needs a value}"; shift ;;
    --build-number) BUILD_NUMBER="${2:?--build-number needs a value}"; shift ;;
    *) echo "error: unknown option $1 (see the top of $0)" >&2; exit 1 ;;
  esac
  shift
done

if [ "$DEV" = 1 ]; then
  CONFIG=debug; NAME="QuickSnap Dev"; BUNDLE_ID=dev.quicksnap.app.dev
  INSTALL_PATH="$HOME/Applications/QuickSnap Dev.app"
else
  CONFIG=release; NAME=QuickSnap; BUNDLE_ID=dev.quicksnap.app
  INSTALL_PATH=/Applications/QuickSnap.app
fi

# --- Compile --------------------------------------------------------------------------------------
SWIFT_ARGS=(-c "$CONFIG")
[ "$UNIVERSAL" = 1 ] && SWIFT_ARGS+=(--arch arm64 --arch x86_64)
swift build "${SWIFT_ARGS[@]}"
BIN="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)/quicksnap"

# --- Bundle ---------------------------------------------------------------------------------------
APP="build.noindex/$NAME.app"  # .noindex keeps Spotlight/Launchpad from listing a second QuickSnap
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

PLIST="$APP/Contents/Info.plist"
cp Resources/Info.plist "$PLIST"
plist_set() { /usr/libexec/PlistBuddy -c "Set :$1 $2" "$PLIST"; }
plist_set CFBundleIdentifier "$BUNDLE_ID"
plist_set CFBundleName "$NAME"
plist_set CFBundleDisplayName "$NAME"
[ -n "$VERSION" ] && plist_set CFBundleShortVersionString "$VERSION"
[ -n "$BUILD_NUMBER" ] && plist_set CFBundleVersion "$BUILD_NUMBER"
plutil -lint -s "$PLIST"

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
    [ "$REQUIRE_FFMPEG" = 0 ] || exit 1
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
  if [ "$LICENSES" = 0 ]; then
    echo "warning: no LICENSE/COPYING found next to $FFMPEG; add ffmpeg's license to Resources before distributing." >&2
    [ "$REQUIRE_FFMPEG" = 0 ] || exit 1
  fi
  cp ../../THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
  echo "Bundled ffmpeg from $FFMPEG ($("$FFMPEG" -hide_banner -version | head -1))"
elif [ "$REQUIRE_FFMPEG" = 1 ]; then
  echo "error: no ffmpeg to bundle. Run scripts/build-ffmpeg.sh or set FFMPEG_PATH." >&2
  exit 1
else
  echo "note: no ffmpeg bundled (run scripts/build-ffmpeg.sh or set FFMPEG_PATH). AI edits will use ffmpeg"
  echo "      from the user's PATH if there is one, e.g. \`brew install ffmpeg\`."
fi

# --- Sign -----------------------------------------------------------------------------------------
# A stable identity keeps Screen Recording / Input Monitoring grants across rebuilds: macOS ties
# them to the signing certificate, and an ad hoc signature changes with every build.
# Identities are matched by name without -v, so an untrusted self-signed "QuickSnap Dev" counts.
find_identity() {
  { security find-identity -p codesigning || true; } | { grep -F "\"$1" || true; } | head -1 | sed -E 's/.*"(.*)".*/\1/'
}
IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  CANDIDATES=("Apple Development" "QuickSnap Dev")
  [ "$DEV" = 0 ] && CANDIDATES=("Developer ID Application" "${CANDIDATES[@]}")
  for c in "${CANDIDATES[@]}"; do
    IDENTITY="$(find_identity "$c")"
    [ -n "$IDENTITY" ] && break
  done
fi
# Developer ID builds get the hardened runtime and a secure timestamp, which notarization requires.
SIGN_ARGS=(--force --sign "${IDENTITY:--}")
case "$IDENTITY" in "Developer ID Application"*) SIGN_ARGS+=(--options runtime --timestamp) ;; esac
# Nested executables are signed first, with the same identity.
if [ -f "$APP/Contents/Resources/ffmpeg" ]; then
  codesign "${SIGN_ARGS[@]}" "$APP/Contents/Resources/ffmpeg"
fi
codesign "${SIGN_ARGS[@]}" --identifier "$BUNDLE_ID" "$APP"
codesign --verify --strict "$APP"
echo "Built $APP ($(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$PLIST")," \
  "$(lipo -archs "$APP/Contents/MacOS/quicksnap"), signed: ${IDENTITY:-ad hoc})"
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
