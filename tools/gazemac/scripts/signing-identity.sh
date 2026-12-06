#!/usr/bin/env bash
# Creates (once) a self-signed code-signing identity in a private keychain at
# ~/Library/Application Support/GazeMac/signing. The login keychain and its
# trust settings are untouched; codesign accepts the untrusted certificate and
# macOS ties permissions to "identifier + certificate", which stays stable.
set -euo pipefail
D="$HOME/Library/Application Support/GazeMac/signing"
KC="$D/gazemac.keychain-db"
[ -f "$KC" ] && exit 0
mkdir -p "$D"; chmod 700 "$D"; cd "$D"
PW=$(openssl rand -hex 16); echo "$PW" > keychain-password; chmod 600 keychain-password
printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=GazeMac Local Signing\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' > cert.cnf
openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cert.cnf 2>/dev/null
openssl pkcs12 -export -legacy -inkey key.pem -in cert.pem -out id.p12 -passout "pass:$PW" -name "GazeMac Local Signing" 2>/dev/null \
  || openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout "pass:$PW" -name "GazeMac Local Signing"
security create-keychain -p "$PW" "$KC"
security set-keychain-settings "$KC"
security unlock-keychain -p "$PW" "$KC"
security import id.p12 -k "$KC" -P "$PW" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$PW" "$KC" >/dev/null 2>&1
rm -f key.pem id.p12 cert.cnf
echo "created signing identity in $D"
