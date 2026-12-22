# Run lifecycle and state

How a backup goes from "meant to happen" to "happened", what gets recorded, and how the UI derives what it shows.
Rationale is in `DECISIONS.md` (entries 13 to 16; 15 supersedes the `missed`/`skipped`/`superseded` parts of 13 and 14, 16 refines the storage).
## State contract

This contract takes precedence over the historical design notes below. Each row is
an independent projection. The display may prioritize one row without changing another.

| Scope | Transition | Evidence |
|---|---|---|
| Plan | Active → paused → active | Only an explicit pause or resume changes scheduling. |
| Plan and destination | Healthy → failing → halted → healthy | Three failures halt regular attempts. A success clears the failures. |
| Schedule generation, plan and destination | Idle → outstanding | First due slot. Later missed slots coalesce. |
| Same obligation | Outstanding → satisfied | Saved snapshot for the request, successful covering backup or a qualifying observed snapshot. Later outages cannot reopen it. |
| Same obligation | Outstanding → dismissed | Explicit skip or cancellation of that request. An unrelated manual cancellation leaves it outstanding. |
| Attempt UUID | Started → preparing → copying → saved → finishing → ended | A saved snapshot is a commit point. A later stop or crash affects maintenance, never reverses the save. |
| Same attempt | Started or copying → failed, cancelled or interrupted | Only before save. A subsequent holder of the plan lock cannot revive this attempt. Terminal outcomes are absorbing. |
| Plan and destination | Unknown, missing, fresh or overdue | Last successful listing and time. Record listing failures separately. |
| Maintenance | Pending → running → done, retry, suspended or awaiting approval | Incomplete copies suspend deletion. A later complete backup permits review again. |

The latest `plan_paused` or `plan_resumed` event wins in event ID order. With no event,
older plans with `enabled: false` stay paused and all others start active. Resume sets
a new scheduling baseline without clearing failure history. A scheduled worker checks
for intervening changes when it records its start. A manual backup can succeed while
paused without resuming the schedule. Pausing leaves work already underway alone.

Retry deadlines and live phases describe work in progress. Neither is proof that
a backup exists. A partial snapshot counts as saved with a warning. Only a complete
copy permits retention. A failed history write must be visible to the caller.

### Reading state

`StatusInputs.state(plan)` projects a single `PlanState` for the current plan and
destination. The scheduler and runner use its obligation, reservation deadline,
failure count and coverage. The app and CLI add live progress, mounted volumes,
cleanup and retention decisions to the same inputs. `Status.PlanSummary` is the
serialized display row. Only events and configuration survive a restart.

The next action uses a pending retry before the next calendar slot. A missing
required volume defers a due retry until the volume returns. Progress must match
the running attempt ID and worker PID. Three successive partial snapshots raise
an attention warning until a complete snapshot arrives. They still satisfy the
schedule and do not count toward a halt.

## Historical design notes

**Status key:** ✅ implemented today · 🟡 designed, not built · ⬜ not designed yet.

## 1. The idea: everything is a delay

A schedule says a backup should happen at some time. Everything that can go wrong (the Mac was asleep, the drive was
unplugged, the network was down, the repository was locked, backups were suspended, restic crashed) means the same thing:
**the backup that was meant to happen has not happened yet.** The differences are only *how long* it has been and *why*.

So the model has one number and one reason:

- **Delay** = now − the time the oldest unsatisfied backup was due.
- **Reason** = why the latest attempt did not succeed (if there was one).

Everything user-facing (colour, wording, whether to alert) is derived from the delay, the reason and the plan's window.

## 2. Vocabulary

| Term | Meaning |
|---|---|
| **Plan** | What to back up, where to, when, and how long to keep it. Each backup references a shared destination. |
| **Intent** | What we *wanted*: an immutable record "a backup of this plan was due at T" (a row in `intents`). Whether it is satisfied, and how late, is computed from the events, never stored on the intent (🟡). |
| **Attempt** | A run: one try at satisfying the intent. An intent may take zero, one or many attempts. |
| **Delay** | `now − due_since` of the intent that is still unsatisfied. Once closed, `closed_at − due_since` is how late it was. |
| **Reason** | Why an attempt did not succeed: a code (`asleep`, `not_mounted`, `network`, `repo_locked`, `restic_missing`, `suspended`, `process_vanished`, …) plus a class (below). |
| **Class** | `transient` (waiting may fix it), `permanent` (needs the user), `deliberate` (we chose not to run: suspended, not mounted, metered network, user pressed Stop). |
| **Window** | How old the newest matching snapshot may be before the data counts as unprotected. Defaults from the schedule (§8). |
| **Phase** | Where a running attempt is: `preamble`, `execution`, `postamble`. |
| **Outcome** | How an attempt ended: `succeeded`, `failed` (restic erred after takeoff), `couldnt_start` (a preflight check failed; restic never ran), `cancelled` (you stopped it), `skipped`, `interrupted`. |
| **Warning** | A problem that did not stop an attempt from succeeding, recorded as data on it. |
| **Suspension** | A temporary, global "no backups" switch with an optional expiry (travel, a bad network). |

## 3. Process model ✅

```
launchd ──(every minute)──▶ macrest-run tick ──(slot due)──▶ macrest-run run <plan> --intent <id>   ← does the work, headless, then exits
                                                   │  flock run/<plan>.lock      (one attempt per plan)
                                                   │  run/<plan>.json            (live progress, kqueue-watched)
                                                   ▼  history.sqlite             (durable record, WAL)
macrest.app  ◀── distributed notification + kqueue ── observes, manages, never owns a run
```

launchd runs the tick; the tick owns the schedule (DECISIONS 20). The runner owns an attempt. The app only observes; "Back Up Now" starts `macrest-run run <plan>` directly; Stop is
SIGTERM to the runner. An attempt is alive exactly while its process holds the plan's flock; the kernel releases the lock
if the process dies, which is how crashes are detected without heartbeats.

### Where state lives

Two kinds of persisted data, and nothing else:

| Place | Holds | Rule |
|---|---|---|
| `config.json` | what the user or the UI asked for: plans, schedules, retention, suspension | mutable, validated on every write |
| `history.sqlite` | facts about what was wanted and what happened | write-once, enforced by triggers |

Everything else is ephemeral or derived and must be rebuildable from those two:

| Place | Why it is not "state" |
|---|---|
| `run/<plan>.json`, `run/<plan>.lock` | live progress of a running process; dies with it, ignored if the pid is dead |
| the background item | one static plist inside the app, registered once with SMAppService; its on/off is System Settings › Login Items |
| Keychain items | secrets, referenced from config |
| in-memory snapshot cache | a cache of the repository, rebuilt on demand |
| `logs/<plan>.log` | launchd's stderr capture, for debugging only |

## 4. One machine, three layers

### 4.1 The attempt (one run) ✅ outcomes, 🟡 phases and reasons

```mermaid
stateDiagram-v2
    direction LR
    [*] --> preamble: attempt starts

    preamble --> execution: checks pass
    preamble --> failed: validation or secret failure
    preamble --> cancelled: deliberate, e.g. suspended or not mounted
    execution --> postamble: restic exit 0 or 3
    execution --> failed: restic error
    execution --> stopping: Stop requested
    stopping --> cancelled: process exited
    postamble --> succeeded: steps ok, or a step failed (warning)

    preamble --> interrupted: process vanished
    execution --> interrupted: process vanished
    postamble --> interrupted: process vanished
    stopping --> interrupted: process vanished

    succeeded --> [*]
    failed --> [*]
    cancelled --> [*]
    interrupted --> [*]
```

- **Terminal states are absorbing.** A retry is a *new attempt*, never a transition out of `failed`.
- **`cancelled` means "ended on purpose without success"**, with the reason saying who decided: the user (Stop), the
  suspension, or a precondition. It is quiet: never an error, never an alert by itself.
- **`failed` means "tried and errored".** **`interrupted`** means the process vanished; a dead process cannot report its
  own death, so `reconcile()` writes it (§7).
- **`succeeded` can carry warnings** (§6). There is no "partial" status.

### 4.2 Three layers: wanted, happened, computed 🟡

**Implemented today.** `Scheduler.obligation` replays scheduled claims, attempts and destination evidence.
The tick, worker, app and CLI use the same calculation. The UI shows 20 recent operations. Replay uses full
history, including older attempts. No automatic history deletion is enabled.

| Current fact | Derived phase | Action |
|---|---|---|
| No scheduled claim | idle | Wait for the next slot |
| Claim without a start | claimed | Allow two minutes for startup, then retry |
| Active backup | running | Wait for completion |
| Failed or interrupted attempt | retrying | Retry after 15 minutes |
| Success or matching snapshot observed for the slot | satisfied | Wait for the next slot |
| Explicit cancellation or skipped slot | dismissed | Do not retry that slot |

Retries reuse the original claim. Later slots coalesce until a successful backup to that destination or a dismissal.
An absent source or destination volume leaves the request pending without starting a failed attempt.
Manual schedules ignore automatic claims. A schedule change establishes a new starting point for replay.
The UI derives the earliest outstanding due time. A separate atomic retry reservation prevents overlapping
ticks from repeatedly launching a worker. Live progress stays out of the durable state machine.

**Target model for further reconciliation**

| Layer | What it holds | Where |
|---|---|---|
| **Wanted** | intents: "a backup was due at T", written by a tick (or Run Now, or resume). Immutable. | `intents` table |
| **Happened** | events: attempts starting, phases, warnings, outcomes, "the repository shows a snapshot", "the plan was disabled". Append-only. | `run_events` table |
| **Computed** | the state in the middle: is the intent satisfied, how late, how many attempts, what was the last reason, what colour. A function of the two layers above, never stored. | views, plus one pure function in the app |

An intent is **satisfied** when an event says so: an attempt `succeeded`, or `reconcile()` observed a matching snapshot in the
repository (manual run, another machine, adopted history). It is **dropped** when the plan is disabled or deleted. Those are
events, not edits to the intent.

- **Ticks coalesce.** A tick opens a new intent only if the plan has no unsatisfied one, checked inside the same `IMMEDIATE`
  transaction as the insert. Otherwise the tick is just another *opportunity to attempt*. Three missed hourly ticks are one
  intent that has been open three hours, not three runs.
- **`reconcile()` is literally desired vs observed**: it compares what the intents say we wanted with what the events say
  happened, and appends the missing observations (§7).
- **Lateness history comes free**: closed intents give `closed_at − due_since` and the attempt count, so "how reliable is this
  plan?" is a query.
- `missed`, `skipped`, `superseded` and "catch-up" no longer exist as concepts. A tick that never fired is an unsatisfied
  intent with no attempts (reconcile diagnoses why). A skip is a `cancelled` attempt with a deliberate reason. A catch-up is
  simply the intent still being unsatisfied. A retry is the next attempt time.

## 5. Phases

| Phase | Work | If it fails | Today |
|---|---|---|---|
| **preamble** | Take the plan lock, validate the plan, wait for the destination writer, check the mount, endpoint, credentials and sources | Invalid config fails. Destination problems prevent startup. A busy writer queues the backup. | ✅ validation, locks, preflight. 🟡 power and network policies |
| **execution** | `restic backup --json …`, progress parsing. Exit 3 ("some files unreadable") counts as success with a warning. | `failed` | ✅ |
| **postamble** | `forget --prune` per retention (scoped to `--tag plan-id:<id>`, plus the pre-id name); optional post-backup check; notification | the attempt stays `succeeded`; the failure is a **warning**. A failed check also flags repository health. | ✅ forget/prune (noted in the message); 🟡 warnings as data, check |

The writer lock covers the first destination probe through the final listing. Standalone cleanup has a separate
live marker, removed after the writer is released. A backup started during cleanup waits before accessing storage.

## 6. Storage, events and warnings 🟡

```
intents(id, plan_id, due_since, cause, created_at)                     -- what we wanted (immutable)
run_events(seq, plan_id, intent_id, run_id, at, kind, detail)          -- what happened (append-only)
run_log(seq, run_id, at, text)                                         -- stderr/log chunks, append-only, so a crash keeps its log
-- views: runs (one row per attempt), intent_state (status, delay, attempts, last reason, closed_by)
-- every table is write-once: rows are inserted, never updated
```

| kind | meaning | `detail` |
|---|---|---|
| `attempt_scheduled` | the next attempt time was set | `at`, why (calendar tick, backoff step, resume) |
| `started` | an attempt began | pid, runner version |
| `phase_entered` | moved to a phase | phase name |
| `checkpoint` | coarse progress (every ~10% or 5 min, not every restic line) | percent, bytes, files |
| `warning` | something non-fatal | step, message |
| `stopping` | Stop requested | – |
| `overran` | still running when the next tick was due | period |
| `succeeded` / `failed` / `cancelled` | outcomes written by the runner | message, **reason**, **class**, failed phase |
| `interrupted` | written by `reconcile()` | reason `process_vanished` |
| `intent_satisfied` | the intent is done | by: attempt id, or "snapshot" (found in the repository) |
| `intent_dropped` | plan disabled or deleted | – |
| `anomaly` | an illegal event arrived (e.g. a second terminal event) | what and why; never changes state |

Rules that keep it honest:

1. **One terminal event per run, and one closing event per intent, enforced by partial unique indexes** on the immutable
   events. A late duplicate fails the insert and is stored as an `anomaly`; a finished run can never be flipped.
2. **One unsatisfied intent per plan**, enforced by the tick's `IMMEDIATE` transaction (the status is computed, so it cannot
   be an index).
3. **Nothing is ever updated.** The database is a write-once log: `intents`, `run_events` and `run_log` only receive inserts.
   Everything that looks like "current state" (a run's status, an intent's lateness) is a view. The database enforces it:
   `BEFORE UPDATE` triggers abort on every table, and `BEFORE DELETE` aborts too, except for the retention prune, which sets
   a connection-local flag. The prune removes whole old runs and intents (keeping the latest success and failure per plan)
   and is the only destructive operation; it never edits a fact.
4. **`record(event)` is the only writer of events.** It asks a pure `next(state, event)` whether the transition is legal.
   Replaying all events must reproduce both views exactly (a selfcheck).

**Warnings are data, not state.** A list of `(step, message)` on an attempt. An attempt with warnings is still `succeeded`
(green with a warning glyph). Typical: restic exit 3 (unreadable files), a failed `forget --prune`. **Three consecutive
occurrences of the same warning** turn the *plan* red ("retention has failed 3 times"); the attempt's own record stays true
to what happened that day.

**A later `check` that finds corruption is a repository fact.** It is its own run (kind `check`) and shows as repository
health. It never rewrites the outcome of an earlier backup.

## 7. Reconcile 🟡

`reconcile()` makes stored state match reality. Idempotent; runs on app launch, on wake, and at the start of every runner
tick. No heartbeats, no polling: liveness comes from the kernel-released flock and the pid.

| Finds | Action |
|---|---|
| a `running` attempt whose lock is free and pid dead | append `interrupted` (reason `process_vanished`) |
| an unsatisfied intent past `due_since` + grace with **no attempt** | record a diagnosis from `launchctl print gui/<uid>/<label>`: *asleep or off* (agent loaded, healthy), *agent not loaded*, *last exit status N* (e.g. binary missing at the plist path). The intent stays unsatisfied; this only adds the reason. |
| an unsatisfied intent whose plan now has a matching snapshot in the repository | append `intent_satisfied (by snapshot)` |
| an unsatisfied intent whose plan was disabled or deleted | append `intent_dropped` |

Today (✅) dead-pid detection happens at *read time* in `History.load`, without correcting the stored row.

## 8. Scheduling, delay and the window

- **launchd still owns the clock** (✅): hourly (a stable random minute within ±8 of the hour, to avoid thundering herds, not
  shown in the UI), daily (a set of weekdays plus a time), monthly, every N hours. A calendar job missed during sleep runs once on wake.
- **A tick opens an intent if none is open** and attempts once. If an intent is already open the tick is simply another attempt.
- **The next calendar occurrence is recorded when an attempt starts**, not when it ends, so an overrunning run still has its
  next tick on record.
- **Backoff after a non-success** (transient reasons only): attempts at 10 min, 30 min, 2 h, 6 h after the failure, **within
  min(24 h, schedule period)**. An hourly plan retries at most twice and never past its next tick, because that tick is an
  attempt anyway. After the window, only calendar ticks attempt.
- **Window / overdue** ✅: the data is unprotected when the newest snapshot from this machine carrying the plan's tags is
  older than the window. Defaults from the schedule: hourly 3 h, daily 26 h (or the longest gap between chosen days + 2 h),
  monthly 32 days, every N hours 2N + 1. Equivalently, the delay has exceeded `window − period`.
- **Grace**: a small tolerance before a due-but-unattempted intent counts as delayed at all (default `min(1 h, max(5 min, period / 10))`).
- **Overrun** ✅: if an attempt outlasts the schedule period the runner posts one notification and the tick is logged to
  stderr. 🟡 an `overran` event, shown in the UI.

### Suspension 🟡

A global "pause backups" switch for travel or a hostile network, with an expiry (1 h, until tomorrow, a date, or until resumed).
It lives in config (`suspendedUntil`) and the runner checks it in the preamble, so launchd keeps firing and nothing is
unloaded: a crashed app cannot leave you stuck suspended. A suspended tick is a `cancelled` attempt with reason `suspended`
(class `deliberate`).

- Expiry is passive (the next tick sees it has passed); the UI shows a countdown from a one-shot deadline timer.
- While suspended the delay does not alarm: plans show gray "Suspended until Tue 09:00", and the menu bar says so.
- On resume the unsatisfied intent simply gets an attempt at *now*. That is the whole of "catch-up".
- A plan's own pause persists until the user resumes it.
- Metered or Low Data networks are a precondition, not a suspension: a per-plan "skip on expensive or constrained networks"
  setting, checked in the preamble, produces `cancelled` with reason `metered_network`, no manual step.

## 9. Retries and failure classification 🟡

An attempt that did not succeed records a **reason** and a **class**. The class decides what happens next:

| Class | Examples | Behaviour |
|---|---|---|
| **transient** | network unreachable, DNS failure, repository locked, secret store temporarily locked, process vanished | next attempt per the backoff above |
| **permanent** | restic not found, plan misconfigured, secret item missing, password wrong | no backoff; **red at once** ("Blocked: restic not found"), since waiting cannot fix it; notify once |
| **deliberate** | suspended, metered network, user pressed Stop (a destination that is missing at preflight is a preflight failure: couldn't start, counts toward halting) | no backoff; quiet; the next tick or an event (resume, mount) is the next attempt |

- **Notifications dedupe on a signature** (`plan + phase + reason`): once per signature, with "failed 4 times in a row" in the
  detail line. A preamble failure repeating at every tick must not repeat the notification.
- **Preflight** ✅ (DECISIONS 39). Test validates the destination, endpoint, credentials and sources. A destination
  with legacy scripts is blocked until explicitly reviewed. Launch does not mount drives or resolve secrets.

## 10. What the UI shows

Everything derives from the unsatisfied intent's **delay**, the latest **reason** and the **window**, plus whether an attempt is running:

| Condition | Shown | Colour | Icon |
|---|---|---|---|
| an attempt is `preamble`/`execution`/`postamble`/`stopping` | "Running" with the phase | orange | spinning arrows / stop |
| intent not yet due, or delay under grace | "Scheduled · next 03:30" | blue | calendar |
| delayed, within the window | "Delayed 40 m · Mac was asleep" or "Retry at 10:40 · network unreachable" | yellow | triangle outline |
| delay beyond the window (data unprotected) | "Overdue 31 h · last reason …" | red | triangle |
| a permanent reason | "Blocked · restic not found" | red | triangle |
| suspended | "Suspended until Tue 09:00" | gray | pause |
| plan disabled | "Paused" | gray | pause |
| no unsatisfied intent, last attempt succeeded | "Complete · 2 h ago" (warning glyph if it has warnings) | green | check |

Orange means *something is executing right now*. Individual attempts in the history list always show their own outcome,
so a failed first attempt stays visibly failed even when the intent is later satisfied. History rows for attempts that did not
run carry their reason ("Couldn't start · /Volumes/Backup is not mounted", "Skipped · suspended").

Today (✅) the sidebar derives health from the last finished run and the snapshot list; the card shows
scheduled / running / complete / failed / cancelled / overdue / paused.

## 11. Invariants (each should be a selfcheck)

1. An attempt has at most one terminal event; an intent has at most one closing event.
2. No event changes an attempt after its terminal event; late events become `anomaly`.
3. A plan has at most one unsatisfied intent.
4. Replaying `run_events` over `intents` reproduces the `runs` and `intent_state` views.
5. An intent is satisfied only by an attempt that `succeeded` or by a matching snapshot observed in the repository.
6. The runner holds the plan flock for exactly the span `started` → terminal.
7. `reconcile()` twice in a row changes nothing the second time.
8. Retention only ever forgets snapshots tagged `plan-id:<id>` (or, from before ids, `plan:<old name>`).
9. No `UPDATE` ever succeeds on any table (a selfcheck tries each one and expects an abort); `DELETE` succeeds only inside the prune.
10. Nothing in the lifecycle code mentions restic (hygiene: the state machine must not care what the executed command is).

## 12. Implementation status

| Piece | Status |
|---|---|
| One background item (tick); calendar/interval schedules; sleep coalescing; Back Up Now; Stop | ✅ |
| Per-plan flock; live status file; overrun notification | ✅ |
| `history.sqlite` today: one **mutable** row per run, upserted at start and end, with the log stored on it; pruning (500 per plan / 90 days, keep latest success and failure). Replaced by the write-once schema below. | ✅ (to be replaced) |
| Dead-pid → "Interrupted" at read time | ✅ |
| Snapshot-based window and overdue, evaluated by one-shot deadline timers and wake (no polling) | ✅ |
| write-once schema: `intents`, `run_events`, `run_log`, the `runs` and `intent_state` views, unique indexes, update/delete triggers, `record()`/`next()` | 🟡 |
| Intents (`due_since`), delay, reasons and classes, derived UI states | 🟡 |
| Phases as events, `checkpoint`, `overran` event and UI state | 🟡 |
| Warnings as data and plan-level escalation (threshold 3) | 🟡 |
| `reconcile()` incl. `launchctl print` diagnosis | 🟡 |
| Backoff, classification, signature dedupe | 🟡 |
| Suspension | 🟡 |
| Destination availability, preflight and legacy script review | ✅ |
| Preconditions (mount, AC power, Low Power Mode, metered network, time window), `startOnMount` | ⬜ |
| Pre-start countdown toast (Run now / Postpone / Skip) | ⬜ |
| Native sleep assertion replacing `caffeinate`, separate prune cadence, repository `check` health | ⬜ |
