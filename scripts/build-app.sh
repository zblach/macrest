#!/usr/bin/env bash
# Builds build/macrest.app (ad-hoc signed). Optionally bundle restic: RESTIC_BIN=$(which restic) scripts/build-app.sh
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

codesign --force --deep --sign - "$APP"
echo "Built $APP — move it to /Applications and launch it once to install the schedules."
echo "Backups run via $APP/Contents/MacOS/macrest-run; grant that binary Full Disk Access if you back up protected folders."
