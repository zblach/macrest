#!/usr/bin/env bash
# Exports the "macrest local signing" identity (certificate + private key) as a password-protected .p12 for the
# release workflow's secrets, so releases are signed with the same identity as local builds (privacy grants then
# survive updating from a local build to a release). You run this; it prints the `gh secret set` commands to run.
#
# - The .p12 goes to a new private temporary folder, never into this repository.
# - macOS asks for your login keychain password to export private keys. `security export` can only export every
#   identity in the keychain, so it may ask once per identity; only the macrest one is kept, and the full export is
#   deleted at once.
# - Delete the .p12 when the secrets are set (the last line printed says how).
set -euo pipefail
NAME="${MACREST_SIGN_ID:-macrest local signing}"
KC="$HOME/Library/Keychains/login.keychain-db"
grep -qF "\"$NAME\"" <<<"$(security find-identity -v -p codesigning)" || { echo "No \"$NAME\" identity (scripts/make-signing-identity.sh makes one)." >&2; exit 1; }

umask 077
OUT="$(mktemp -d "${TMPDIR:-/tmp}/macrest-signing.XXXXXX")"
case "$OUT" in "$(cd "$(dirname "$0")/.." && pwd)"*) echo "refusing to write inside the repository" >&2; exit 1 ;; esac
ALL="$OUT/all.p12"; PEM="$OUT/all.pem"
trap 'rm -f "$ALL" "$PEM" "$OUT/one.pem"' EXIT

TMPPASS="$(uuidgen)"
security export -k "$KC" -t identities -f pkcs12 -P "$TMPPASS" -o "$ALL"
# /usr/bin/openssl is LibreSSL, as make-signing-identity.sh used: keep only the bags named for our identity.
/usr/bin/openssl pkcs12 -in "$ALL" -passin "pass:$TMPPASS" -nodes -out "$PEM"
awk -v name="friendlyName: $NAME" '
  /^Bag Attributes/ { keep = 0 }
  index($0, name) { keep = 1 }
  keep { print }
' "$PEM" > "$OUT/one.pem"
if ! grep -q "BEGIN CERTIFICATE" "$OUT/one.pem" || ! grep -q "PRIVATE KEY" "$OUT/one.pem"; then
  echo "Could not find both the certificate and key named \"$NAME\" in the export." >&2; exit 1
fi

PASS="$(uuidgen)"
/usr/bin/openssl pkcs12 -export -in "$OUT/one.pem" -name "$NAME" -passout "pass:$PASS" -out "$OUT/macrest-signing.p12"

cat <<MSG

Exported "$NAME" to $OUT/macrest-signing.p12 (only this identity).
Set the release workflow's secrets (repository: yours on GitHub), then delete the file:

  base64 -i "$OUT/macrest-signing.p12" | gh secret set MACREST_SIGNING_P12 -R <owner>/macrest
  printf %s '$PASS' | gh secret set MACREST_SIGNING_P12_PASSWORD -R <owner>/macrest
  rm -rf "$OUT"

MSG
