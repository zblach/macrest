#!/usr/bin/env bash
# Creates real local restic repositories for the demo, with back-dated snapshots over a small generated file tree,
# so the Snapshots tab, the host/tags columns and the browser have genuine data to show.
#   scripts/demo-repos.sh /tmp/macrest-demo
# Everything is fake: a throwaway password file, files under /tmp/demo-src, nothing outside the demo dir.
set -euo pipefail
DEMO="${1:?usage: demo-repos.sh <demo dir>}"
if ! command -v restic >/dev/null; then
  echo "restic not found: demo repositories skipped (the Snapshots tab will show errors)"; exit 0
fi

SRC=/tmp/demo-src                    # must match the paths in the demo plans (see DemoSeed.swift)
rm -rf "$DEMO/repos" "$SRC"
mkdir -p "$DEMO/repos"
printf 'demo-not-a-real-password' > "$DEMO/password"; chmod 600 "$DEMO/password"
export RESTIC_PASSWORD_FILE="$DEMO/password" RESTIC_CACHE_DIR="$DEMO/cache"

stamp() { date -r "$1" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -d "@$1" '+%Y-%m-%d %H:%M:%S'; }
ago()   { stamp $(( $(date +%s) - $1 )); }                 # a timestamp <seconds> in the past
rnd()   { mkdir -p "$(dirname "$SRC/$1")"; head -c "$2" /dev/urandom > "$SRC/$1"; }
DAY=86400; HOUR=3600

# --- the file tree --------------------------------------------------------------------------------------------
mkdir -p "$SRC"/notes/{journal,ideas,recipes,work} "$SRC"/projects/app/{src,docs} "$SRC"/projects/site "$SRC"/media/{photos,audio}
for n in groceries todo reading-list meeting-notes; do printf '# %s\n\n- first line\n' "$n" > "$SRC/notes/$n.md"; done
for n in alpha beta gamma delta epsilon; do printf '# idea %s\n\nSketch.\n' "$n" > "$SRC/notes/ideas/$n.md"; done
for n in pasta curry bread soup; do printf '# %s\n\n1. Do the thing.\n' "$n" > "$SRC/notes/recipes/$n.md"; done
for n in q1-plan roadmap retro; do printf '# %s\n\nDraft.\n' "$n" > "$SRC/notes/work/$n.md"; done
printf 'print("hello")\n' > "$SRC/projects/app/src/main.py"; printf 'def helper():\n    return 1\n' > "$SRC/projects/app/src/util.py"
printf '# demo app\n' > "$SRC/projects/app/README.md"; printf 'all:\n\t@echo ok\n' > "$SRC/projects/app/Makefile"
printf '<h1>demo site</h1>\n' > "$SRC/projects/site/index.html"
rnd media/photos/img-0001.jpg 400000; rnd media/photos/img-0002.jpg 650000; rnd media/audio/take-1.m4a 900000

bk() { # bk <repo> <plan-tag or ""> <seconds ago> <host or ""> <path>
  local args=(--quiet --time "$(ago "$3")" --tag created-by:macrest)
  [[ -n "$2" ]] && args+=(--tag "plan:$2")
  [[ -n "$4" ]] && args+=(--host "$4")
  restic -r "$DEMO/repos/$1" backup "${args[@]}" "$5"
}
for r in notes running archive scheduled; do restic -r "$DEMO/repos/$r" init --quiet; done

# --- archive: an old laptop's snapshots, foreign host, no plan tag --------------------------------------------
for age in 120 90 60 30; do
  echo "- archived edit $age" >> "$SRC/notes/todo.md"
  restic -r "$DEMO/repos/archive" backup --quiet --time "$(ago $(( age * DAY )))" --host old-laptop --tag archive "$SRC/notes"
done

# --- notes: daily snapshots (latest ~3h ago) plus a few from another machine -----------------------------------
for i in $(seq 13 -1 0); do
  echo "- edit $i" >> "$SRC/notes/todo.md"
  printf '# day %s\n\nWrote some things.\n' "$i" > "$SRC/notes/journal/day-$i.md"
  (( i % 4 == 0 )) && echo "tweak $i" >> "$SRC/notes/work/roadmap.md"
  bk notes demo-notes $(( i * DAY + 3 * HOUR )) "" "$SRC/notes"
done
for i in 9 5 2; do bk notes "" $(( i * DAY + 5 * HOUR )) demo-other-host "$SRC/notes"; done

# --- running: nightly media backups ---------------------------------------------------------------------------
for i in $(seq 5 -1 0); do
  rnd "media/photos/img-run-$i.jpg" $(( 200000 + i * 40000 ))
  bk running demo-running $(( i * DAY + 23 * HOUR )) "" "$SRC/media"
done
echo "Demo repositories ready in $DEMO/repos (password file: $DEMO/password)"
