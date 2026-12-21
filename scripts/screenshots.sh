#!/usr/bin/env bash
# Window screenshots of every demo plan, the Activity view and the colour key, in light and dark.
# Run after scripts/dev-demo.sh (installed app + seeded demo). Meant for a throwaway VM: it quits and relaunches macrest.
#   scripts/screenshots.sh [out dir]      # default build/screenshots
# Appearance is forced per launch (MACREST_APPEARANCE), so the VM's own setting does not matter.
set -euo pipefail
cd "$(dirname "$0")/.."
DEMO="${DEMO:-/tmp/macrest-demo}"
APP=/Applications/macrest.app
OUT="${OUT:-build/screenshots}"
mkdir -p "$OUT"

# Compile the window locator once.
WINDOWS="$(mktemp -d)/windows"
swiftc -O -o "$WINDOWS" scripts/windows.swift

PLANS=$(/usr/bin/python3 -c 'import json,sys; print(" ".join(p["name"] for p in json.load(open(sys.argv[1]))["plans"]))' "$DEMO/config.json")

shoot() { # appearance target
  local mode=$1 target=$2 env=(--env "MACREST_HOME=$DEMO" --env "MACREST_APPEARANCE=$1")
  case $target in
    legend)       env+=(--env MACREST_LEGEND=1) ;;
    edit-*-test)  t=${target#edit-}; env+=(--env "MACREST_EDIT=${t%-test}" --env MACREST_EDIT_TEST=1) ;;  # LED after a test
    edit-*)       env+=(--env "MACREST_EDIT=${target#edit-}") ;;                                         # LED untested
    repo-*-test)  t=${target#repo-}; env+=(--env "MACREST_EDIT_REPO=${t%-test}" --env MACREST_EDIT_TEST=1) ;;
    repo-*-options) t=${target#repo-}; env+=(--env "MACREST_EDIT_REPO=${t%-options}" --env MACREST_OPTIONS=1) ;;
    repo-*)       env+=(--env "MACREST_EDIT_REPO=${target#repo-}") ;;                                     # new: repo-new
    repodetail-*) env+=(--env "MACREST_SELECT=repo:${target#repodetail-}") ;;
    ask-*)        env+=(--env "MACREST_ASK=${target#ask-}") ;;                                           # privacy sheet
    review-*)     env+=(--env "MACREST_SELECT=${target#review-}" --env MACREST_REVIEW=1) ;;              # held removal
    readme-*)     env+=(--env "MACREST_SELECT=${target#readme-}" --env MACREST_CLEAN=1) ;;              # no demo banner
    *)            env+=(--env "MACREST_SELECT=$target") ;;
  esac
  pkill -x macrest || true
  while pgrep -x macrest >/dev/null; do sleep 0.2; done
  open -n "$APP" "${env[@]}"
  sleep 4   # launch, load history, settle the popover
  [[ $target == *-test ]] && sleep 6   # let Test Connection finish
  # Window captures only: nothing else on screen (dialogs, banners, other apps) can leak into a shot.
  # The colour key (a popover) and the editor (a sheet) are their own windows.
  local which=id; [[ $target == legend || $target == edit-* || $target == repo-* || $target == ask-* || $target == review-* ]] && which=popover
  screencapture -x -o -l"$("$WINDOWS" "$which" macrest)" "$OUT/$mode-$target.png"
  echo "$OUT/$mode-$target.png"
}

ONLY=("$@")   # e.g. scripts/screenshots.sh ask-folders ask-fda: just these targets
for mode in light dark; do
  if (( ${#ONLY[@]} )); then for t in "${ONLY[@]}"; do shoot "$mode" "$t"; done; continue; fi
  for t in $PLANS activity legend repodetail-demo-archive repodetail-demo-b2 edit-demo-pool edit-demo-notes-test edit-demo-pool-test repo-new repo-demo-b2 repo-demo-b2-options repo-demo-pool repo-demo-notes-test repo-demo-fresh-test repo-demo-nas-test; do
    shoot "$mode" "$t"
  done
done
pkill -x macrest || true
