#!/bin/bash
# Xcode build phase ("Bundle ffmpeg" in quicksnap.xcodeproj): puts THIRD_PARTY_NOTICES.md, ffmpeg
# and its license files into the app's Resources and signs ffmpeg the way Xcode is about to sign
# the app. Not meant to be run by hand; it reads Xcode's build settings from the environment.
#
# ffmpeg powers AI edits (blur/redact/trim videos and more). It isn't in git: this bundles the one
# at $FFMPEG_PATH, or apps/macos/vendor/ffmpeg/ffmpeg (build it with scripts/build-ffmpeg.sh).
# Without it the app uses an ffmpeg on the user's PATH (e.g. Homebrew); AI edits don't work with
# neither. REQUIRE_FFMPEG=YES (releases) turns a missing or non-distributable ffmpeg into an error.
set -euo pipefail
cd "$PROJECT_DIR"

RESOURCES="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
REQUIRE="${REQUIRE_FFMPEG:-NO}"
# The messages use Xcode's "warning:"/"error:" prefixes, so they show up in its issue navigator.
problem() { if [ "$REQUIRE" = YES ]; then echo "error: $1" >&2; exit 1; else echo "warning: $1" >&2; fi; }

# Start clean: an incremental build must not keep the ffmpeg of an earlier one.
mkdir -p "$RESOURCES"
rm -f "$RESOURCES"/ffmpeg "$RESOURCES"/ffmpeg-LICENSE* "$RESOURCES"/ffmpeg-COPYING*
# The notices are this phase's declared output. Writing them on every run is what makes Xcode sign
# the app again after the files here changed; without that an incremental build keeps a stale seal.
cp ../../THIRD_PARTY_NOTICES.md "$RESOURCES/"

FFMPEG="${FFMPEG_PATH:-}"
[ -z "$FFMPEG" ] && [ -x vendor/ffmpeg/ffmpeg ] && FFMPEG=vendor/ffmpeg/ffmpeg
if [ -z "$FFMPEG" ]; then
  [ "$REQUIRE" = YES ] && { echo "error: no ffmpeg to bundle. Run scripts/build-ffmpeg.sh or set FFMPEG_PATH." >&2; exit 1; }
  echo "note: no ffmpeg bundled (run scripts/build-ffmpeg.sh or set FFMPEG_PATH). AI edits will use ffmpeg"
  echo "      from the user's PATH if there is one, e.g. \`brew install ffmpeg\`."
  exit 0
fi
[ -x "$FFMPEG" ] || { echo "error: FFMPEG_PATH=$FFMPEG isn't an executable" >&2; exit 1; }
if otool -L "$FFMPEG" | tail -n +2 | grep -Eq '/(opt/homebrew|usr/local)/'; then
  problem "$FFMPEG links Homebrew libraries, so it only works on Macs with them installed. Bundle a static build for distribution."
fi

cp "$FFMPEG" "$RESOURCES/ffmpeg"
chmod 755 "$RESOURCES/ffmpeg"
# ffmpeg's license must ship with it (LGPL, or GPL for builds with GPL parts like libx264).
# Looks next to the binary and one level up (Homebrew keeps them in the keg root).
FFDIR="$(cd "$(dirname "$(realpath "$FFMPEG")")" && pwd)"
LICENSES=0
for f in "$FFDIR"/LICENSE* "$FFDIR"/COPYING* "$FFDIR"/../LICENSE* "$FFDIR"/../COPYING*; do
  [ -f "$f" ] || continue
  cp "$f" "$RESOURCES/ffmpeg-$(basename "$f")"; LICENSES=1
done
[ "$LICENSES" = 1 ] || problem "no LICENSE/COPYING found next to $FFMPEG; add ffmpeg's license to Resources before distributing."

# Xcode signs the app after this phase but not the executables in its Resources, so ffmpeg gets
# the same identity and options here: hardened runtime and a secure timestamp when the app does
# (notarization requires both on every executable).
if [ "${CODE_SIGNING_ALLOWED:-YES}" = YES ]; then
  SIGN_ARGS=(--force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}")
  [ "${ENABLE_HARDENED_RUNTIME:-NO}" = YES ] && SIGN_ARGS+=(--options runtime)
  case " ${OTHER_CODE_SIGN_FLAGS:-} " in
    *" --timestamp "*) SIGN_ARGS+=(--timestamp) ;;
    *) SIGN_ARGS+=(--timestamp=none) ;;
  esac
  codesign "${SIGN_ARGS[@]}" "$RESOURCES/ffmpeg"
fi
echo "Bundled ffmpeg from $FFMPEG ($("$FFMPEG" -hide_banner -version | head -1))"
