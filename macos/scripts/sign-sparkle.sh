#!/bin/bash
# Xcode build phase ("Sign Sparkle" in quicksnap.xcodeproj): signs the helpers inside the embedded
# Sparkle.framework with the app's identity. Not meant to be run by hand; it reads Xcode's build
# settings from the environment.
#
# Sparkle ships its helpers (Autoupdate, Updater.app, the XPC services) signed ad hoc, and Xcode
# only re-signs the framework itself when it embeds it. Notarization rejects anything inside the app
# that isn't Developer ID signed with the hardened runtime and a secure timestamp, so each helper
# gets the same identity and options here, innermost first, then the framework again. This follows
# https://sparkle-project.org/documentation/sandboxing/#code-signing. Xcode signs the app after.
set -euo pipefail

SPARKLE="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/Sparkle.framework"
[ -d "$SPARKLE" ] || { echo "error: $SPARKLE isn't embedded yet; this phase must run after Xcode embeds Sparkle" >&2; exit 1; }
[ "${CODE_SIGNING_ALLOWED:-YES}" = YES ] || exit 0

SIGN_ARGS=(--force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --options runtime)
case " ${OTHER_CODE_SIGN_FLAGS:-} " in
  *" --timestamp "*) SIGN_ARGS+=(--timestamp) ;;
  *) SIGN_ARGS+=(--timestamp=none) ;;
esac

V="$SPARKLE/Versions/B"
codesign "${SIGN_ARGS[@]}" "$V/XPCServices/Installer.xpc"
codesign "${SIGN_ARGS[@]}" --preserve-metadata=entitlements "$V/XPCServices/Downloader.xpc"
codesign "${SIGN_ARGS[@]}" "$V/Autoupdate"
codesign "${SIGN_ARGS[@]}" "$V/Updater.app"
codesign "${SIGN_ARGS[@]}" "$SPARKLE"
echo "Signed Sparkle's helpers (${EXPANDED_CODE_SIGN_IDENTITY_NAME:-${EXPANDED_CODE_SIGN_IDENTITY:-ad hoc}})"
