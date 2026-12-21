# Burrs (audit, 2026-12-21)

Read-only audit of MacrestCore, macrest-run and the app at `a20af6c` + the uncommitted tree. Threat model: a
same-user process that should not get repository secrets or delete snapshots (the point of DECISIONS 24's scoped
Keychain access), plus plain bugs. Ranked by severity. Not verified by running anything.

## High

1. **`macrest-run restic` is a confused deputy.** Caller controls the whole environment.
   - `Secrets.swift:180` → `Restic.locate` (`Restic.swift:251`) honours `MACREST_RESTIC`: any binary receives
     `RESTIC_PASSWORD` resolved from macrest's Keychain slots, no prompt.
   - `MACREST_REPO_JSON` can name any `.keychain(service, account)` or `.command` source (`Secrets.swift:93`, no
     `readSlots` gate): reads any item macrest-run was ever "Always Allow"ed.
   - Every restic verb passes (`key add/remove/passwd`, `forget --prune`, `copy`, `migrate`): persistent repo key for
     an attacker, or deletion that bypasses RetentionGuard (38).
   - Fix: ignore `MACREST_RESTIC` outside tests; unsaved repos get typed values only (no Keychain/command sources);
     verb allowlist (snapshots, ls, find, stats, diff, dump, restore, cat config, check w/o repair); env allowlist
     (drop `DYLD_*`, `RESTIC_*`, `MACREST_*`); verify caller's signature (parent audit token +
     `SecCodeCheckValidity` against the app's designated requirement).
2. ✅ *Fixed (`--options runtime`; verified adhoc,runtime).* **No hardened runtime** (`scripts/build-app.sh:72-74`, no `--options runtime`). `DYLD_INSERT_LIBRARIES` puts
   foreign code inside the Keychain-trusted macrest-run. Fix: `--options runtime` on macrest-run, app, bundled restic.
3. ✅ *Fixed: file left in place, `loadError` with JSON path, runner exits 78 with one alert per file version.* **An unreadable config is moved aside on load** (`Store.swift:43-52`). The next process (any reader: CLI,
   broker, tick) finds no file → `Config()` with `loadFailed == false` → can save an empty config and sync away
   every plan. Also deletes the previous `.bak`. Fix: never mutate on load; leave the file, set `loadFailed`,
   copy to a timestamped `.bak`.
4. ✅ *Fixed: removing every snapshot is held.* **Retention can empty a plan without holding** (`RetentionGuard.swift:37`). `3 > max(3, 0.6)` is false: removing
   3 of 3 (or 3 of 4) goes through. Fix: always hold when the keep set would be empty, or when fewer than N would
   remain.
5. ◐ *Narrowed: no backup/forget attempts; retention answers only for the waiting preview. Rest: see broker plan.* **`macrest-run record` takes forged decisions** (`main.swift:46-57`, `History.swift:40`). Any process can append
   `retention_decision: confirm` (cleanup starts at once) or a fake `attempt_finished: ok` (masks failures,
   halts, overdue). DECISIONS 33 says record accepts three types; code accepts seven. Fix: same caller check as #1;
   retention answers through a dedicated verb that re-reads the preview; refuse backup-kind attempts from record.

## Medium

6. **Typed secrets travel in env and leak to hooks.** The app passes `MACREST_STORED_JSON` (plaintext) in the
   environment (`Secrets.swift:155-161`, readable by same uid via `KERN_PROCARGS2`); test-repo/init-repo then run
   setup with `ProcessInfo.environment` (`Preflight.swift:26`), so the hook and any daemon it leaves (anylinuxfs)
   hold them. Fix: JSON on stdin; hooks get an allowlisted env.
7. ✅ *Fixed via `SpawnedProcess.capture` (whole process group).* **`Shell.capture` timeout doesn't work** (`Secrets.swift:5-30`). `terminate()` hits `/bin/sh` only; a grandchild
   (`op read`) keeps stdout open, `readDataToEndOfFile` blocks forever with plan and repo locks held. Fix: use
   `SpawnedProcess` with `newProcessGroup` + `stop()`.
8. **History writes fail silently** (`History.swift:166-186`). `sqlite3_step` result ignored, no transaction, and
   every append reopens the DB (schema + legacy check + chmod; `log_chunk` every 10 s). A lost `attempt_finished`
   or `retention_applied` skews health or re-holds. Fix: check `SQLITE_DONE`, `BEGIN IMMEDIATE` per batch, one
   connection per process, fail loudly.
9. **`RunLock.isHeld` probes by taking the lock** (`RunSupport.swift:16-23`). A run starting during the probe gets
   nil from `tryAcquire` → claimed slot, no attempt, no record. Called from status reads (`History.swift:452`),
   tick, StableIdentity. Fix: `tryAcquire` retries ~1 s, or probe without acquiring.
10. **config.json read-modify-write without a lock** between app (`Commands.swift:143-242`) and runner
    (`main.swift:103-110`, `StableIdentity.swift:113`): lost updates. Fix: flock `run/config.lock` around
    load-modify-save (StableIdentity already has the pattern).
11. ✅ *Fixed (`--` for paths, forget ids, df, ssh -G).* **Option injection into restic**: `a += plan.paths` (`Restic.swift:416`) and forget ids (`:397`) without `--`.
    A path starting with `-` is a flag. Fix: insert `"--"`.

## Low

12. `stop()` signals `-pid` after the leader is reaped (`Spawn.swift:104-113`): pgid reuse could hit an unrelated
    group 10-20 s later. Signal the group only while the leader is unreaped, or check `getpgid`.
13. stdin writer (`Spawn.swift:80-82`): a child that exits early → EPIPE; `FileHandle.write` raises (crash) unless
    SIGPIPE/exceptions are handled. Not verified.
14. Unbounded buffers: `PipeLines` pending line (`Spawn.swift:141`), `Restic.collect` stdout (`Restic.swift:307`).
    A huge or hostile repo listing exhausts memory.
15. `run <arg>` takes the lock before validating the plan (`Runner.swift:124`, `main.swift:12` passes unknown
    strings through): `run ../../x` creates files outside `run/`. Validate UUID first.
16. ✅ *Fixed.* `ssh -G` gets the URI host without `--` (`Preflight.swift:136-139`): `-F…` option injection (no connect, so
    limited).
17. Scrubber: non-credential-named values under 8 chars stay; no base64 form (basic auth); `Scrubber.current` is a
    `nonisolated(unsafe)` global (`Secrets.swift:237, 245-249`).
18. `logs/*.log` from `launchSelf` (`main.swift:95`) append forever; not rotated, not scrubbed unless the printed
    line was.
19. History is append-only against bugs, not writers (`DROP TRIGGER`); retention approvals trust it. A `prev_hash`
    column would make it tamper-evident.
20. `writePrivate` chmods after an atomic write (umask window); support dir default perms (`Store.swift:18, 37-40`).
    No secrets in config, so cosmetic.
21. ✅ *Fixed (10 s deadline).* `Restic.version` holds a lock while running a child with no timeout (`Restic.swift:225-241`).
22. Write lock keyed on location hash (`Halt.swift:129`): one repo via two URIs = two locks. restic's own lock backs it.
23. `seed-demo` ships in the release runner (`main.swift:15`).

## Executor audit (hand-rolled pieces)

| Piece | Where | Lines |
|---|---|---|
| `SpawnedProcess` (posix_spawn, disclaim, pgroup stop) | Spawn.swift:9-124 | 116 |
| `PipeLines` reader thread | Spawn.swift:126-153 | 28 |
| `Hook.run` (temp-file output, timeout, group kill) | Preflight.swift:12-78 | 67 |
| `RepoUse` shared setup/teardown refcount (flock) | Preflight.swift:305-362 | 58 |
| `RunLock` | RunSupport.swift:3-24 | 22 |
| `RepoWriteLock` (poll 1 s, 3 h) | Halt.swift:124-157 | 34 |
| `RunFiles` + kqueue `Watcher` | RunSupport.swift:26-114 | 89 |
| `Shell.capture` (Process) | Secrets.swift:3-31 | 29 |
| `ResticBroker` (execve) | Secrets.swift:150-203 | 54 |
| `Scrubber` | Secrets.swift:227-310 | 84 |
| SQLite layer, raw C API | History.swift | 611 |
| Scheduler + `launchctl` wrapper | Scheduler.swift | 182 |
| Executor core subtotal (spawn, pipes, hooks, locks, shell, broker) | | ~410 |

Five process launchers: `SpawnedProcess`, plus `Process` in `Shell.capture`, `Restic.version`,
`Preconditions.mountPoint`, `Scheduler.launchctl`. Only `SpawnedProcess` handles groups, signal masks and fd
hygiene. Done 2026-12-21: all four go through `SpawnedProcess.capture` (only DemoSeed keeps `Process`). selfcheck 354/354, swift test 10/10. Four flock lock types with three different
wait styles (NB fail, NB poll loop, blocking); one `FileLock` helper (try / wait-with-deadline / cancel) would
replace ~100 lines and fix #9.

## Plan for #1 (broker), with a future macrest-cli in mind
No caller authentication: a CLI runs from Terminal, so a code-signature check of the caller fails on day one. Shrink
what any caller can ask for instead:
- Repository by saved id only; no repository JSON in the environment, so no arbitrary Keychain item or `$cmd` source.
- restic binary from config only; `MACREST_RESTIC` honoured in tests only.
- Passthrough for read verbs only: snapshots, ls, find, stats, diff, dump, restore, cat config, check without repair.
- Destructive work as macrest verbs: forget through RetentionGuard, unlock. Never `key`.
- Child environment from an allowlist (no `DYLD_*`, `RESTIC_*`, `MACREST_*`).
- test-repo / init-repo take typed values on stdin, not env (fixes #6).
App and CLI then share one verb surface (CLI.md). Residual: anything running as the user can read backups, as from
Terminal; it can't take secrets or delete snapshots. Not built.
