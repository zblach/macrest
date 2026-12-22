# macrest handoff · 2026-12-21

## Resume here

The state-machine work is in `1d5f6fc`. Start with `git status --short` and review
the working changes to schedule control, destination replay, retention and cancellation. Preserve
unrelated edits. The older `docs/HANDOFF.md` contains private data and is already
in Git history. Resolve that before publishing. Git also tracks an old `macrest.app/`.

**The release DMG predates the state-machine work.** The latest source passed the
Tart build and tests. No new DMG was requested for the final passes.

Read the [state contract](LIFECYCLE.md#state-contract) first. It supersedes the
historical notes below it. [CLI.md](CLI.md) covers event payloads and status.
Use [BURRS.md](BURRS.md) as an earlier audit, checking each finding against the
current tree before acting.

## Completed checklist

- [x] Separate schedule obligations, execution, snapshot protection and maintenance.
  Coalesce missed slots, preserve verified coverage across outages, and keep manual
  cancellation from dismissing an unrelated scheduled request.
- [x] Record `snapshot_saved` before maintenance. Commit partial status and cleanup
  suspension together. Preserve saved snapshots after cancellation or interruption.
  Surface start, save and finish write failures.
- [x] Match progress by attempt UUID and PID. Observe worker exits, check process
  start times and reconcile interrupted attempts. Recheck identity before Stop.
- [x] Use system events and one-shot deadlines for scheduling. Refresh the app on
  activation, wake and volume changes. Scope snapshot refresh to the destination
  and discard cancelled responses.
- [x] Centralize next action, health, pause, waiting and action eligibility in
  `StatusInputs` and `PlanState`. Cache app projections until inputs change.
  Three consecutive partial snapshots raise an alert without halting the schedule.
- [x] Replay attempts, observations, retry reservations, cleanup, retention,
  privacy, prompts, scheduler status and drive availability incrementally.
  Keep targeted log, statistics and export reads. Intents still use a separate table.
- [x] Use typed phases and runner messages, stable warning identifiers, localized
  progress and English fallback strings. Preserve unknown diagnostics on replay.
- [x] Preserve listings and pending retention reviews separately per destination.
  Ignore stale answers and handle Stop arriving as a lock waiter registers.
- [x] Use append-only pause and resume events independently of automatic halts.
  The toolbar, sidebar menu and CLI use the same commands. Legacy disabled plans
  remain paused by default. Resume starts a new schedule without resetting failures.

## Verification

Use **Tart** for builds, tests and packaging. Read and edit source directly.
The project owner explicitly exempted macrest from the general devcontainer rule.
Use the `macrest-xcode` VM, a read-only checkout share, a fresh writable copy
inside the VM and disposable `HOME` and `MACREST_HOME` directories. Avoid real
credentials, repositories and the installed app.

- [x] Working tree passed `swift test` with 38 tests and a temporary mounted APFS
  fixture supplied through `MACREST_TEST_MOUNT`, plus `swift run selfcheck` with
  351 checks. The debug bundle passed strict signature verification with ad-hoc
  signing. English strings lint and `git diff --check` passed.
- [x] In Tart, a paused plan stayed paused after a manual restic backup. Concurrent
  pause commands wrote one event. The agent skipped a connected drive while paused
  and started one backup on explicit resume. The config stayed unchanged after ID
  migration. The bundle launched and stayed open during CLI changes.
- [x] On `1d5f6fc`, mounting APFS triggered one scheduled attempt, the event
  follower saw a successful check and the demo bundle launched. Malformed config
  returned 78. Repair, pause and resume worked. Three partial restic backups
  followed by a complete one left all four snapshots intact pending review.
- [x] With the replay changes, killing a check worker produced one interrupted
  finish. Regression tests cover incremental and cold replay after destination
  changes, stale review answers and cancellation during lock registration.

## Next checklist, in order

- [ ] Exercise the toolbar and sidebar pause controls visually. Compare
  sidebar, overview, menu, toast and CLI during retry, pause, drive rotation,
  cleanup cancellation and worker death. Verify a shared destination refreshes
  only its own snapshot browser.
- [ ] Compare incremental and cold replay across identity migration and restarts.
  Check for unnecessary per-render or per-plan reads before adding more caching.
- [ ] Review remaining audit items, especially runner credential boundaries,
  and lock probing. Routine pause and resume no longer write config. The state work did not close the
  entire security audit.
- [ ] Finish localization of remaining view copy and test a second locale,
  long strings and plural forms. English is the only shipped catalog.
- [ ] Review compiler warnings and signing before release. Ad-hoc signing can
  reset Full Disk Access. Stable signing and Touch ID were discussed only.
- [ ] When authorized, rerun verification, build with `scripts/build-app.sh`,
  package with `scripts/make-dmg.sh`, verify the mounted signature and checksum,
  then replace the alpha image and SHA-256 sidecar together.
