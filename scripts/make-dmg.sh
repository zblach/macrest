#!/usr/bin/env bash
# Drag-to-install disk image: macrest.app next to an Applications alias.
#   scripts/make-dmg.sh [path/to/macrest.app] [out.dmg]
# Sign the app first (build-app.sh, or codesign with "macrest local signing"); sign the image afterwards with
#   codesign --sign "macrest local signing" build/macrest-<version>.dmg
# Self-signed, not notarised: other Macs' Gatekeeper will still warn on first open.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:-build/macrest.app}"
TAG="$(/usr/libexec/PlistBuddy -c 'Print :MacrestReleaseTag' "$APP/Contents/Info.plist" 2>/dev/null || true)"
VERSION="${TAG#v}"
if [[ -z "$VERSION" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
fi
OUT="${2:-build/macrest-$VERSION.dmg}"
# A release image comes from a commit, not from a working tree: refuse a -dirty or unknown build unless asked
# (MACREST_ALLOW_DIRTY=1, for local experiments; the image then says so in its name).
COMMIT="$(/usr/libexec/PlistBuddy -c 'Print :MacrestGitCommit' "$APP/Contents/Info.plist" 2>/dev/null || echo unknown)"
if [[ "$COMMIT" == *-dirty || "$COMMIT" == unknown ]]; then
  if [[ "${MACREST_ALLOW_DIRTY:-}" != 1 ]]; then
    echo "refusing: $APP was built from commit '$COMMIT' (uncommitted changes or no git). Commit first, or set MACREST_ALLOW_DIRTY=1." >&2
    exit 1
  fi
  [[ -z "${2:-}" ]] && OUT="build/macrest-$VERSION-$COMMIT.dmg"
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/macrest.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$OUT"
hdiutil create -volname "macrest $VERSION" -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$OUT" >/dev/null
echo "Built $OUT"
