# macrest

Schedule backups, browse snapshots and restore files with a native macOS app for [restic](https://restic.net).
Backups run in the background even when the app is closed.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/macrest-dark.png">
  <img alt="macrest's main window: backups and repositories in the sidebar, one backup's status and details" src="docs/images/macrest-light.png" width="720">
</picture>

> **0.1.0** · Keep your existing backup running until you’ve verified a restore with macrest.

## Install

Requires Apple silicon, macOS 14 or later and restic 0.17.1 or later.

1. Install restic with `brew install restic`.
2. Download the disk image from [Releases](../../releases) and drag macrest to Applications.
3. The app is self-signed and not notarized. Verify the download against **SHA256SUMS** before
   using **System Settings → Privacy & Security → Open Anyway** if macOS blocks it.

## Try the demo

Choose **Help → Open Demo** or run `open -n /Applications/macrest.app --args --demo`.
A separate macrest window opens with sample plans and activity. In **demo-notes**, browse
**Snapshots**, then choose **Preview Backup** to see what changed. Schedules are off.
The demo uses temporary storage. Restores write real files to the folder you choose.

## Back up your first folder

1. Choose **New Backup** (⌘N). Give it a name and add a small folder.
2. Choose a destination, keep the password somewhere safe and click **Test Connection**.
   For a new, empty destination, choose **Create Backup Storage**. Click **Add**.
3. Choose **Manual**, click **Test**, then **Save**. For a whole home folder, macrest
   will guide you through granting Full Disk Access to `macrest-run`.
4. Choose **Preview Backup** to scan the real files without saving a snapshot.
   When the counts look right, click **Back Up Now**.
5. Open **Snapshots**, select a snapshot and a file, then **Restore** to a separate folder.
   Check the copy before switching to a schedule under **Edit**.

## What changed?

In a backup’s **Snapshots** tab, select a snapshot from this Mac, then one file or folder.
**Compare** shows changes since that snapshot. Folders use names, sizes and dates.
For a text file, macrest downloads the saved version and shows changed lines.
Browsing loads folders on demand. To load ahead, edit the destination’s **Advanced Options**.

[CLI](docs/CLI.md) · [Build and release](docs/BUILDING.md) · [How backups work](docs/LIFECYCLE.md) · [Design decisions](docs/DECISIONS.md) · [BSD 2-Clause](LICENSE)
