#!/bin/bash
# Refreshes the bundled ACP registry snapshot and provider icons from the official CDN.
# The app fetches the live registry at runtime too; this snapshot is the offline fallback
# and keeps icons available without a network round-trip.
set -euo pipefail
cd "$(dirname "$0")/.."

BASE=https://cdn.agentclientprotocol.com/registry/v1/latest
curl -fsSL "$BASE/registry.json" -o Resources/acp-registry.json
mkdir -p Resources/ProviderIcons
rm -f Resources/ProviderIcons/*.svg
for id in $(/usr/bin/python3 -I -c 'import json,sys; print(" ".join(a["id"] for a in json.load(open(sys.argv[1]))["agents"]))' Resources/acp-registry.json); do
  curl -fsSL "$BASE/$id.svg" -o "Resources/ProviderIcons/$id.svg" || echo "no icon for $id"
done
echo "Updated $(ls Resources/ProviderIcons | wc -l | tr -d ' ') icons"
