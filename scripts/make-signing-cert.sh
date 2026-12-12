#!/usr/bin/env bash
# Makes a self-signed code-signing certificate "Pip Local Signing" in the login keychain, so
# rebuilds of Pip keep the same identity and macOS keeps its permissions. Free, local only,
# valid 10 years. Only codesign is allowed to use the key. Remove it with:
#   security delete-identity -c "Pip Local Signing" ~/Library/Keychains/login.keychain-db
set -euo pipefail
NAME="Pip Local Signing"
if security find-certificate -c "$NAME" >/dev/null 2>&1; then echo "Already there: $NAME"; exit 0; fi
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
umask 077
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS="$(openssl rand -hex 16)"   # throwaway, only for moving the key into the keychain
openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -out "$TMP/pip.p12" -passout "pass:$PASS"
security import "$TMP/pip.p12" -k ~/Library/Keychains/login.keychain-db -P "$PASS" -T /usr/bin/codesign
echo "Created: $NAME"
