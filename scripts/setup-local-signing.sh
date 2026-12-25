#!/usr/bin/env bash
# One-time setup: creates a self-signed code-signing identity for local builds.
#
# Ad-hoc signatures change with every build, so macOS treats each reinstall as a new app and
# forgets launch-at-login and privacy permissions. scripts/build-app.sh signs with this stable
# identity instead whenever it exists.
#
# The identity lives in its own keychain, unlocked with a random password stored in a file only
# you can read, so signing never prompts and your login keychain is untouched. Safe to re-run:
# it does nothing if the keychain already exists.
#
#   LOCAL_SIGN_IDENTITY=…            certificate name (default: "No Beachballs Local Signing")
#   LOCAL_SIGN_KEYCHAIN=…            keychain path (default: ~/Library/Keychains/nobeachballs-signing.keychain-db)
#   LOCAL_SIGN_KEYCHAIN_PASSWORD=…   password file (default: ~/.config/nobeachballs/signing-keychain-password)
set -euo pipefail

IDENTITY="${LOCAL_SIGN_IDENTITY:-No Beachballs Local Signing}"
KEYCHAIN="${LOCAL_SIGN_KEYCHAIN:-$HOME/Library/Keychains/nobeachballs-signing.keychain-db}"
PW_FILE="${LOCAL_SIGN_KEYCHAIN_PASSWORD:-$HOME/.config/nobeachballs/signing-keychain-password}"

if [ -f "$KEYCHAIN" ]; then
  echo "Already set up: $KEYCHAIN"
  exit 0
fi

# The system LibreSSL writes PKCS#12 files that `security import` reads; OpenSSL 3+ needs -legacy.
OPENSSL=/usr/bin/openssl

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$(dirname "$PW_FILE")"
chmod 700 "$(dirname "$PW_FILE")"
( umask 077; "$OPENSSL" rand -hex 16 > "$PW_FILE" )
PW="$(cat "$PW_FILE")"

cat > "$WORK/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$WORK/cert.cnf" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
"$OPENSSL" pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$IDENTITY" \
  -passout "pass:$PW" -out "$WORK/identity.p12"

security create-keychain -p "$PW" "$KEYCHAIN"
# Never auto-lock, so builds don't prompt.
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$PW" "$KEYCHAIN"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PW" -T /usr/bin/codesign >/dev/null
# Let codesign use the key without a confirmation dialog.
security set-key-partition-list -S apple-tool:,apple: -s -k "$PW" "$KEYCHAIN" >/dev/null

echo "Created \"$IDENTITY\" in $KEYCHAIN"
echo "scripts/build-app.sh (and make install) will now sign with it."
