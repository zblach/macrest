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
- `--follow` keeps printing new events as they are appended (checks every second).
- Exits 1 if the log can't be read (not created yet: open macrest once).

Each line (schema 1):

```json
{"schema":1,"id":812,"at":"2026-12-20T21:16:21Z","type":"attempt_finished","plan":"laptop","repository":"4e8a…",
 "payload":{"id":"…","status":"success","message":"1.2 GB added · 312 new, 48 changed","log":"…"}}
```

| type | what happened | payload |
|---|---|---|
| `attempt_started` | a backup (or restore, check) started | `id`, `kind`, `title`, `start`, `pid`, `intent`, `app_version`, `commit` |
| `attempt_finished` | it ended | `id`, `status` (`success`, `failed`, `couldnt_start`, `cancelled`, `skipped`), `message`, `end`, `log` |
| `log_chunk` | part of a running attempt's log | `attempt`, `seq`, `phase`, `text` |
| `observation` | what the repository showed | `count`, `newest` |
| `run_stats` | a backup's totals | `total_files`, `total_bytes`, `data_added`, `duration` |
| `churn_mark` | the FSEvents position after a backup | volume ids and event ids |
| `cleanup` | retention after a backup | `kind` (`pending`, `failed`, `done`), `reason` |
| `privacy` | what macrest-run found it may read | `full_disk_access`, or `folder` and `ok` |
| `scheduler` | the background item's state, when it changed | `state` (`on`, `off`), `reason` |

An attempt with `attempt_started` and no `attempt_finished` whose process is gone was interrupted.

Secrets never appear: everything is scrubbed by value before it is written («redacted:NAME»), and URL userinfo and
credential variables are removed again on output.

## `macrest-run status`

What the app shows, computed the same way: each plan's state, next run, snapshot count and any live progress, and each
repository with the plans that use it.

```
macrest-run status          # text, for a terminal
macrest-run status --json   # one JSON document (schema 1), ISO 8601 dates
```

```json
{"schema":1,"scheduler":"on","history":"ok","summary":"Last backup: “laptop” 5 minutes ago",
 "plans":[{"id":"laptop","repository":"b2","enabled":true,"tone":"ok","symbol":"checkmark","text":"OK · 5 minutes ago",
           "schedule":"Every day at 03:30","nextRun":"2026-12-21T08:30:00Z","snapshots":"212 snapshots · as of today 03:31",
           "phase":null,"fraction":null,"privacy":null}],
 "repositories":[{"ref":"b2","name":"B2","location":"b2:bucket:restic","usedBy":["laptop"],"snapshots":"212 snapshots · as of today 03:31"}]}
```

`tone` is one of `scheduled`, `busy`, `ok`, `headsUp`, `needsYou`, `cancelled`, `paused`, `skipped`. `scheduler` is
`on` or `off (reason)`. Exits 1 if the log can't be read.

## Others

- `macrest-run pause <plan>` / `resume <plan>`: stop or restart a plan's scheduled runs (the app's Enabled switch).
- `macrest-run run <plan>`: back up now.
- `macrest-run --version`: version, build and commit.
