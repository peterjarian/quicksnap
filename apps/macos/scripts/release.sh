#!/bin/bash
# Starts a release on GitHub Actions (.github/workflows/release.yml) and follows it.
# Usage: scripts/release.sh 0.2.0        stable release of main as v0.2.0
#        scripts/release.sh --preview    draft preview of the current branch (must be pushed)
set -euo pipefail

command -v gh >/dev/null || { echo "error: needs the GitHub CLI (brew install gh)" >&2; exit 1; }

if [ "${1:-}" = --preview ]; then
  REF="$(git rev-parse --abbrev-ref HEAD)"
  git fetch -q origin "$REF" 2>/dev/null || { echo "error: push $REF first" >&2; exit 1; }
  [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$REF")" ] \
    || echo "warning: origin/$REF isn't your HEAD; the preview builds origin/$REF." >&2
  gh workflow run release.yml --ref "$REF" -f channel=preview
else
  VERSION="${1:?usage: scripts/release.sh X.Y.Z | --preview}"
  VERSION="${VERSION#v}"
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: $VERSION isn't X.Y.Z" >&2; exit 1; }
  git fetch -q --tags origin
  ! git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null || { echo "error: v$VERSION already exists" >&2; exit 1; }
  LATEST="$(git tag --list 'v*.*.*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
  echo "Releasing main ($(git rev-parse --short origin/main)) as v$VERSION (previous: ${LATEST:-none})."
  read -r -p "Continue? [y/N] " ok
  [ "$ok" = y ] || [ "$ok" = Y ] || exit 1
  gh workflow run release.yml --ref main -f channel=stable -f version="$VERSION"
fi

sleep 3  # the run takes a moment to show up
RUN="$(gh run list --workflow release.yml --event workflow_dispatch --limit 1 --json databaseId --jq '.[0].databaseId')"
gh run watch "$RUN" --exit-status
