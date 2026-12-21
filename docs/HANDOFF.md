# Handoff (2026-12-20)

Private working note: it names your own plans. Leave it out of the public push, or delete it first.

## State
- Last commit: `a20af6c Added licensing, decoupled runner`. It already has LICENSE, the workflows, scripts, README, docs/images.
- Uncommitted, on top of it (33 files, `git status --short`): time-left rules, restic version per run, UUID ids (37),
  retention guard (38), docs. New files: `Sources/MacrestCore/StableIdentity.swift`, `Sources/MacrestCore/RetentionGuard.swift`,
  this one. Commit with `git add -A`.
- selfcheck 348/348, 0 warnings. Old-config conversion, a rename, and hold → confirm were also run with real restic in the VM.
- `macrest.app/` (old binaries) is still tracked: `git rm -r --cached macrest.app`.

## Build and test
- Never on the host. tart VM `macrest-xcode` (Cirrus Labs' Xcode image, its default login). Start it with:
  `tart run macrest-xcode --no-graphics --dir=macrest:$HOME/Workspace/macrest:ro`
- Run things with `tart exec macrest-xcode bash -lc '…'`. The repo is read-only at `/Volumes/My Shared Files/macrest`; the
  working copy is `~/macrest`. Sync with `rsync -rlpc --delete` per folder (`-c`: the share reports stale times).
- `swift build` (incremental), `swift run selfcheck` once per change, `swift test` when Core changes.
- `scripts/dev-demo.sh` installs the app with demo data; it's slow, so for a quick look use `CONFIG=debug scripts/build-app.sh`
  and `macrest-run seed-demo <dir>`. Send seed-demo's output to a file: its fake backup holds a pipe open.
- `scripts/screenshots.sh [target…]`, always light and dark. Hooks: `MACREST_HOME`, `_SELECT`, `_LEGEND`, `_APPEARANCE`,
  `_EDIT`, `_ASK`, `_REVIEW`, `_CLEAN`.
- `scripts/build-app.sh` stamps the commit (`GIT_COMMIT` overrides it; the VM copy has no .git). `scripts/make-dmg.sh` refuses a
  dirty build. Sign on the host with "macrest local signing": macrest-run first (`--identifier io.github.zblach.macrest.run`),
  then the app, then the image.

## Architecture
- `docs/DECISIONS.md` (1–38) has the why; `docs/CLI.md` is the stable read interface.
- MacrestCore: `Status` (what to show) and `Commands` (what can be asked for). The app only renders; selfcheck fails if its
  sources touch SQLite, run files, processes, the Keychain or restic (35).
- macrest-run does the work and is the only writer of `history.sqlite`: append-only `intents` and `events`, triggers (33).
- One background item (SMAppService) runs `macrest-run tick` every minute and starts what is due (20).
- Plans and repositories are keyed by UUID; names are labels (37). Per-repository locks stay on the location, on purpose.
- Every retention is a dry run first; unusual removals wait for a person (38).

## To ship 0.1.0, in order (yours to do)
1. Commit (signed through Secretive; Claude can't sign from Remote Control).
2. Before any push, decide on the author address `zblach@M5.local` in history; changing it means a rewrite.
3. Build a fresh DMG from the clean commit.
4. The gate, on your Mac: an overnight scheduled B2 run, one restore from B2, one run of the ZFS/anylinuxfs plan.
5. `gh repo create macrest --public --source . --push`
6. `scripts/export-signing-identity.sh`, then the two `gh secret set` lines it prints (`MACREST_SIGNING_P12`,
   `MACREST_SIGNING_P12_PASSWORD`), then delete the exported file.
7. Fill in `<owner>` in README.md and commit.
8. `git tag v0.1.0 && git push origin v0.1.0`. This is the release workflow's first real run.

## Gotchas
- The first launch converts history (old tables kept as `*_legacy`), gives everything ids (old config kept as
  `config-before-ids.json`), registers one Login Item, and removes the old `io.github.zblach.macrest.plan.*`/`.cleanup.*` agents.
- `build/macrest-0.1.0.dmg` is stale: it predates write-once history. Don't send it to anyone.
- Turn on the macOS home preset in br-restic-laptop's Options; existing plans don't get it automatically.
- br-restic-laptop's first removal after conversion is held for review, however small. backup.sh snapshots are never in scope.
- A setup command that needs root needs a `NOPASSWD` sudoers rule for that exact command; macrest never asks for a password.

## Parked
Executor audit (`docs/BURRS.md`, not started), adopting other hosts' snapshots, one Keychain item per repository, stalled-run
detector, overrun projection, power/network preconditions, notarisation.
