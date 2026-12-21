# ShootCal Backup

A free Mac app that backs up folders to Google Drive, from the makers of [ShootCal](https://shootcal.com/). No account, no in-app purchases. In the style of FreeFileSync: pick a folder on
your Mac and a folder in Drive, compare them, then upload what's new and changed. Nightly runs work
with the app closed. Uploads use [rclone](https://rclone.org), which ships inside the app.

## Install

Download **ShootCal-Backup-0.4.14-Apple-Silicon.zip** for an M-series Mac. Open the ZIP, move
**ShootCal Backup.app** to Applications, and open it. Both ShootCal Backup and its sync engine run natively
on Apple silicon without Rosetta.
[ShootCal Backup website](https://backup.shootcal.com/) · [Download ShootCal Backup](https://github.com/rsmith4321/ShootCal-Backup/releases/latest)

## Back up

Open **Backups**, then select a backup. **Compare** opens in the same window. Use **Back to** the backup to return to its settings and **Back to Backups** to see every backup. ShootCal Backup compares every selected folder before uploading. The dashboard shows **Found so far** during comparison and **Left to upload** when the full selection has been checked. The remaining size decreases as files finish uploading. It stays visible while the run waits for Google Drive, and Reports keeps the figures afterward.

- **Folder Activity** shows top-level folders on the Mac next to their Drive destinations. **Selected on Mac** automatically measures and remembers the local selection even while Drive is paused. **Refresh Mac Size** updates it offline. **Refresh Sizes** measures both sides on demand, using the backup’s exclusions. The app remembers the date and folder totals. Current transfers and the five most recent confirmed uploads appear above the folder rows. Use Compare for individual file changes.
- **Folders to Back Up** lets you choose a source once. Select **Whole Folder**, expand any branch, and uncheck the folders to skip. New folders are included automatically unless they fall under an exclusion. Existing pairs using **Only Selected Subfolders** keep their saved selection.
- **Exclusion Presets & Excluded File Types** in the folder-pair editor can skip development caches, Lightroom previews and Camera Raw cache, temporary files, or any file or macOS package extensions you add (like `.lrdata` or `.mov`, matched case-insensitively). Compare, Update, Mirror and Refresh Sizes all use the selection. Excluded files already on Drive stay in place.
- **Compare** previews changes in a folder tree. Search the displayed paths or filter by status. Update identifies newer Drive copies separately. Unchanged files are counted per folder. Select checksum comparison in the folder's settings when you need to detect changes with the same size and modification time.
- **Update or Mirror**, switched for a whole backup in Options (or per folder from its menu), like FreeFileSync's sync variants:
  - **Update** uploads missing files and local changes, preserves newer Drive copies, and leaves destination-only files in place.
  - **Mirror** makes Drive match the Mac. Be careful with it: any file in the Drive folder that isn't
    in the Mac folder is moved to Google Drive's Trash, including files added in Drive. Restore them
    from the Trash at drive.google.com; Google empties it after 30 days. It runs on its own (nightly, Back Up
    Now, command line) as long as a run removes 1,000 files or fewer; above that, review the proposed removals in Compare. The empty-source guard and a hard cap of 10,000 removals protect the archive. Mirror preserves destination-only empty directories.
- **Recover Versions** opens from Compare or a folder’s menu. Browse overwritten files and restore a copy to a new filename on the Mac. Each run stores its versions in a separate folder under `_Replaced/Versions` beside the destination. Existing daily archives also appear.
- **Multiple backups** need separate destination folders. Reuse one connection for folders on the same Drive. ShootCal Backup checks for overlapping paths across profiles and can recognize two connections to the same Drive. Imported connections rooted at different subfolders can give the same physical folder different paths.
- **Nightly schedule** (a launchd agent), with a time limit or "run until done", keep-awake, and
  pause on battery or when the Mac is hot. It also runs after a night the Mac slept through.
- **Google Drive limits** appear in Activity, the menu bar and reports. ShootCal Backup distinguishes short-term request throttling from an upload-limit response. Google documents a 750 GB daily upload and copy limit per Workspace user across My Drive and shared drives. Your next retry is when ShootCal Backup will try again. Google’s error does not supply your account-wide byte count or a reset time. [Google Drive quotas](https://developers.google.com/workspace/drive/api/guides/quotas) Reviewed Mirror jobs ask for a fresh review when the limit clears.
- **Reports** for every run (kept 90 days): what uploaded, errors in plain words, and what is left.
- **Menu bar** progress, pause, resume and stop. Opening ShootCal Backup again brings the existing window forward. Closing the window or quitting doesn't stop an upload. Turn on **Keep ShootCal Backup in the menu bar** in Settings to let the background agent silently reopen the menu bar icon if the app closes unexpectedly or updates.
- **Command line** for scripts, e.g. to run after another backup job:
  `shootcal-backup run --profile "Photo Archive"` (install it from Settings), and
  `shootcal-backup mode --profile "Photo Archive" mirror` to switch modes. When adding a pair, repeat `--exclude-folder "relative/path"` for each folder to skip and `--exclude-type ext` for each file or package extension to skip.

When you change an active or waiting backup’s folder selection, ShootCal Backup explains which run the change affects. Saving the change keeps completed copies in Drive. A fresh Update compares the new selection and skips files that still match.

## Connect Google Drive

Open **Google Drive → Connect Google Drive** and pick one of two ways:

- **Your own Google API client (recommended).** Create a Desktop app OAuth client in your own Google Cloud project (steps below). Its request quota is yours alone, and with full Drive access it can back up into folders that already exist in Drive.
- **Quick setup with ShootCal.** One click: sign in with Google using ShootCal's client. It can see only the files ShootCal Backup uploads (`drive.file`), so start a new backup folder. Its request quota is shared with other Quick setup users.

Google's per-account limits (about 750 GB uploaded a day, and how many new files a second) are the same either way.

Open **Google Drive → Google Drive Setup** in ShootCal Backup for instructions and direct links.
For a single account, use Google’s **Personal mode**. The [illustrated setup guide](https://backup.shootcal.com/setup/) explains how this differs from FreeFileSync and walks through your first backup.

1. Sign in to Google Cloud with the account whose Drive you want to use. Select or create a Personal
   project, choose **Desktop app**, and continue. Download the OAuth client JSON or copy its
   **Client ID** and **Client secret** while Google displays them. Keep the download and secret private.
   [Personal mode setup](https://console.cloud.google.com/auth/overview/personal)
2. With that same project selected, enable the **Google Drive API**. A **Manage** button means it is
   already enabled. [Google Drive API](https://console.cloud.google.com/apis/library/drive.googleapis.com)
3. In ShootCal Backup, open **Google Drive → Connect Google Drive**. Choose the downloaded JSON or paste
   the ID and secret into the fields. Set a connection name, choose the Drive access below, and
   complete **Sign In with Google** in your browser.
4. Check that the connection appears under **Google Drive**. When adding a folder, select that connection and
   click **Browse** next to **Folder in Drive**. If this is a limited connection with no folders yet,
   create a new backup folder from ShootCal Backup. Run **Compare** before backing up.

Choose **Limited Access** (`drive.file`) for a new folder created in ShootCal Backup. The connection can
access files and folders created with its OAuth client, and existing Drive folders can be absent
from Browse. Choose **Full Drive Access** (`drive`) when reusing an existing folder or comparing
against files already there. Google classifies full Drive access as restricted.
[Google Drive access scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth)

### Existing Cloud projects and Workspace accounts

Select or [create a Cloud project](https://console.cloud.google.com/projectcreate), enable the
Drive API, and open Google Auth Platform. Under [Branding](https://console.cloud.google.com/auth/branding),
click **Get Started** if needed and enter the app name, support email, and contact email. In
[Audience](https://console.cloud.google.com/auth/audience), choose **Internal** for eligible
organization-only use or **External** for Google Accounts outside that organization. For External
Testing, add the account you will sign in with under **Test users**. Add the selected Drive scope in
[Data Access](https://console.cloud.google.com/auth/scopes). Under [Clients](https://console.cloud.google.com/auth/clients),
create a **Desktop app** client and download the JSON or save its ID and secret locally.

Google issues seven-day refresh tokens for Drive access on External projects in **Testing**. For
scheduled backups, use Personal mode or move an eligible External project **In production** with
**Publish app** and reconnect. Google can require additional branding or scope verification for
External production use. A managed Workspace account may also need administrator approval. Personal
mode only accepts the account that created the application.
[Google’s audience and publishing guidance](https://support.google.com/cloud/answer/15549945)

### Import an existing rclone connection

Choose **Google Drive → Import from rclone** and select a Google Drive remote with a saved sign-in.
ShootCal Backup looks at `~/.config/rclone/rclone.conf` by default. Run `rclone config file` in Terminal to
locate a different file. A remote must have write access for backups. For encrypted configs, connect
using the Google setup above. [rclone’s Google Drive guide](https://rclone.org/drive/)

ShootCal Backup keeps the imported sign-in and OAuth secret in the macOS login Keychain. The downloaded OAuth
client JSON and any existing rclone config remain on disk where you saved them.

## Build

ShootCal Backup targets macOS 14 and later on Apple silicon. Building requires an Apple silicon Mac and Xcode 16 or later.

```bash
scripts/prepare-engine.sh   # prepares the pinned rclone v1.76.0 engine in Vendor/
swift build && swift test   # engine tests run real rclone against local folders
scripts/build-app.sh        # build/ShootCal Backup.app, Apple silicon, signed
```

`build-app.sh` signs with your first "Developer ID Application" identity (or ad hoc), and notarizes
when `NOTARY_PROFILE` names a `notarytool` keychain profile. The build checks that both executables
contain only arm64 code and target the advertised minimum macOS version before signing.

## Layout

- `Sources/DriveSyncCore`: engine (rclone runs, Compare tree, Update/Mirror), profiles, Keychain
  connections, background runner, launchd scheduler, CLI.
- `Sources/DriveSync`: the SwiftUI app (the module keeps its original name). The same executable is the app, the `shootcal-backup` CLI and the
  background worker (hidden `__worker`, `__nightly` and `__retry` commands).
- Settings and reports: `~/Library/Application Support/ShootCal Backup`.

## License

MIT. rclone is MIT licensed; see `THIRD-PARTY.txt`.
