#!/bin/bash
# Starts a release of one platform on GitHub Actions (.github/workflows/release-<platform>.yml) and
# follows it. macOS and Windows are released, tagged and versioned separately.
# Usage: release.sh macos|windows 0.2.0       stable release of main as macos-v0.2.0 / windows-v0.2.0
#        release.sh macos|windows --preview   draft preview of the current branch (must be pushed)
set -euo pipefail

usage="usage: release.sh macos|windows X.Y.Z | --preview"
PLATFORM="${1:?$usage}"
case "$PLATFORM" in macos|windows) ;; *) echo "error: $usage" >&2; exit 1 ;; esac
WORKFLOW="release-$PLATFORM.yml"

command -v gh >/dev/null || { echo "error: needs the GitHub CLI (brew install gh)" >&2; exit 1; }

if [ "${2:-}" = --preview ]; then
  REF="$(git rev-parse --abbrev-ref HEAD)"
  git fetch -q origin "$REF" 2>/dev/null || { echo "error: push $REF first" >&2; exit 1; }
  [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$REF")" ] \
    || echo "warning: origin/$REF isn't your HEAD; the preview builds origin/$REF." >&2
  gh workflow run "$WORKFLOW" --ref "$REF" -f channel=preview
else
  VERSION="${2:?$usage}"
  VERSION="${VERSION#v}"
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: $VERSION isn't X.Y.Z" >&2; exit 1; }
  git fetch -q --tags origin
  ! git rev-parse -q --verify "refs/tags/$PLATFORM-v$VERSION" >/dev/null \
    || { echo "error: $PLATFORM-v$VERSION already exists" >&2; exit 1; }
  LATEST="$(git tag --list "$PLATFORM-v*.*.*" --sort=-v:refname | grep -E "^$PLATFORM-v[0-9]+\.[0-9]+\.[0-9]+$" | head -1 || true)"
  echo "Releasing main ($(git rev-parse --short origin/main)) as $PLATFORM-v$VERSION (previous: ${LATEST:-none})."
  read -r -p "Continue? [y/N] " ok
  [ "$ok" = y ] || [ "$ok" = Y ] || exit 1
  gh workflow run "$WORKFLOW" --ref main -f channel=stable -f version="$VERSION"
fi

sleep 3  # the run takes a moment to show up
RUN="$(gh run list --workflow "$WORKFLOW" --event workflow_dispatch --limit 1 --json databaseId --jq '.[0].databaseId')"
gh run watch "$RUN" --exit-status
