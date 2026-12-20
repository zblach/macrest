#!/usr/bin/env bash
# One-time: create a self-signed code-signing identity in the login keychain so rebuilt binaries keep the
# same designated requirement, and macOS privacy grants (Full Disk Access, network volumes) survive rebuilds.
# Ad-hoc signatures are keyed to the binary hash, so every rebuild silently revoked them.
# Local development only; release builds get a real Developer ID from a proper builder.
set -euo pipefail
NAME="${MACREST_SIGN_ID:-macrest local signing}"
KC="$HOME/Library/Keychains/login.keychain-db"

if grep -qF "\"$NAME\"" <<<"$(security find-identity -v -p codesigning)"; then
  echo "Identity \"$NAME\" already exists and is trusted for code signing."; exit 0
fi

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/cert.cnf" <<CNF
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
CNF
# /usr/bin/openssl is LibreSSL: its PKCS#12 output is what `security import` expects (Homebrew OpenSSL 3 needs -legacy).
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$T/cert.cnf" -keyout "$T/key.pem" -out "$T/cert.pem"
/usr/bin/openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" -name "$NAME" -passout pass:macrest -out "$T/id.p12"
security import "$T/id.p12" -k "$KC" -P macrest -T /usr/bin/codesign
echo "Trusting the certificate for code signing (macOS asks for your login password)…"
security add-trusted-cert -r trustRoot -p codeSign -k "$KC" "$T/cert.pem"
security find-identity -v -p codesigning | grep -F "\"$NAME\""
echo "Done. scripts/build-app.sh now signs with \"$NAME\". Re-grant Full Disk Access to macrest-run once after the next build."
