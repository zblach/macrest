# macrest-run on the command line

`macrest-run` lives inside the app: `/Applications/macrest.app/Contents/MacOS/macrest-run`. The commands below are the
stable way to read macrest's state, for scripts and agents. **Don't depend on `history.sqlite`** itself: you can open
it read-only to have a look, but its schema may change between versions. These commands' output is versioned instead.

## `macrest-run events`

The execution log, as newline-delimited JSON, oldest first.

```
macrest-run events [--since <event id | ISO 8601 time>] [--plan <plan>] [--type <type>] [--follow]
```

- `--since 812` prints events after id 812; `--since 2026-12-20T00:00:00Z` prints events from that time on.
- `<plan>` is a plan's name or its id, in every command. Output uses the id (`plan`), which never changes; names can.
- `--follow` listens for history notifications and reads new events after the last event ID.
- Activity in the app shows the 20 most recent operations. The command reads all matching events in pages of
  1,000. Save the last event ID and pass it to `--since` to resume. The Swift API is `History.events(after:since:planID:type:limit:)`.
- Exits 1 if the log can't be read (not created yet: open macrest once).

Each line (schema 1):

```json
{"schema":1,"id":812,"at":"2026-12-20T21:16:21Z","type":"attempt_finished","plan":"c108dfbc-…","repository":"e33b57ff-…",
 "payload":{"id":"…","status":"success","message":"1.2 GB added · 312 new, 48 changed","log":"…"}}
```

| type | what happened | payload |
|---|---|---|
| `attempt_started` | a backup (or restore, check) started | `id`, `kind`, `title`, `start`, `pid`, `intent`, `app_version`, `commit` |
| `snapshot_saved` | restic confirmed a snapshot before maintenance | attempt `id`, `snapshot`, `summary`, `partial` |
| `availability` | a connected schedule observed a change in drive availability | `online` |
| `attempt_finished` | it ended | `id`, `status` (`success`, `failed`, `couldnt_start`, `cancelled`, `skipped`), `message`, `end`, `log`, optional `summary`, `warnings`, `access`, `cleanupWarning` |
| `log_chunk` | part of a running attempt's log | `attempt`, `seq`, `phase` (stable identifier in new events), `text` |
| `observation` | result of listing the destination | `count`, optional `newest`, or `unavailable: true` on failure |
| `retry_requested` | the scheduler reserved a retry | `intent` |
| `plan_paused` | the user paused this plan's schedule | `{}` |
| `plan_resumed` | the user resumed scheduling from this event's time | `{}` |
| `run_stats` | a backup's totals | `total_files`, `total_bytes`, `data_added`, `duration` |
| `churn_mark` | legacy FSEvents position | volume ids and event ids |
| `cleanup` | retention after a backup | `kind` (`pending`, `confirmed`, `failed`, `done`, `incomplete`), optional `reason` |
| `privacy` | what macrest-run found it may read | `full_disk_access`, or `folder` and `ok` |
| `renamed` | a plan or repository got a new name | `kind`, `from`, `to` |
| `identity` | an older build's key was replaced by an id | `kind`, `was`, `id` (rows filed under `was` are printed with the id) |
| `retention_preview` | a removal is held for review | `reason` (`regrouped`, `large`, `changed`), `total`, `remove` (`id`, `time`, `host`, `tags`) |
| `retention_decision` | the answer | `preview` (event id), `decision` (`confirm`, `keep`) |
| `retention_applied` | cleanup ran | `removed` (snapshot ids) |
| `scheduler` | the background item's state, when it changed | `state` (`on`, `off`), `reason` |

An attempt with `attempt_started` and no `attempt_finished` whose process is gone was interrupted.
The agent records the interruption as a finish. If the attempt already has a
`snapshot_saved` event, the result is success with a warning about interrupted finishing.
When present, `warningCodes` aligns with `warnings` by index. Use the supplied warning
text for empty or unrecognized codes. `interruptedPhase` contains the last phase ID
for an interrupted attempt, or an empty string if no phase was recorded.
Backup finishes may include `partial`. A partial snapshot satisfies the schedule
and suspends retention. The status field `nextRun` includes scheduled retries
and is absent when the next action has no known start time.

Secrets never appear: everything is scrubbed by value before it is written («redacted:NAME»), and URL userinfo and
credential variables are removed again on output.

## `macrest-run status`

What the app shows, computed the same way: each plan's state, next run, snapshot count and any live progress, and each
repository with the plans that use it.

Each plan also exposes two independently computed objects.

- `protection.state` is `unchecked`, `unavailable`, `missing`, `fresh` or `stale`. The optional timestamps are
  `lastSuccess`, `lastListed`, `latestSnapshot` and `failedAt`. An unavailable destination can still have a last known snapshot.
- `obligation.phase` is `idle`, `claimed`, `running`, `retrying`, `satisfied` or `dismissed`. Open work includes
  `intentID` and `dueSince`. `retryAt` is the earliest retry allowed by the last claim or attempt. A retry reservation
  can defer another launch for 15 minutes. Paused plans do not launch.

```
macrest-run status          # text, for a terminal
macrest-run status --json   # one JSON document (schema 1), ISO 8601 dates
```

```json
{"schema":1,"scheduler":"on","history":"ok","summary":"Last backup: “laptop” 5 minutes ago",
 "plans":[{"id":"c108dfbc-…","name":"laptop","repository":"e33b57ff-…","enabled":true,"tone":"ok","symbol":"checkmark","text":"OK · 5 minutes ago",
           "schedule":"Every day at 03:30","nextRun":"2026-12-21T08:30:00Z","snapshots":"212 snapshots · as of today 03:31",
           "phase":null,"fraction":null,"privacy":null}],
 "repositories":[{"ref":"e33b57ff-…","name":"B2","location":"b2:bucket:restic","usedBy":["c108dfbc-…"],"snapshots":"212 snapshots · as of today 03:31"}]}
```

`tone` is one of `scheduled`, `busy`, `ok`, `headsUp`, `needsYou`, `cancelled`, `paused`, `skipped`. `scheduler` is
`on` or `off (reason)`. Exits 1 if the log can't be read.

## Others

- `macrest-run pause <plan>` and `macrest-run resume <plan>` change the schedule through the event log.
  Repeating the same command leaves the schedule unchanged. Use a plan UUID to select one rotation member.
  The `enabled` field in status reports user intent, even during a manual run or an automatic halt.
- `macrest-run run <plan>`: back up now.
- `macrest-run run <plan> --dry-run` previews a saved plan. It reads the actual sources and
  opens the repository using the saved credentials and exclusions. It reports new, changed and
  unchanged file counts without creating a snapshot, recording a backup or running retention.
  Exit code 3 means some files could not be read. Press Control-C to cancel.
- `open -n /Applications/macrest.app --args --demo` opens the main app with sample plans and history.
  Each launch uses a fresh temporary folder and disables scheduling. With restic installed,
  **demo-notes** includes a real local snapshot. The other plans illustrate different backup states.
  Use a separate folder for restores and avoid adding real credentials or destinations.
- `macrest-run --version`: version, build and commit.
