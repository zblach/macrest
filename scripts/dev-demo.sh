#!/usr/bin/env bash
# Rebuild everything, install to /Applications, re-seed demo data and launch the app against it.
# Demo mode (MACREST_HOME) never touches launchd, so your real agents are safe.
set -euo pipefail
cd "$(dirname "$0")/.."
DEMO="${DEMO:-/tmp/macrest-demo}"
APP=/Applications/macrest.app
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

swift build                      # debug build: surfaces compile errors in every target
swift run selfcheck              # framework-free checks
scripts/build-app.sh             # release bundle in build/macrest.app

pkill -x macrest || true         # quit any running instance
pkill -f "sleep 14400" || true   # stale demo "runner" from a previous seed
rm -rf "$APP"
cp -R build/macrest.app "$APP"

# Make macOS re-read the bundle (a replaced app keeps its old cached icon otherwise)
"$LSREGISTER" -f "$APP"
touch "$APP"
killall Dock 2>/dev/null || true # the Dock restarts itself; refreshes its icon cache

bash scripts/demo-repos.sh "$DEMO"   # real local repos with back-dated snapshots (needs restic)
"$APP/Contents/MacOS/macrest-run" seed-demo "$DEMO"
# `open` (not the raw binary) so LaunchServices applies the bundle icon
open -n "$APP" --env "MACREST_HOME=$DEMO"
