#!/bin/bash
# Creates a self-signed "QuickSnap Dev" code-signing identity in your login keychain, once.
# Usage: scripts/setup-dev-signing.sh
#
# macOS ties Screen Recording and Input Monitoring grants to the app's signing certificate. Ad hoc
# builds get a new signature every time, so the grants reset on each rebuild; with this identity
# build.sh signs every build the same way and the grants stick. It never leaves your Mac and isn't
# trusted for anything (it doesn't need to be). Not needed if you have an "Apple Development"
# identity from Xcode, which build.sh prefers.
set -euo pipefail

NAME="QuickSnap Dev"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning | grep -qF "\"$NAME\""; then
  echo "\"$NAME\" is already in your keychain."
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

# /usr/bin/openssl (LibreSSL) writes PKCS#12 that `security import` reads; Homebrew's OpenSSL 3
# would need -legacy.
PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -name "$NAME" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -out "$TMP/identity.p12" -passout "pass:$PASS"
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null

echo "Created \"$NAME\". The first build signed with it asks to use the key: click Always Allow."
echo "Then grant Screen Recording and Input Monitoring to QuickSnap Dev one last time."
