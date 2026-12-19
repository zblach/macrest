#!/usr/bin/env bash
# Window screenshots of every demo plan, the Activity view and the colour key, in light and dark.
# Run after scripts/dev-demo.sh (installed app + seeded demo). Meant for a throwaway VM: it quits and relaunches macrest.
#   scripts/screenshots.sh [out dir]      # default build/screenshots
# Appearance is forced per launch (MACREST_APPEARANCE), so the VM's own setting does not matter.
set -euo pipefail
cd "$(dirname "$0")/.."
DEMO="${DEMO:-/tmp/macrest-demo}"
APP=/Applications/macrest.app
OUT="${1:-build/screenshots}"
mkdir -p "$OUT"

# Compile the window locator once.
WINDOWS="$(mktemp -d)/windows"
swiftc -O -o "$WINDOWS" scripts/windows.swift

PLANS=$(/usr/bin/python3 -c 'import json,sys; print(" ".join(p["id"] for p in json.load(open(sys.argv[1]))["plans"]))' "$DEMO/config.json")

shoot() { # appearance target
  local mode=$1 target=$2 env=(--env "MACREST_HOME=$DEMO" --env "MACREST_APPEARANCE=$1")
  case $target in
    legend) env+=(--env MACREST_LEGEND=1) ;;
    *)      env+=(--env "MACREST_SELECT=$target") ;;
  esac
  pkill -x macrest || true
  while pgrep -x macrest >/dev/null; do sleep 0.2; done
  open -n "$APP" "${env[@]}"
  sleep 4   # launch, load history, settle the popover
  # Window captures only: nothing else on screen (dialogs, banners, other apps) can leak into a shot.
  # The colour key is a popover, which is its own window.
  screencapture -x -o -l"$("$WINDOWS" "$([[ $target == legend ]] && echo popover || echo id)" macrest)" "$OUT/$mode-$target.png"
  echo "$OUT/$mode-$target.png"
}

for mode in light dark; do
  for t in $PLANS activity legend; do shoot "$mode" "$t"; done
done
pkill -x macrest || true
