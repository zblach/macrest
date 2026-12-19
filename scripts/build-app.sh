#!/usr/bin/env bash
# Builds build/macrest.app, signed with the local identity from make-signing-identity.sh (ad-hoc if absent). Optionally bundle restic: RESTIC_BIN=$(which restic) scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"

# selfcheck uses @testable import, which release builds reject: build only the shipped products
swift build -c "$CONFIG" --product macrest
swift build -c "$CONFIG" --product macrest-run
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

APP="build/macrest.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/macrest" "$APP/Contents/MacOS/macrest"
cp "$BIN/macrest-run" "$APP/Contents/MacOS/macrest-run"
cp Resources/macrest.icns "$APP/Contents/Resources/macrest.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.zblach.macrest</string>
  <key>CFBundleIconFile</key><string>macrest</string>
  <key>CFBundleName</key><string>macrest</string>
  <key>CFBundleDisplayName</key><string>macrest</string>
  <key>CFBundleExecutable</key><string>macrest</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

if [[ -n "${RESTIC_BIN:-}" ]]; then
  cp "$RESTIC_BIN" "$APP/Contents/Resources/restic"
fi

# A stable identity keeps privacy grants (Full Disk Access) across rebuilds; ad-hoc loses them every build.
SIGN_ID="${MACREST_SIGN_ID:-macrest local signing}"
if security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$SIGN_ID\""; then
  SIGN=("$SIGN_ID")
else
  SIGN=(-)
  echo "warning: no \"$SIGN_ID\" identity; signing ad-hoc, so Full Disk Access resets on every build." >&2
  echo "         Run scripts/make-signing-identity.sh once to fix that." >&2
fi
# Sign the runner on its own with a fixed identifier: it is the binary TCC grants apply to.
codesign --force --sign "${SIGN[@]}" --identifier io.github.zblach.macrest.run "$APP/Contents/MacOS/macrest-run"
[[ -f "$APP/Contents/Resources/restic" ]] && codesign --force --sign "${SIGN[@]}" "$APP/Contents/Resources/restic"
codesign --force --sign "${SIGN[@]}" "$APP"
echo "Built $APP — move it to /Applications and launch it once to install the schedules."
echo "Backups run via $APP/Contents/MacOS/macrest-run; grant that binary Full Disk Access if you back up protected folders."
