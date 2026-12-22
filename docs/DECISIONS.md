# Design decisions

Newest last. Each entry: what we decided, why, and what we rejected. Append; don't rewrite history.
If a decision is reversed, add a new entry that says so and link the old one.

## 1. Native macOS app around restic, not a port of Backrest
macrest drives the `restic` binary and keeps no server. Backrest is the inspiration (plans, retention, snapshot
browser) but no code is copied; Backrest is GPLv3, so the licence of macrest is still to be chosen before the first push.
Rejected: reimplementing restic's repository format; embedding a web UI.

## 2. launchd, not cron, and backups do not depend on the UI
One LaunchAgent per plan (`io.github.zblach.macrest.plan.<id>`) runs `macrest-run run <id>` directly.
The UI is an occasional management/status layer (think "Time Machine replacement"); it observes and can
kickstart or SIGTERM, nothing more. Disabled plans keep an agent without a schedule so Back Up Now works.
Per-plan user plists cannot use `SMAppService.agent`; backups only run while the user is logged in.

## 3. Event-driven, not polling, where an event source exists
The standing rule: no timer-based polling loops where inotify/kqueue-style sources exist. Calendar one-shots are
fine, and where no event source exists (e.g. network reachability on macOS) polling is acceptable.
Applied: file watchers for status; one-shot deadline timers plus wake notifications for freshness and overrun alerts.

## 4. Bundle ID `io.github.zblach.macrest`
`zbla.ch` is a private domain and is not given out. The ID lives in `Identity.bundleID` and must be kept in sync
with `scripts/build-app.sh` (Info.plist), selfcheck, tests and the README.

## 5. Repository is embedded in the plan (no separate repo entity)
Considered a first-class repo with M:N plans. Rejected as over-engineering: two plans to one destination just
duplicate the destination. A repo's identity is `Repo.key` (hash of the normalised URI), which keys the Keychain
slots and the snapshot cache, so duplicated plans share typed secrets. Concurrency between plans on one repo
relies on restic's own locking (`--retry-lock 10m`). "Restore only" is a plan with no sources, and a flat list in the UI.

## 6. Secrets are references, not copies
Sources: typed value (macrest Keychain item), existing Keychain item, command, file. Referenced passwords go to
restic through `RESTIC_PASSWORD_COMMAND` / `RESTIC_PASSWORD_FILE`, so they never enter macrest's environment.
Backends (1Password, Bitwarden, Vault...) are command templates, not new enum cases. One shared editor component
serves the repo password and every environment credential. The Keychain source has an item picker that reads only
service/account names. Rejected: a custom text syntax in the UI (kept in core as `EnvSpec`, to be removed).

## 7. Health comes from the repository (amended by 26: from the execution log, which records what the repository showed)
A plan is overdue when the repository has no snapshot from this install's hosts (see 19) carrying the plan's tags within a window
derived from the schedule (override: "Warn after"). "Extra tags" lets a plan adopt pre-macrest snapshots.
This catches backups that silently stopped running, which a last-run record cannot. Not yet decided: pruning of
adopted snapshots (forget is scoped to `plan:<id>` and this install's hosts, grouped by tags).

## 8. Schedules are few and named
Hourly (a stable random minute within +-8 of the hour, hidden from the UI, to avoid thundering herds), Daily with
chosen weekdays (replaces "weekly"), Monthly, Every N hours (N divides 24, from a start time). All are
StartCalendarInterval slots; StartInterval is not used, because it has no wall-clock slot to catch up after sleep.
Default time 03:30, outside DST transition hours. Legacy `weekly` decodes as daily.
Retention is a strategy first (keep everything / recent 30 / balanced / Time Machine style), custom counts only on request.
Exclusions are either inline patterns or exclude files, never both.

## 9. One run per plan; overruns are announced
Debounce is a per-plan flock, so a tick that finds the plan running is skipped (logged to stderr). A run that
outlasts the schedule period posts one notification. Not debounced per destination: restic handles that.

## 10. History in SQLite, not JSONL
`events.jsonl` was append-only with flock-guarded compaction and unbounded growth. History moves to
`history.sqlite` (system libsqlite3, WAL), which also holds each run's log text, so there is no second store of
per-run files. Pruning by count and age keeps the latest failure and success per plan. Writers are the runner and the UI;
readers are notified by a `DistributedNotificationCenter` post (libnotify is not importable from SwiftPM here), not by watching the file. See the implementation notes in
`Sources/MacrestCore/History.swift`.

## 11. Demo fixture for UI work
`macrest-run seed-demo <dir>` writes (all names deliberately fake, prefixed `demo-`, never mirroring real plans or hosts) a config and a history full of healthy, failed, "retried", flaky, skipped, partial,
overrunning and interrupted runs. Run the app against it with `MACREST_HOME=<dir>`. A custom `MACREST_HOME` disables
launchd syncing entirely, so demo plans can never replace or remove real agents. Retries in the fixture are simulated
as consecutive runs whose message starts "Attempt n of m"; the real retry design (entry 'Open') may differ, so treat the
fixture as a UI aid, not a spec.

The fixture also covers two states that need no failure: `demo-scheduled` (enabled, never run: the blue card) and
`demo-running` (a detached `sleep` stands in for the runner so its pid is live; the card shows orange with progress).
Stop on that plan kills the `sleep`, after which the run reads as interrupted, which is the real crash path. Its pid
is dead after the sleep exits (4 h) or a reboot; re-seed to refresh. The fixture's `demo-nas` password command uses a
stub `op` inside the demo dir, never the real 1Password CLI.

Update: the local-path demo plans (`demo-notes`, `demo-running`, `demo-scheduled`, restore-only `demo-archive`) point at
real restic repositories built by `scripts/demo-repos.sh` (password file, back-dated snapshots via `restic backup --time`,
two hosts, plan tags). The Snapshots tab and the browser therefore show real data. `demo-cloud`, `demo-usb` and `demo-nas`
stay unreachable on purpose: they are the failure demos.

## 12. Sidebar: flat list, no folders
The sidebar is a flat list of backups under a non-collapsible "Backups" header (`Section.collapsible(false)`).
Folder hierarchies are rejected as overkill: drag/drop, expand state, selection in collapsed groups and failure rollups
for a list that typically has two to five items. If the list outgrows that (more than ~8 plans), add an optional
single-level `group: String?` on `Plan`, rendered as one sidebar `Section` per group, set from Advanced. No nesting.

## 13. Run lifecycle: events, a view, an explicit state machine (events and the computed view built, see 33; stalled not built)
Today `runs` has one row per run, written at start and overwritten at finish. That cannot represent a run that never
started, a failure after success, retries, or an interrupted long run. Design:

- **Run created at scheduling time** and carried through to the end:
  `scheduled(fire_at, reason) -> preamble -> execution -> postamble -> outcome`. `scheduled` covers calendar ticks,
  retry backoff, postponed runs, countdowns and waiting-for-mount. Terminal for the pre-fire stage: `superseded`
  (plan edited/disabled/deleted) and `missed` (fire_at passed, nothing fired). A plan has at most one pending
  scheduled run. The runner tolerates a missing row by creating the run directly at `started`.
- **Phases** (`phase_entered` events): preamble = lock, validate, preconditions, resolve secrets; execution = restic
  backup; postamble = forget/prune, check, notify. Failure meaning depends on the phase: preamble or execution
  failure fails the run; postamble failure leaves the run succeeded and adds a warning.
- **Outcomes** (terminal, absorbing): `succeeded`, `failed`, `cancelled`, `interrupted`. Enforced by a partial unique
  index (one terminal event per run). A late terminal event is stored as an `anomaly` and never changes state.
  `record(event)` runs in one IMMEDIATE transaction through a pure, table-testable `next(state, event)`.
- **Warnings are data, not state**: a list of (step, message) on a run. Unreadable files (restic exit 3) and a failed
  prune are warnings on a succeeded run (green with a glyph). Repeats escalate at plan-health level, not run level
  (e.g. 3 consecutive failed prunes turn plan health red). No `partial` status.
- **Storage**: append-only `run_events(seq, run_id, at, kind, detail)`; `runs` becomes a VIEW over it (status = the
  terminal event, else running); logs live in `run_logs(run_id, log)`. Replaying events must reproduce the view.
- **reconcile()** (app launch, wake, next runner tick; idempotent): a `running` run whose lock is free gets an
  `interrupted` event; a `scheduled` run past fire_at becomes `missed`, diagnosed from `launchctl print` (asleep vs
  agent not loaded vs binary missing at the plist path). Liveness comes from the kernel-released flock and pid, so
  there are no heartbeats and no polling.
- **A later `check` that finds corruption is a repository fact**, recorded as its own run and surfaced as repo health.
  It never retroactively fails the backup run of that day.
- **Retries**: each attempt is its own run, linked by `group_id`; `retry_scheduled` points at the successor. Failures
  are classified transient (retry) or permanent (do not). Preamble failures dedupe on a signature
  (plan + phase + reason): notify once, stay red until a run gets past that point.
- **Preflight**: `macrest-run preflight <plan>` runs the preamble without restic. The app runs it on save and at
  launch, so a 3 AM failure becomes a 2 PM warning and Keychain prompts appear while someone is present.
- **Colors**: scheduled (blue), executing in any phase with a phase label (orange), succeeded (green, warning
  glyph if any), failed with no retry left (red), cancelled or paused (gray), overdue (yellow), missed (gray/yellow).
  A failed attempt with a retry pending is blue ("Retry at 10:40, attempt 2 of 3").
- **Restic only.** An executor abstraction for rsync or other tools was considered and rejected: restic gives
  snapshots, freshness ground truth, retention and restore, which are most of the product, and users are better
  served by restic anyway. The lifecycle code should still not mention restic, as hygiene, not as a goal.
- Pre-release, so the old `runs` table is dropped, not migrated. The demo fixture is rewritten to emit events.

## 14. Retry window, suspension, `skipped`, and what "missed" means
- **Retry window = min(24 h, schedule period)**, delays 10 min / 30 min / 2 h / 6 h inside it. An hourly plan never retries
  past its own next tick; a daily plan can retry for a day. The next calendar tick supersedes a pending retry.
- **Warning escalation threshold is 3** consecutive occurrences of the same warning (plan health turns red).
- **`skipped` is a terminal outcome**: the runner fired and chose not to run (suspended, precondition unmet such as an
  unmounted destination or a metered network, overlap). It is not a failure and never alerts. This replaces "unmounted
  destination is a failure".
- **Suspension**: a global, expiring "pause backups" switch (`suspendedUntil` in config), checked in the preamble so
  launchd keeps firing and nothing is unloaded. Suspended ticks are `skipped`; overdue is not alarmed while suspended; on
  resume, overdue plans get a catch-up run at now. Distinct from a plan's own `enabled` flag.
- **`missed` is recorded and never alerts**. Only `overdue` (about the data) is an alarm. `missed`, `skipped` and `failed` are
  causes folded into the overdue detail line. A missed tick is not overdue when the window tolerates it (an hourly 3 h
  window absorbs two) or a later run produced a snapshot; overdue can occur without any missed tick (all ticks failed).
- **Catch-up is not a mechanism**, just the choice of the next scheduled run's `fire_at` (next occurrence, or now when overdue).
- **The next scheduled run is written when a run starts**, not when it ends, so overruns keep their next tick on record.

## 15. Everything is a delay: intents and attempts (supersedes parts of 13 and 14; intents built, see 33)
`missed`, `skipped`, `superseded`, retry and catch-up were five names for one fact: a backup that was meant to happen
has not happened yet. Replaced by one model:
- A plan has one nullable value, **`due_since`** (the oldest unsatisfied planned time): set by a tick when null, cleared by a
  success, by a matching snapshot in the repository, or by disabling/deleting the plan. Ticks coalesce into it. It is a value
  with four rules, not a second state machine.
- A run is an **attempt** at satisfying the intent, ending `succeeded`, `failed`, `cancelled` or `interrupted`. A
  non-success carries a **reason** and a **class** (transient, permanent, deliberate). A skip is a `cancelled` attempt with a
  deliberate reason; there is no `skipped`, `missed` or `superseded` state, and no catch-up mechanism (the open intent
  simply gets an attempt at the next opportunity, e.g. on resume).
- **Delay** = now - `due_since`. Colour, wording and alerting derive from the delay, the reason and the plan's window:
  blue on time, yellow delayed within the window, red beyond it or on a permanent reason, gray when suspended or paused.
  Overdue stays the only alarm.
- The repository remains ground truth: a matching snapshot satisfies the intent (manual runs, other machines, adopted history).
- Unchanged from 13 and 14: phases and their failure meaning, warnings as data (threshold 3), checks as separate runs,
  events plus views with the unique-terminal index, reconcile, suspension (a deliberate reason), preflight, retry window
  min(24 h, period) with delays 10 min / 30 min / 2 h / 6 h, next tick recorded when an attempt starts.
Rejected: separate states for each cause of lateness; a catch-up policy as its own concept.
See `docs/LIFECYCLE.md`.

## 16. Wanted, happened, computed (refines 13 and 15; built, see 33)
Three layers, each with one job: **intents** (what we wanted: immutable "a backup was due at T"), **events** (what happened:
append-only, including attempts, outcomes and observations such as "the repository shows a snapshot"), and **computed state**
(whether an intent is satisfied, how late, the reason, the colour), derived from the two and never stored. An intent is
closed by an event (`intent_satisfied`, `intent_dropped`), not by editing it, so there is one source of truth. Ticks open an
intent only when the plan has no unsatisfied one (checked in the writing transaction). `reconcile()` compares wanted with
observed and appends the missing observations. Closed intents give lateness history for free.
Rejected: a mutable `status` on intents (two sources of truth); dropping the event table; deriving everything with no
intents table (loses lateness history). Replaces the "one nullable `due_since` value" wording in entry 15.

## 17. The database is a write-once log (built, see 33)
No row is ever updated. `intents`, `run_events` and `run_log` (log text as append-only chunks, so a crashed run keeps what it
printed) only receive inserts; a run's status and an intent's lateness are views. This replaces today's upserted `runs` row
(pre-release, so the old table is dropped, not migrated). The database enforces it: `BEFORE UPDATE` triggers abort on every
table and `BEFORE DELETE` aborts unless the retention prune has set a connection-local flag. The prune removes whole old
runs and intents (keeping the latest success and failure per plan); it is the only destructive operation and never edits a
fact. Mutable things stay out of the database: plans and settings live in `config.json`. Optional later: suspend/resume as
events, so the log also shows when backups were paused.
Principle: persisted state is exactly two things. `config.json` holds what the user or UI asked for (validated, mutable);
`history.sqlite` holds facts (write-once). Anything else is ephemeral (live status files, locks) or derived and
regenerable (LaunchAgent plists, caches). Persisted state beyond that only causes trouble.
Rejected: updating a run row's status or log in place; tracking an intent's status on the intent.

## 18. Restores, checks and forgets run in the worker, with a preflight inspect step (designed, not built)
Long operations started from the UI (restore, check, forget) are intents of those kinds, picked up by `macrest-run work`
under launchd, with the same lock, live status file, events, log chunks and notifications as backups. The app then owns no
long-running restic child processes, so quitting or crashing it never kills a restore, and reopening it shows progress and
Stop. Test Connection, Initialize and the snapshot listing stay in the app (short, interactive, may need a Keychain prompt).
- **Preflight runs in the worker, at the "inspect" step of the Restore sheet**: file list, count and size, free space,
  would-overwrite list, and a write probe on the target. Privacy (TCC) grants attach to the executable that touches the
  folder, so only the worker's probe surfaces the prompt that the real run would hit, while the user is looking at the
  sheet. The same applies to backups: preflight reads each source path from the runner so access problems appear on save.
- **Manual intents are not automatic**: one attempt, no backoff, no overdue window; a failure stays failed and notifies;
  retrying is the user's decision. Completion or failure raises a toast.
- To verify on a real machine: that the privacy prompt is attributed to `macrest-run` when launched by launchd.

## 19. Host name is the install's identity, not the network's
The machine hostname moves with DHCP/DNS; a change would make every plan "overdue" and split restic's forget groups
(default `host,paths`) into groups that never age out. So the install picks a name once (Bonjour `LocalHostName`, which
is already the short form, else a random `mac-xxxxxx`) and keeps it in `identity.json` for its lifetime. Every backup passes
`--host <name>`; freshness and the Snapshots filter match `name` plus `knownHosts` (the pre-pin machine hostname, and
every earlier name after a rename in Settings). Forget runs with `--host` for each of those and as one group (`--group-by ''` since 37), so
hostname history and paths edits stay one retention group. Nothing resolves this name; it is only snapshot metadata.
Also from the same review: every run holds an idle-sleep assertion until it ends (no setting; lid close still sleeps); agents are
only synced from an app in /Applications or ~/Applications (never a translocated or build copy); sync defers an
agent reload while that plan's backup holds its run lock, because `bootout` would kill it.

## 20. launchd is the daemon; the runner decides; the app presents
Rule: **decouple UI from function.** Nothing that makes backups happen may depend on a UI process.
- **One background item is the durable clock** (amended for 0.1.0; it replaced per-plan LaunchAgents generated from
  the config). The app bundles `Contents/Library/LaunchAgents/io.github.zblach.macrest.tick.plist` and registers it
  with `SMAppService.agent` once, at first setup, or when the user turns scheduling on in macrest. launchd runs
  `macrest-run tick` every minute, whether or not the app is open. Nothing is generated, so nothing can drift or be
  found modified, and the only switch outside macrest is the one macOS gives every app: System Settings › General ›
  Login Items. macrest respects it: it never re-registers behind the user's back, it shows "Scheduled backups are
  off" with a way back, and it records the observed on/off as a `scheduler` event so history explains a gap.
- **The tick decides from config and the log, with no secrets.** For each enabled plan it lists the schedule's slots
  since the last one decided (or since the plan last ran), claims the newest with an intent that is unique per plan
  and slot (so overlapping ticks can't start a run twice), and starts `macrest-run run <plan> --intent <id>` detached
  (its own process group and responsible process). Slots missed while the Mac slept or was off become one run for the
  most recent and one `skipped` intent for the rest. A new plan starts at its next slot rather than catching up. The
  tick also starts a pending cleanup whose backoff has passed (this replaced the per-repository cleanup agents).
  Pause and resume are config (`enabled`), from the app or `macrest-run pause|resume <plan>`.
- **Retired**: the first launch of this build boots out and deletes earlier builds' `io.github.zblach.macrest.plan.*`
  and `.cleanup.*` agents (one whose backup is running is left for a later tick). Nothing else in
  `~/Library/LaunchAgents` is touched.
- **The pre-start question is the tick's**, 5 minutes before the slot: the tick records `prompt_asked` and posts it; the
  app shows it and records the answer as `prompt_answer` (through `macrest-run record`, which ticks at once). At the
  slot: no answer runs on time; Run Now starts at once and covers the slot; Postpone holds it an hour; Skip records the
  slot skipped. A run starts already decided and never waits on the app.
  Rejected: a long-lived macrest daemon owning scheduling (one more process to keep alive, and less durable).
- **`macrest-run` is the brain of each tick.** It reads durable state (config, history, ephemeral markers) and decides:
  run, stay quiet while halted, or ask. A **halt** (not "pause": paused is reserved for user intent) is computed
  from history (N consecutive failed runs), never stored, and resumes on the first tick whose preconditions pass.
- **`macrest` (menu bar app, login item) is presentation only**: menu bar icon, progress panel, native notifications and
  their actions, editor, history. It talks to the runner through the store and timed questions.
- **The runner never waits on the UI past a timeout.** No app, no answer, or Focus all mean "run on schedule".
- Consequence for testing: the UI is a function of store fixtures (DemoSeed); runner decisions are tested headless.

## 21. Vocabulary for things going wrong (designed; stalled not built)
- **Paused**: user intent only (a disabled plan, a user switch). Never set by macrest itself.
- **Halted**: N (3) consecutive failed runs; computed from history, quiet probing, auto-resumes (see 20).
- **Stalled**: a live run making no progress (bytes done unchanged for about 10 min), e.g. a dead NFS mount or link.
  A live state with one notification per run, never a history outcome; the user decides whether to stop it.
- **Overrun**: a run outlasting its schedule period (built).
- **Failed after success**: the backup is saved but a later step isn't (cleanup, unreadable files): orange "Backed up"
  with the warnings on a second line; never halts (32). A projected collision (now + restic ETA past the next
  slot, once past ~5 min or 10%) is an early overrun warning, not a stall.

## 22. One colour map (Tone), shown in a legend
The sidebar, overview and history use the same status colours. The ⓘ beside Backups shows a short key.
Keep the overview card neutral and put colour on the icon. Each state also has a shape and a text label.

- Gray indicates scheduled, waiting, paused, cancelled or skipped work.
- Blue indicates activity. The icon changes from a magnifying glass to an arrow to a gear as a backup progresses.
- Green indicates a successful backup.
- A muted amber hourglass means overdue. An orange inverted triangle marks a failure or warning.
- A red octagon calls for attention after repeated problems, stuck cleanup or a destination that needs review.
  Only this level changes the idle menu bar icon.

Use adaptive system colours. Blend orange with gray for the overdue hourglass. Keep the glyph still inside the
activity ring so it remains legible with Reduce Motion.

## 23. Preflight: a failed check means the run couldn't start
Like a flight: if a preflight check fails, the run doesn't take off. restic never starts, and the outcome is
**Couldn't start** with the actual reason ("Couldn't start · zpool not reachable after setup"). It is never `failed`
(reserved for restic erroring after takeoff) and never `cancelled` (that word implies someone chose it: Stop).
- **Order** (the preamble): 1. static: lock, plan valid, restic found; 2. the repository's optional **setup command** (25)
  (e.g. `anylinuxfs mount …`), per-plan timeout, generous by default (a microVM boots); 3. destination checks, which
  confirm setup worked: mounted (the `df` probe), remote endpoint reachable (TCP connect to the URI's host:port),
  repo + secret valid (`restic cat config`); 4. sources readable (where missing Full Disk Access shows up).
  Setup must come before any destination check: the zpool can't be reachable until anylinuxfs has mounted it.
- The setup command must be idempotent (already mounted → exit 0): every tick and every preflight-on-save runs it.
  An optional teardown command (unmount, stop the VM) is the post-hook; it runs whatever the outcome.
- **Invalid configuration is not a preflight failure.** The editor refuses to save a half-configured plan (no
  destination, no paths, bad schedule); one that arrives by hand-editing config.json stays a hard `failed`.
- **Escalation**: one Couldn't start is a heads-up (orange family; may share the heads-up glyph, the label tells them
  apart). Consecutive Couldn't starts count toward Halted (21) like failures, so a NAS down for a week turns red instead
  of staying quiet. A Stop you pressed or a Skip you chose never counts.
- **Halted plans re-probe with setup**: the quiet probe runs step 2 before step 3, or a setup-dependent plan never
  auto-resumes.
- **Visible while it happens**: an active run shows phase + step ("Preflight · running setup", "Preflight · checking
  destination"), like every other active state.
- `macrest-run preflight <plan>` runs steps 1–4 without restic; the app runs it on save and at launch (13).
- The Cancelled legend line stays user intent only: "You stopped it."
- Built: `setupCommand` / `setupTimeout` / `teardownCommand`, now on the repository (25), `couldnt_start`
  status, `macrest-run preflight <plan>`, Test Connection runs the full preflight when a plan has hooks. Not yet: running
  preflight automatically on save or at launch (at launch it would boot every plan's setup unasked).

## 24. Secrets are read once per run, and only by macrest-run
Two Keychain prompts per backup came from two readers: restic ran the password command (`security …`, `op read …`) on
each call (preflight `cat config`, backup, forget), and the app read secrets itself (snapshot listing at launch, the
editor), which is a second binary in the Keychain's eyes.
- macrest-run resolves every secret once per run, after setup (a password file may live on what setup mounts), and
  hands it to each restic call of that run as `RESTIC_PASSWORD` / the env value: in the child's environment, never argv,
  never a file. Not cached across runs. A secret that can't be read means the run couldn't start (23).
- The app never reads a secret. Its restic calls go through `macrest-run restic <args>`, which resolves the secrets
  and execs restic (output, status and signals pass through). macrest's own Keychain slots are written by
  `macrest-run secret set|delete <account>` (value on stdin), so the runner is the item's trusted app; the editor no
  longer reads stored values back (an empty field keeps what is saved).
- "Always Allow" only sticks while the runner's signature stays the same: sign with the self-signed identity from
  `scripts/make-signing-identity.sh`. Ad-hoc builds are a new app to the Keychain on every rebuild.
- A password file stays a file path for restic to read (no prompt, nothing held in memory).
- **Scoped Keychain access**: macrest-run reads every Keychain secret itself with `SecItemCopyMatching` (picked
  "Keychain item" sources as well as macrest's own slots). Nothing runs `/usr/bin/security`: "Always Allow" on it
  would open the item to any process that runs that tool. The prompt names macrest-run, and allowing adds only that
  signed binary to the item's access list. The editor's item picker lists names only (`kSecReturnAttributes`, never
  `kSecReturnData`), which needs no grant and shows no prompt (checked in the VM). Older "security" entries in an
  item's access list can be removed in Keychain Access.

## 25. Repositories are objects; hooks belong to them and are shared
The plan editor repeated repository setup for every backup. A repository is now its own object in config.json
(`repositories`), and plans reference it by `repositoryID`.
- A repository holds: name, location (picked by kind: local/volume, SFTP, REST, S3, B2, rclone, other, with structured
  fields), password source, backend credentials, extra flags, and the setup/teardown hooks with the setup timeout.
  Hooks describe how to reach the destination, so they moved off the plan (amends 23).
- `Repo.key` (hash of the location) still keys Keychain slots, the snapshot cache and history, so renaming a
  repository or adding plans to it loses nothing. `id` is the stable reference plans hold.
- **Shared setup, reference-counted with kernel locks** (`run/repo-<key>.users` shared lock per user, `.hook`
  exclusive lock around each decision): the first user runs setup, the last to leave runs teardown. A crashed run's
  lock is released by the kernel, so the count can't drift. The runner, `macrest-run preflight` and the app's Test
  Connection all go through it, so testing never unmounts a pool under a running backup.
- **Test Connection decides new vs existing** by restic's exit codes (10 = no repository, 12 = wrong password):
  green "Existing repository · N snapshots", orange "No repository here" with an explicit Initialize button, red
  otherwise. Never initializes silently; initializing runs the repository's setup first.
- **Plan editor**: name, repository picker (or New Repository…, which opens the repository sheet and returns it
  selected), what to back up, when, keep. Everything with a default (enabled, ask first, excludes, cache/volume
  switches, tags, warn after) is under Options. The repository editor shows kind + location + password + the light;
  credentials, flags and hooks are under Options.
- Old configs (plans embedding their repository and, briefly, hooks) load unchanged: each location becomes one
  repository, and hooks found on any of its plans move to it. An unreadable config is never treated as "no plans":
  agents are not synced and nothing is saved until it is fixed.
- The restic broker (24) now takes a repository spec but picks restic itself, refuses option/repository/password
  arguments, and reads macrest's own Keychain slots only for a saved repository with the same location and flags.
- Not yet: repositories with no plan are listed only in the plan editor's picker; deleting a repository has no UI
  (it will be refused while any plan uses it).

## 26. The app reads the execution log, not the repository; launch reads no secrets
The source of truth is the intents and the execution log (16, 17). What a repository showed is recorded there as an
observation, a fact like any other: "at T, plan P had N matching snapshots, the newest at X" (`observations`, insert only).
- **macrest-run writes one at the end of every successful backup**, listing snapshots with the secrets it already holds
  for that run (24). The app writes one whenever the user lists snapshots (Snapshots tab).
- **Execution and protection are independent.** A listing updates every plan sharing the destination in one transaction.
  The newest matching snapshot in that listing determines freshness. An empty listing can invalidate an earlier
  success. A failed listing preserves the last known snapshot and marks current protection unknown.
- **Launch, wake and saving a plan or repository make no restic calls and read no secrets.** Snapshots are fetched live
  only when the user opens something that needs them (Snapshots tab, restore, check, Test Connection), through
  macrest-run, and kept in memory for the session.
- Still catches backups that silently stopped: with nothing running, the newest recorded snapshot ages past the window
  and the plan turns overdue. Trade-off: snapshots made outside macrest (another Mac, a manual restic run) count once
  a run or the Snapshots tab has observed them, not at launch.

## 27. One editor shell for repositories and plans
Repository and plan stay separate types (one repository serves many plans and owns the shared setup/teardown), but
their editors are one scaffold: the form, a collapsible Options section, and a footer with the test (button, light,
word, reason), Cancel and Save. The repository's test is Test Connection; the plan's is `macrest-run preflight -` on
the edited plan (setup, destination, server, password, sources readable, teardown), run by the runner so Full Disk
Access and Keychain grants are the ones a real backup has. Shared save rule: Save is enabled when the fields are
valid; without a green light it asks "Save without a passing test?", so a destination that is offline right now can
still be saved deliberately. Any edit makes the light untested again.

## 28. Privacy prompts belong to preflight, and to macrest-run
macOS privacy (TCC) prompts must never appear in the middle of a transfer.
- Pressing Test runs interactive preflight directly. Saving unchanged inputs after testing does not offer a second
  test. Before showing access advice for a new untested backup or Back Up Now, a fresh runner checks Full Disk
  Access. Only interactive preflight touches protected source folders to request individual folder grants.
- **macrest-run answers for itself.** When the app starts macrest-run (restore and the other restic calls, Test for a
  repository or a plan, Initialize, a demo-mode run) it does so with responsibility disclaimed (posix_spawn +
  `responsibility_spawnattrs_setdisclaim`), so prompts name macrest-run and grants attach to it: the same signed binary
  launchd starts for scheduled runs. The repository test and initialize run inside macrest-run (`test-repo`,
  `init-repo`). Backup operations and snapshot browsing never need the app to open a live source.
- **Compare** asks macrest-run to read the selected live item under a saved source. The runner checks
  the calling app, its signature, the saved plan and privacy grants before comparing. A missing or inaccessible
  folder is unavailable. Folder deltas compare names, sizes and modification dates, including excluded
  items, and group added or removed directories. File comparison loads a single saved file with
  `restic dump` (up to 2 MiB). Binary files and large text diffs get a summary.
- The browser caches saved directory listings and compared files in memory by immutable tree ID and path
  for the app session. Live data is read again on each comparison. On-demand browsing is the default.
  The destination can opt into batched one-level or recursive read-ahead. Concurrent requests share downloads.
  A comparison allows up to 100,000 entries per side across cached folders and all requests.
  Incomplete listings are discarded.
- **Preflight checks Full Disk Access before touching sources.** If a source is in, or contains, a guarded folder
  (Desktop, Documents, Downloads, Library incl. iCloud Drive, Pictures, Movies, Music, /Volumes) and macrest-run lacks
  Full Disk Access (the system's TCC database isn't readable), the run couldn't start with "macrest-run needs Full Disk
  Access…". In Test, the plan editor offers "Open Privacy & Security…" and "Show macrest-run". A scheduled run records
  the same reason instead of raising prompts or skipping files.
- Test Connection reports the repository's total snapshot count (every host) and says so when listing failed, rather
  than showing 0.

## 29. Repositories have their own place; restore-only plans are gone; delete
- The sidebar has **Backups** (plans) and **Repositories** (every repository, including ones no backup uses). A
  repository's page shows its kind, location, which backups use it, what it last showed ("N snapshots · as of …"),
  its snapshots (browse, restore) and Check; Edit opens the repository sheet.
- **Restore-only plans are retired**: with repositories as objects they were a repository in disguise. An old config's
  restore-only plan becomes just its repository (losslessly) and the plan is dropped.
- **Delete** (context menu or ⌫, always confirmed). A backup: removed from config and launchd (deferred while it runs,
  as sync already does); its repository, snapshots and history stay. A repository: blocked while backups use it,
  with the option to delete them together; it removes only macrest's config and the values typed into macrest for it.
  It never touches the repository's contents and never deletes Keychain items the user picked.
- **Adopting snapshots from other hosts is parked**: if built, explicit only, counting toward health and never pruned.

## 30. Progress says what restic is doing; the parent is chosen, not guessed
- **Parent**: restic picks the previous snapshot by host and exact paths, and macrest passes `--host <identity>`, so
  after a rename or with an earlier script's snapshots it found none and re-read everything (230 GB, nothing new).
  macrest-run now passes `--parent`: the newest snapshot from any of this install's names with exactly the plan's
  paths. Read-only; recorded in the run's log.
- **Phases and activity** come from `restic backup --json -v`: per-file `verbose_status` (action, bytes added to the
  repository), `status` (totals, current file, `seconds_remaining`), `error`, `summary`; plus macrest-run's own steps
  (preflight, finding the previous snapshot, retention, teardown). Shown: the phase, "Scanning · N files, X found"
  without a percentage until restic's totals are final (`seconds_remaining` appears only then), "Checking X against the
  repository · Y new so far", read rate, new-data rate, files/s, the current file, and on click the last 20
  new/modified/error lines. The bar never goes backwards.
- The floating toast keeps scanning to two lines with the file count and bytes found. The status card retains
  historical estimates, change estimates and rates. A cancelled backup shows elapsed runtime from its recorded
  start and finish times, even after relaunch.
- **The freeze**: Foundation's `FileHandle.bytes` serves every reader in a process from one serial queue, so restic's
  silent stderr starved its stdout until restic exited (the jump when X was pressed). Pipes are now read on their own
  threads. macrest-run also rewrites the live file every second, and the app re-reads it while a run is active.
- **Estimates** from the execution log: each run records total files/bytes, data added and duration (`run_stats`);
  the next run expects the last total and the median of recent additions.
- **Heads-ups** (never stopping a run): sparse disk images (≥ 10 GB, < 10% allocated) restic reads in full, and other
  volumes inside a source when "stay on the source's volume" is off, found by a time-bounded walk that honours the
  excludes. Test lists them with an Exclude button.
- **Defaults for new backups**: stay on the source's volume; visible excludes for ~/Library/CloudStorage and iCloud
  Drive (cloud placeholders would be downloaded). The toast's ⓧ now hides it; Stop is a labelled button.
- Not built yet: `restic diff` counts per run.

## 31. "≈ Y new" from the FSEvents journal
When a backup starts, macrest-run records the journal's current event ID and each source volume's FSEvents UUID.
Before the next run it asks FSEvents which directories under the sources changed since then (history only, no
watching), and stats just those directories' files modified since the mark (allocated size, excludes skipped). That is
the "≈ Y new (N files changed since the last run)" shown while restic scans. It falls back to history's typical amount
when the journal can't answer: dropped or must-rescan events, a changed volume UUID, a source on a volume without a
journal (NFS, SMB, anylinuxfs), or no answer within 10 s. An estimate only: restic still reads everything it would.

## 32. Failed after success; cleanup retries on its own; one writer per repository
- A run whose backup is saved but whose cleanup (forget/prune) failed, or that skipped unreadable files, is an orange
  "Backed up" with the warnings on an orange second line (the summary stays one line). It is not a failure, does not
  count toward halting, and doesn't change OK/overdue (the snapshot exists).
- **Cleanup is retried without another backup.** A failed forget/prune records "cleanup pending" in history. One
  cleanup agent per repository (`io.github.zblach.macrest.cleanup.<key>`, hourly at :15) runs `macrest-run cleanup`:
  with nothing pending, or not due, it exits at once (no secrets, no restic); otherwise, after backoff (1 h, 2 h, 4 h,
  8 h, then every 12 h) it takes the repository's write lock, runs setup, clears stale locks, runs forget/prune for each
  pending plan, and tears down. "Clean Up Now" (repository page, plan menu) ignores the backoff. A later backup's own
  successful forget also clears it. After 5 failed attempts or 3 days pending: red "Retention hasn't run since …; the
  repository keeps growing", with one notification.
- **Stale locks**: a restic killed earlier can leave a lock that blocks prune's exclusive lock forever. Before every
  forget, `restic unlock` removes stale locks only (never live ones).
- **One writer per repository**: backup and forget/prune of plans sharing a repository take turns under a kernel lock;
  the waiting one shows "Waiting for <plan> to finish with <repository>" and gives up after 3 h (couldn't start).

## 38. Retention is previewed, and unusual removals wait for a person
Removing snapshots can't be undone. Every cleanup starts as `restic forget --dry-run --json`, and what it then removes
is exactly the snapshots that dry run named, by id. It is **held** instead when it is the first removal since the plan
got its id (37 changed the grouping), or when it would remove more than 3 snapshots and more than a fifth of the plan's.
- Held is a heads-up on a successful backup, not a failure: nothing halts or retries, one notification. The list is a
  `retention_preview` event; the app shows it with Remove, Keep All and Pause Retention, or Decide Later.
- The answer is a `retention_decision` event naming the preview. Confirming covers the listed snapshots only and starts
  cleanup at once. If even one extra snapshot would be removed, the updated list needs confirmation.
  Applying retention consumes the confirmation. Keeping sets the plan's `retentionPaused`.
- A partial backup defers retention, including queued retries, until the next complete backup of that plan
  to that repository. Changing destinations leaves outstanding cleanup with its original repository.
- `retention_applied` records what each cleanup removed. A dry run macrest can't read removes nothing.

## 37. Identity is generated, never typed
Nothing the user enters is used as a unique key. Every plan and repository gets a UUID once, kept in `config.json`;
its name is a label that can change at any time. Keyed on the id: history rows (`plan_id`, `repo_key`), slot claims,
the run lock and live file, logs, the Back Up Now marker, macrest's own Keychain slots (`<repository id>/password`,
`<repository id>/env/<NAME>`), notification routing, and restic's tag.
- **restic tags**: a snapshot gets `plan-id:<uuid>` (what health, counts and retention match on) and `plan:<name>`, a
  label for people that nothing matches on. Snapshots from before ids carry only `plan:<old name>`; the plan remembers
  that name (`legacyNames`) and it counts only on snapshots without any `plan-id:` tag. If a new plan reuses such a
  name, its snapshots don't get the label, so the older plan's `forget --tag plan:<old name>` can't reach them.
- **Retention is one group per plan** (`--group-by ''`, filtered by the plan's tags and this install's hosts). It was
  grouped by tags, so a rename, or a change to the extra tags, would have split off a group that never ages out.
- **Conversion**: the first macrest-run command that writes gives an earlier build's plans and repositories their ids.
  The log is write-once, so its rows aren't touched: `identity` events (`kind`, `was`, `id`) say what each old key is
  now, and every read maps through them. They are written before the config is saved, so an interrupted conversion, or
  an old config put back, ends with the same ids. It waits while a backup runs under its old name. The earlier config
  stays as `config-before-ids.json`. Keychain values are copied to the new slot when first read; the old ones stay
  until the repository is deleted.
- **Names** only have to be tellable apart (unique ignoring case, one line). The command line takes an id, a name or
  the pre-id name. A rename is recorded as a `renamed` event; runs keep the name they ran under.
- **Kept on the location, on purpose**: the per-repository locks (one writer, shared setup and teardown) use a hash of
  the location. They guard the physical place rather than identify an object, and must hold when two repositories in
  macrest point at the same one.

## 36. A curated exclude preset ships with the app
`Resources/excludes/macos-home.txt` (versioned in its header, a reason per entry, `$HOME`-relative patterns that restic
expands) supplies opt-in suggestions. The editor stores selected patterns so updates cannot silently add exclusions.
Existing preset references keep their disabled entries until edited. Failure to prepare a filtered legacy preset
stops the backup. Marked-cache handling is independent of the list.

## 35. The app is a renderer: Status and Commands live in MacrestCore (amends 20)
"Half coupled means coupled." Everything a front end shows is `Status`, pure functions in MacrestCore from config +
the execution log + the live run files (`StatusInputs`, assembled by `StatusStore.load`): the status vocabulary
(`Tone`, with label, meaning and glyph; no colours), `PlanHealth` and its text, freshness, overdue, halts, cleanup
state, next run, snapshot counts, the live phase, and an `Overview` of it all. Everything it can ask for is
`Commands`: back up now, stop, tests, initialize, clean up now, save and delete plans and repositories (with the
Keychain-slot rules), snapshots, browse, check and restore through the broker, recording facts. Each goes through
macrest-run where a secret, a file or the Keychain is involved.

The app keeps only SwiftUI: views, `Tone` → `Color`, timers that move "now", and macOS integration that is the app's
by nature (its own Login Items registration, notifications). `macrest-run status [--json]` prints the same `Overview`,
and selfcheck asserts both agree for the demo store. selfcheck also fails if the app's sources mention SQLite, the run
files, process spawning, the Keychain, restic or launchctl.

## 34. Secrets are scrubbed from everything written (amends 24)
macrest-run knows every secret value it resolved for a run: the password (or a password file's contents), each kind's
credentials and every extra variable. Before anything is written (events, log chunks, live run files) each string in it
has those values removed, raw, URL-encoded or JSON-escaped, as «redacted:NAME». URL userinfo and `NAME=value` for known
credential variables are removed by pattern as well. A setup command's output comes before the secrets are read: when
setup fails, the run reads them then (still once) so that output is scrubbed by value too; if they can't be read, the
patterns still apply. JSON is scrubbed per string, never across its syntax. The CLI scrubs patterns again on output. Short values
that aren't credential-named (`auto`, `64`) are left alone. The read interface for people and agents is the CLI
(`macrest-run events`, `status`; docs/CLI.md); `history.sqlite` is "peek read-only, don't depend".

## 33. The write-once log, as built (implements 13, 15, 16, 17)
`history.sqlite` holds two tables and nothing else is a source of truth:
- `intents` (id, at, plan, repository, type `scheduled`/`manual`, payload): a backup was wanted at T.
- `events` (id, at, plan, repository, type, JSON payload): `attempt_started` (with app version and commit),
  `attempt_finished` (status, message, log), `observation`, `run_stats`, `churn_mark`, `cleanup`.
- `BEFORE UPDATE` and `BEFORE DELETE` triggers abort on both. WAL with `PERSIST_WAL`, so the `-wal`/`-shm` files stay
  and a read-only connection can always open.

Runs, health, halts, the cleanup counter, overdue and estimates are folds over these rows (`History.runs(starts:finishes:)`
is pure; replay gives the same result). A run with no finish whose process is gone reads as interrupted.

Only macrest-run writes. The app opens the file `SQLITE_OPEN_READONLY`; the facts it has (a restore or check it ran, a
listing it saw) go to `macrest-run record` as JSON, which accepts only `attempt_started`, `attempt_finished` and
`observation`. At launch the app runs `macrest-run record` with nothing, which creates the tables and converts an old
database; until that finishes the log reads as unavailable, which suppresses overdue notices rather than raising them.

Conversion: the old upserted `runs` table and this cycle's side tables (`observations`, `run_stats`, `churn_marks`,
`cleanup_events`) become the equivalent events once, inside one transaction, and are renamed `<name>_legacy` (a further
generation, if an older build recreated one, becomes `_legacy_2`, …). Nothing is dropped.

Crash survival: a running attempt appends its log as `log_chunk` events (each phase change, every 10 s, and every
64 KB), and the finish event still carries the whole log. A start with no finish whose process is gone and whose plan
lock isn't held is computed as "Interrupted · runner exited without finishing (last phase: …)": a failure (orange, it
counts toward halting), and its log is the chunks it had written.

Growth: history is unbounded by design for now (run listings skip log text with `json_remove`). The intended answer is
to roll to sealed, read-only yearly archive files (`history-2026.sqlite`, …), never deleting a row. Not built.

## Open
Built since this list was first written, so no longer open: setup/teardown hooks (23, 25), the pre-start question
(20), a native sleep assertion (the runner holds `idleSystemSleepDisabled` while it runs), the licence (BSD-2-Clause),
local signing and an installer image, retry on its own for cleanup (32).

Still open:
- Snapshot browser: more macOS-native (Finder-like list/columns, file-type icons, Quick Look, drag-out restore).
- The Snapshots tab can show restic's raw `exit_error` JSON under the real error; show only the human message.
- Retry with failure classification for backups (today: halt after N, resume on a passing probe); more preconditions
  (AC power, network type, time windows).
- A `check-health` runner mode (scheduled `restic check`); the stalled-run watchdog (21); overrun projection.
- Notarisation (needs a Developer ID), and optionally bundling restic.
- Importing a Backrest config. Adopting snapshots from other hosts (parked: count for health, never prune, explicit).
- History roll-over to sealed yearly archives (33).
- The maintainer's own setup is the first acceptance test; macrest stays general (no hardcoded B2, ZFS or 1Password).

## 39. Backups first, reusable destinations and explicit availability

This supersedes the hook lifecycle in 23 and 25 and the sidebar in 29. New Backup owns source selection,
destination selection and scheduling. Destinations lists saved connections and the backups affected by edits.
Removing a shared connection requires moving or removing its backups first. The stored identifiers and restic
tags stay the same.

macrest cannot reliably undo an arbitrary mount script after a crash. Legacy script text remains available for
review. Until explicit removal, scheduling, cleanup and backup execution are blocked. The system or the user
owns mounting. Password and credential providers remain independent.

The writer lock covers preflight through the final listing. Cleanup publishes a process marker while active
and removes it after releasing the writer. A confirmed preview and its pending cleanup are written in one
transaction, so accepting a removal cannot make it look finished.
