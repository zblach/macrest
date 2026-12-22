# macrest

A native macOS front end for [restic](https://restic.net). Backups run on a schedule in the background; the app is
where you set them up, check on them, browse snapshots and restore. Inspired by
[Backrest](https://github.com/garethgeorge/backrest), but not a fork: no server, no web UI, no shared code.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/macrest-dark.png">
  <img alt="macrest's main window: backups and repositories in the sidebar, one backup's status and details" src="docs/images/macrest-light.png" width="720">
</picture>

> **0.1.0: run it alongside your existing backup, not instead of it.** It backs up and restores real data, but it is
> new. Keep whatever you use today until macrest has earned your trust.

## What it does

- **Backups and destinations.** Choose **New Backup** (⌘N), add folders, pick a destination and set a schedule.
  Create or connect storage in the same flow. Each backup has its own retention rules. Several backups can
  share one destination and its credentials. Open **Destinations** to manage connections or browse snapshots
  without creating a backup.
- **Scheduling.** One background agent responds to system events and sets a timer for the next deadline, even when the app is closed. It
  appears in System Settings › General › Login Items; switch it off there and macrest shows that scheduling is off.
  Missed slots collapse into one outstanding backup per destination. A successful manual backup also clears it.
  **Manual** leaves automatic runs off. You can still set a reminder based on snapshot age.
- **Pause Schedule** stops future scheduled backups and automatic cleanup retries for that backup.
  Work already running can finish. **Back Up Now** still works and leaves the schedule paused.
  Choose **Resume Schedule** in the toolbar or sidebar menu to start scheduling again.
- **When connected** watches for source and destination drives mounting under `/Volumes`.
  Drives already available when the agent starts count as connected. The default minimum interval is 24 hours.
  Save existing sources and destinations with
  the intended drives attached to capture their local volume UUIDs. Without a UUID, matching uses mount paths.
- **Add Rotation Destination** links backups with shared sources and scheduling. Each destination has its own
  sidebar entry, history, health and retention decisions. If both drives are available and due, both run.
- **Exclusions** groups opt-in suggestions, tagged caches, patterns and pattern files. Review exclusions before
  saving. Cloud folders can contain local documents. Advanced backup arguments affect only the copy operation.
- **Preflight.** Before copying files, macrest asks restic to open the destination and checks that the sources
  are readable. A failed check shows why the backup *couldn't start*.
  Mount drives and network shares outside macrest. Destinations with old setup or teardown scripts are blocked
  until you review them in **Destinations → Edit**. Verify the location, confirm removal of the scripts and save.
  Credential commands such as `op read` remain supported.
- **Shared cleanup.** While macrest removes old snapshots, a new backup to that destination waits before opening it.
- **Privacy grants.** Backing up your home folder (or anything above it) needs Full Disk Access for `macrest-run`.
  A single protected folder (Documents, Desktop, Downloads, iCloud Drive, an external disk) needs only macOS's one-time
  prompt, which macrest shows during Test, never in the middle of a scheduled backup.
- **Progress you can read.** What restic is doing (scanning, checking unchanged files, uploading), how much is new,
  and an estimate based on previous runs.
- **Failures that fix themselves stay quiet.** A backup that worked but couldn't clean up shows a heads-up and retries
  on its own; a plan that keeps failing halts and resumes when its checks pass again.
- **Secrets stay in macrest-run.** Passwords and keys come from the Keychain, 1Password (`op read`), `pass`, a file,
  or a value you typed (kept in macrest's own Keychain item). Only `macrest-run` reads them, once per run, and every
  log and event is scrubbed of them before it is written.

## History, and reading it yourself

Everything that happens is appended to a write-once log (`~/Library/Application Support/macrest/history.sqlite`):
runs, their logs, what each repository showed, cleanup, privacy checks. Status is computed from it; nothing is
overwritten. You can open the file read-only to have a look, but don't build on it: the schema may change.

Build on the CLI instead, which is versioned (see [`docs/CLI.md`](docs/CLI.md)):

```
/Applications/macrest.app/Contents/MacOS/macrest-run status          # what the app shows, as text
/Applications/macrest.app/Contents/MacOS/macrest-run status --json   # the same, as JSON
/Applications/macrest.app/Contents/MacOS/macrest-run events --follow # the log, one JSON object per line
```

## Install

1. Install restic: `brew install restic`.
2. Download `macrest-<version>.dmg` from [GitHub Releases](../../releases), open it, and drag macrest to Applications.
3. Open macrest. It is signed with a self-signed certificate and not notarised, so the first time macOS refuses:
   open System Settings › Privacy & Security, find "macrest was blocked", and choose **Open Anyway**.
4. To back up your home folder, add `macrest-run` to Full Disk Access when macrest asks (it shows you where).

Each release image comes with a build provenance attestation. To check that a download was built by this
repository's release workflow from the tagged commit:

```
gh attestation verify macrest-0.1.0.dmg -R <owner>/macrest
```

`SHA256SUMS` is attached to each release as well. **About macrest** shows the version, build and commit.

Requirements: macOS 14 or later on Apple silicon (release builds are arm64), restic 0.17.1 or later.

## Build from source

macrest builds with Xcode's Swift toolchain. The maintainer builds in a throwaway macOS VM
([tart](https://tart.run), Cirrus Labs' Xcode image) rather than on the host; any Mac with Xcode works.

```
swift build                       # all targets
swift run selfcheck               # ~300 checks, incl. end-to-end runs against a fake restic
swift test
scripts/build-app.sh              # -> build/macrest.app, stamped with the commit
scripts/make-dmg.sh               # -> build/macrest-<version>.dmg (refuses a build with uncommitted changes)
scripts/dev-demo.sh               # install and open the app against demo data in /tmp; real schedules untouched
scripts/screenshots.sh            # the demo app in light and dark
```

`scripts/make-signing-identity.sh` creates a local self-signed code-signing identity, so rebuilt binaries keep their
privacy grants. Releases are built by `.github/workflows/release.yml` when a `v*` tag is pushed.

## Docs

- [`docs/CLI.md`](docs/CLI.md): `status`, `events` and the other commands.
- [`docs/DECISIONS.md`](docs/DECISIONS.md): design decisions, what was rejected and why, and what is still open.
- [`docs/LIFECYCLE.md`](docs/LIFECYCLE.md): the run lifecycle, from schedule to outcome.

## Licence

BSD 2-Clause, like restic. See [`LICENSE`](LICENSE).
