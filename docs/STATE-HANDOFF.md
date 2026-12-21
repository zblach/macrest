# macrest handoff · 2026-12-21

## Resume here

The verified changes are in the **uncommitted working tree** over `a20af6c`. Start with
`git status --short`. Review untracked Swift files and `Resources/en.lproj/` alongside
the diff. Preserve unrelated edits. The older `docs/HANDOFF.md` contains private data.
Keep it out of public commits and review the audit notes separately.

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

## Verification

Use **Tart** for builds, tests and packaging. Read and edit source directly.
The project owner explicitly exempted macrest from the general devcontainer rule.
Use the `macrest-xcode` VM, a read-only checkout share, a fresh writable copy
inside the VM and disposable `HOME` and `MACREST_HOME` directories. Avoid real
credentials, repositories and the installed app.

- [x] Final tree passed `swift test` with 35 tests and a temporary mounted APFS
  fixture supplied through `MACREST_TEST_MOUNT`, plus `swift run selfcheck` with
  346 checks. `swift build --product macrest`, English strings lint and
  `git diff --check` passed.
- [x] Earlier Tart smoke tests confirmed one scheduled request on mount, a check
  worker completion reaching the event follower, and a signed app bundle launching
  with demo data. Repeat these after the final query changes. Launch the bundled
  app for UI testing. The bare debug executable aborted without a bundle.

## Next checklist, in order

- [ ] Repeat the agent and bundled-demo smoke tests on the final checkout. Compare
  sidebar, overview, menu, toast and CLI during retry, pause, drive rotation,
  cleanup cancellation and worker death. Verify a shared destination refreshes
  only its own snapshot browser.
- [ ] Exercise repeated partial backups and recovery with a disposable real restic
  repository. Check that a complete backup clears the warning and allows retention
  review. Test a missing or malformed config followed by repair.
- [ ] Compare incremental and cold replay across destination changes, stale
  retention answers, identity migration and restarts. Check for unnecessary
  per-render or per-plan reads before adding more caching.
- [ ] Review remaining audit items, especially runner credential boundaries,
  concurrent config writes and lock probing. The state work did not close the
  entire security audit.
- [ ] Finish localization of remaining view copy and test a second locale,
  long strings and plural forms. English is the only shipped catalog.
- [ ] Review compiler warnings and signing before release. Ad-hoc signing can
  reset Full Disk Access. Stable signing and Touch ID were discussed only.
- [ ] When authorized, rerun verification, build with `scripts/build-app.sh`,
  package with `scripts/make-dmg.sh`, verify the mounted signature and checksum,
  then replace the alpha image and SHA-256 sidecar together.
