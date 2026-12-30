#!/bin/bash
# Creates a self-signed code-signing certificate called "JAndMac Local" in your login keychain.
#
# macOS ties Screen Recording and Accessibility permissions to the app's code signature. With a stable
# certificate the nested JAndMac Host keeps the same signature across rebuilds, so macOS does not forget
# the permissions every time the app is rebuilt. Remove it any time in Keychain Access.
set -euo pipefail
NAME="JAndMac Local"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -p codesigning | grep -q "\"$NAME\""; then
    echo "\"$NAME\" already exists in your keychain."; exit 0
fi

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/cert.cnf" <<CNF
[req]
distinguished_name = dn
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cert.cnf" -extensions ext \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
pass="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -name "$NAME" -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
    -out "$tmp/id.p12" -passout "pass:$pass"
# -T /usr/bin/codesign lets codesign use the key without a keychain prompt on every build.
security import "$tmp/id.p12" -k "$KEYCHAIN" -P "$pass" -T /usr/bin/codesign >/dev/null
echo "Created \"$NAME\" in your login keychain."
