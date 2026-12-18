# macrest

A native macOS take on [Backrest](https://github.com/garethgeorge/backrest): a Time Machine–style layer over
[`restic`](https://restic.net). No server, no web UI. Backups run headless on a schedule; the app is an occasional
place to check on them, browse snapshots and restore.

> Status: early. The core (schedules, runner, history, snapshot browser, restore) works; the run lifecycle is being
> reworked. See [`docs/LIFECYCLE.md`](docs/LIFECYCLE.md) for what is built and what is designed.

## How it works

Backups never depend on the UI.

- **launchd owns the clock.** One LaunchAgent per plan (`~/Library/LaunchAgents/io.github.zblach.macrest.plan.<id>.plist`,
  `StartCalendarInterval` / `StartInterval`). A calendar job missed during sleep runs once on wake.
- **`macrest-run run <plan>`** (inside `macrest.app/Contents/MacOS/`) is what launchd runs. It takes a per-plan `flock`,
  runs restic, prunes per retention, records the result and shows a Time Machine–style toast (no Dock icon, no window).
- **`macrest.app`** is the management and status layer: plan editor, snapshot browser, restore, run history with logs,
  per-plan status, menu-bar status. "Back Up Now" is `launchctl kickstart`; Stop is SIGTERM to the runner. Closing or
  crashing the app never affects a backup.
- **No polling.** `history.sqlite` (run history and logs, WAL; writers post a distributed notification),
  `run/<plan>.json` (live progress, atomically replaced, watched with kqueue) and `run/<plan>.lock`. Freshness uses
  one-shot deadline timers and wake notifications.
- **One plan, one repository.** A plan holds what to back up, the destination, how secrets are found, the schedule and
  retention. To back up to two destinations, make two plans. "Restore only" is a plan that keeps a destination but never
  runs (open an old repository, or stop backing up and keep it restorable).
- **Secrets stay out of macrest's environment.** A secret comes from: typed into macrest (its own Keychain item), an existing
  Keychain item (read via `security`), a command (e.g. `op read …`, `pass`, `vault`), or a file. Referenced passwords are
  given to restic via `RESTIC_PASSWORD_COMMAND` / `RESTIC_PASSWORD_FILE`. Cloud credentials (`B2_ACCOUNT_ID` …) use the same sources.
- **Overdue comes from the repository.** A plan is overdue when no snapshot from this machine carrying the plan's tags is
  newer than its window, whoever made the snapshot. Evaluated on launch, after a run and on wake.
- **restic does the rest:** backends, encryption, dedup, locking (`--retry-lock 10m`), retention, restore.

Data lives in `~/Library/Application Support/macrest/` (`config.json`, `history.sqlite`, `run/`, `logs/<plan>.log` for launchd stderr).

## Build

Requires Xcode (SwiftUI macros), macOS 14+, restic 0.16+ (Homebrew's is found automatically; one can also be bundled).

```
swift build                   # all targets
swift run selfcheck           # framework-free checks, incl. an end-to-end run against a fake restic
scripts/build-app.sh          # -> build/macrest.app (ad-hoc signed)
cp -R build/macrest.app /Applications/ && open /Applications/macrest.app
```

Launch the app once to install the schedules. To back up protected folders, grant Full Disk Access to
`/Applications/macrest.app/Contents/MacOS/macrest-run`; ad-hoc re-signing resets the grant.

## Try it without touching real backups

```
scripts/dev-demo.sh           # build, test, install, seed demo data, launch against it
```

This seeds a fake world (`demo-*` plans with healthy, failed, flaky, scheduled, running and restore-only states, plus
real local restic repositories with back-dated snapshots) in `/tmp/macrest-demo`. The app is launched with
`MACREST_HOME` set, which makes it skip launchd entirely, so demo plans can never replace or remove a real schedule.
Needs `restic` on your PATH for the snapshot data; without it the plans still show, with errors on the Snapshots tab.

## Docs

- [`docs/LIFECYCLE.md`](docs/LIFECYCLE.md): the run state machine, events, phases, warnings, retries, reconcile, what the UI shows, and implementation status.
- [`docs/DECISIONS.md`](docs/DECISIONS.md): design decisions, what was rejected and why, and open items. Append, don't rewrite.

## Not yet

Hooks, retries with failure classification, preconditions (mount, AC power, network), a pre-start countdown toast,
a native sleep assertion (today `caffeinate`), other notifiers, importing a Backrest config. Distribution needs Developer ID
signing and notarisation, a bundled pinned restic, and a licence (Backrest is GPLv3; no code was copied).
