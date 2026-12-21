# Changelog

## 0.4.14

- Added **Exclude File Types** in the folder editor (and `--exclude-type` in `shootcal-backup add`) so you can skip files and macOS packages (such as `.lrdata`, `.mov`, or `.tmp`) by extension without writing filter rules. Extensions match case-insensitively across Compare, Update, Mirror, and Folder Sizes, while leaving any matching files already on Drive untouched.

## 0.4.13

- Folder size measurements are now cached and published per folder pair, so adding, removing, or editing one folder keeps existing folders' Mac and Google Drive sizes instead of re-scanning the entire backup.
- Google Drive size listings now use `--fast-list`, higher concurrency (`--checkers 8`), and transient low-level retries, cutting multi-hundred-thousand-file Drive scans from 12+ minutes down to a few minutes.
- New backup folders whose destination folder does not exist on Google Drive yet now measure as 0 B on Drive instead of failing and discarding the rest of the backup's Drive sizes.
- Clicking **Cancel Size Refresh** or hitting a Drive size error on an automatic refresh no longer restarts measurement in a loop.
- Backups now skip re-running a second full `rclone copy` scan on unchanged Update folders that the preflight comparison already verified have no files to upload and no empty folders to create, so new folders begin uploading right after preflight finishes.

## 0.4.12

- Background menu bar relaunches (`--background`) now also disable macOS window state restoration so a previously open main window never reappears behind the menu bar icon.

## 0.4.11

- Settings now includes **Keep ShootCal Backup in the menu bar**, letting the background launch agent silently reopen the menu bar icon (without popping open a window) if the app closes unexpectedly, after an update, or after login, while still respecting an intentional Quit.
- ShootCal Backup now reconciles its background `SMAppService` agent on launch and warns in both Scheduled Backup and Settings if the agent is turned off or awaiting Login Items approval.
- Scheduled background agent runs now log starts, completions, menu bar relaunches, and startup errors to `~/Library/Application Support/ShootCal Backup/logs/worker.log` without touching the log file during idle ticks.

## 0.4.10

- Overlap and descendant path checks now handle the filesystem root (`/`), trailing slashes, and empty parent paths consistently when validating local folder pairs and destination aliases.

## 0.4.9

- Reconvergent accented, Korean Hangul Jamo, and accepting-prefix subfolder selections now collapse to linear-size filters, and very long folder names (300+ characters) chunk cleanly within rclone's regex depth limit.
- Compare and Mirror now accept root-level files and folders whose names begin with a Unicode combining mark.
- Mixed NFC and NFD folder hierarchies stay consistent across subfolder inclusion/exclusion checkboxes, byte-size totals, and tree parent resolution.
- `shootcal-backup` command-line flags (`--drive`, `--only`, `--profile=`, `--exclude-folder=`), Drive folder browsing path checks, and Extra Filters line pasting handle combining marks and Windows CRLF line breaks cleanly, and short engine captures close pipe descriptors before starting background readers.

## 0.4.8

- Picked subfolders now compile into a compact character-factored filter graph, matching mixed NFC and NFD spellings of any length (including long Korean and accented folder names and overlapping prefixes) without filter blowup.
- Hardened path separator, drive prefix, and literal punctuation escaping across folder validation, Compare exclusions, recovery version paths, and CLI wrapper installation when combining marks follow `/`, `:`, `,`, or `'`.
- `shared_with_me` Google Drive connections now always take precedence over `team_drive` and `root_folder_id` during destination namespace validation, matching rclone's top-level listing behavior.
- Background worker log setup keeps standard output and standard error open even if inherited low file descriptors were closed, and engine runs allocate pipes and reader threads only when launching rclone.

## 0.4.7

- Single-file exclusions from Compare now preserve balanced filter syntax when a file name ends with Unicode whitespace characters that have multiple canonical encodings, and picked subfolders match mixed NFC and NFD spellings when custom include filters are active.
- Backups using `shared_with_me` or unresolved subfolder-rooted Google Drive connections now block unverified cross-connection runs even when relative destination paths look different, while keeping offline saves and disjoint whole-Drive backups unobstructed.
- Detached background backup workers close unrelated file descriptors on launch so concurrent scans never wait on inherited pipe handles.

## 0.4.6

- Picked subfolders and single-file exclusions from Compare now match accented and international names across macOS and Google Drive Unicode spellings, matching whole-folder exclusions.
- Before starting a backup across two imported Google Drive connections when one is rooted inside a subfolder, ShootCal Backup verifies the Drive folder ancestry so overlapping destinations cannot run into the same folder.
- Re-choosing a recreated Mac folder at the same path refreshes its folder identity cleanly, and `shootcal-backup add` resolves symlinked leaf folders to their real folder path.
- `shootcal-backup run` now stops on unrecognized command-line flags instead of starting a live upload, and deleting a backup checks for a backup process that is still starting up.
- Background size refreshes and engine pipes close cleanly without blocking when a folder scan stops early, and macOS sleep-prevention assertions release promptly when a run finishes.

## 0.4.5

- Moved nightly scheduling controls out of Options into a Scheduled Backup box directly above Folders on each backup's page, so you can toggle nightly runs, pick the start time, set a time limit or run until done, and configure battery/thermal pauses without opening a sheet.

## 0.4.4

- Options has a Mode switch (Update or Mirror) for the whole backup, and the backup's subtitle shows which mode it uses. Each folder's menu can still set its own.
- Mirror now moves files that aren't on the Mac to Google Drive's Trash instead of a `_Replaced` folder, so they don't use up space forever and can be restored at drive.google.com until Google empties the Trash after 30 days. Older copies of files Mirror or Update replaces still go to Recover Versions.
- Switching to Mirror warns that it removes any file in the Drive folders that isn't in the Mac folders, including files added in Drive.

## 0.4.3

- Add Folder… is now a highlighted button at the top of a backup's Folders list, next to Refresh Sizes, instead of below the list.

## 0.4.2

- Add Folder is now on every backup's toolbar and below its Folders list, so more folders can go in the same backup and run on its schedule. Make a new backup only when you want a different schedule or options.
- A new folder starts on the same Google account as the backup's other folders, and its Drive folder is suggested beside theirs. Adding a folder that the backup already includes, or one inside or around it, is caught before saving.
- "Folder pair" is now just "folder" throughout the app.
- The Schedule button is now Options. It has an Uploads at a time slider (1 to 32, default 8). On a fast connection, more files at once speeds up a backup of many small files.
- With more than six files uploading, the upload list shows five and "and N more uploading", so it keeps its size.

## 0.4.1

- Fixed a memory leak in the background backup process. It kept every rclone log line it read until the backup ended, which reached about 1 GB on an archive of 800,000 files. Each line is now freed as soon as it's handled, and the per-file debug lines the app never uses are skipped before parsing.
- The Folders tree no longer recalculates which folders are uploading for every row, twice a second, during a backup, which reduces the app's CPU use while a backup runs.
- Compare's temporary file list is cleared if a backup was stopped before it could remove it, and deleting a backup also removes its saved folder sizes and upload progress.

## 0.4.0

- DriveSync is now ShootCal Backup, from the makers of ShootCal.
- With no Google account connected yet, the main window leads with Connect Google Drive, and a backup's page shows a Connect Google Drive bar until one is connected.
- Connect Google Drive offers your own Google API client (recommended) or Quick setup with ShootCal, a one-click sign-in that sees only the files this app uploads.
- Nightly backups run from one background agent you approve in Login Items.
- New Backup is the first item under Backups in the sidebar.
- While a backup runs, its greyed Back Up Now button says Comparing Folders… or Backing Up…, and its tooltip explains that uploads start on their own after the folders are compared.
- The window uses the current macOS look (the app is now marked as built with the current SDK, not macOS 14's).
- When Google sign-in finishes, the browser shows a ShootCal Backup page instead of rclone's plain one.
- A new app icon.
- Nightly backups wait their turn quietly while another backup is running, then start when it finishes.
- If saving a schedule or folder pair fails, the message now shows on the sheet instead of hiding behind it, and nightly backups can't be turned on before the backup has a folder pair.

## 0.3.8

- Google Drive is measured automatically after the Mac sizes, and again when the measurement is more than six hours old, so every folder in the tree shows its size on the Mac and on Google Drive side by side. Refresh Sizes still measures both on demand.
- An arrow between the two sizes shows each folder's state: animated chevrons while files are uploading into that folder, a plain arrow when something is left to send, and a faint one when the folder matches. With Reduce Motion on, the arrow stays still.
- The Status column is now **Difference**: how much is left to upload (and how many files), Matches, or Not included. During a backup the Drive size and difference update as files arrive.
- The upload list is always ten rows: every file being sent right now (DriveSync sends several at once, 8 by default) with how far along it is, then the files that just finished, ticked, so the page doesn't jump as files start and finish. History keeps each backup's full record.
- The Folder Pairs card is merged into the Folders tree. Each pair's top row shows where it goes on Google Drive (and a Mirror badge when it mirrors), with its actions in the row's **…** menu or by right-clicking: Compare, Back Up This Pair Now, Mode, Recover Versions, Edit, Show in Finder and Remove. Add Folder Pair is in the toolbar's More menu.
- A size measurement that is still running stops when DriveSync quits, instead of finishing in the background.

## 0.3.7

- The Folders list is an expandable tree, starting at each folder pair (for example All Pictures) and going down to any depth. Columns show the size on the Mac, the size on Google Drive and each folder's status: files left to upload, uploading, backed up, or not included.
- Tick and untick folders in the tree to choose what is backed up. A ticked folder includes everything inside it, including folders added later; a partly selected folder shows a dash. Changes wait in a bar showing the new selected size until you choose Save or Revert. A list of picked top-level folders converts to "everything except the unpicked ones" the first time you change it. Edit Pair no longer has its own folder picker.
- Sizes are measured for every folder, including unticked ones, so changing the selection doesn't need a new scan. The Mac side is measured automatically; Refresh Sizes also measures Google Drive.
- Each backup's compare records what is left to upload in each folder, and the count goes down as files upload.

## 0.3.6

- A backup that stops early now records why. Background uploads write a small log (`~/Library/Application Support/DriveSync/logs/worker.log`) instead of discarding their messages, and an upload process that macOS or another app asks to quit notes the signal before it exits. The report then says what happened instead of guessing.
- Background uploads ignore hang-ups and broken pipes, so closing the Terminal or app that started them can't stop them.
- Simpler window: each backup's page is the home page, with one status card, the folder pairs, recent files, and a collapsible Folders list. The separate Backups overview and Activity page are gone, as are the duplicate Compare, Edit and Recover buttons (now in each pair's **…** menu).
- One progress figure for the whole backup: how much of the selected Mac folders is on Google Drive, with an estimate that accounts for Google's 750 GB daily limit. The per-batch file count and time estimate are gone.
- One **Refresh Sizes** button. Folder rows no longer show "Status unknown", and the Drive size column appears once Drive sizes have been measured.
- Toolbar buttons show their names. Reports are now **History**, with short outcomes; interrupted-file messages are summarized and other upload messages sit behind a disclosure.

## 0.3.5

- The menu bar item is now a standard Mac menu, so it always draws with a proper background and edge. It shows progress, Pause, Resume, Stop, Settings and Quit.
- When a backup stops before it finishes, the menu offers **Continue Backup**, and the message no longer guesses that the Mac restarted.

## 0.3.4

- Folder Activity shows the combined size of the selected Mac files, including matching files already backed up. The first measurement runs locally, even when the backup is paused. Refresh Mac Size updates it without contacting Drive.

## 0.3.3

- Backups compare all selected folders before uploading. The dashboard shows **Found so far** during comparison and **Left to upload** after the comparison finishes. Retries compare the unfinished pairs again.

## 0.3.2

- Opening DriveSync again brings its existing window forward and keeps a single menu bar icon. Uploads and scheduled retries run independently of the window.
- The main window shows top-level Mac folders alongside their Drive destinations, current transfer activity, and the five most recent confirmed uploads. Refresh Sizes measures each side using the backup’s filters and keeps the dated totals for later.
- Folder pairs have optional exclusions for development caches, Lightroom previews (including Smart Previews) and Camera Raw cache, and temporary files. Compare, backups and folder sizes share the rules. Mirror preserves excluded copies on Drive.
- DriveSync warns before saving a folder change that affects a running backup or a waiting retry. The notice explains how to restart with the updated selection and how matching files already on Drive are skipped. Update backups can be restarted from the notice when the previous run is no longer active.
- Folder pairs, the backup overview, and other app icons use a consistent Drive-inspired palette with light, dark and increased-contrast variants.

## 0.3.1

- Open a backup from the new Backups overview. Compare opens in the main window with a Back button that keeps the comparison available.
- The transfer summary shows the upload volume discovered so far, the size of completed uploads, and the last recorded transfer rate, including while waiting for Google Drive. Older reports identify unavailable measurements.
- The Drive destination picker, folder selection and schedule sheets have clearer headers and more space between controls. The website now uses Drive-inspired colors in light and dark modes.

- The Drive folder picker opens existing destinations at their parent folder. Navigating quickly or going back keeps the current folder visible when an older request finishes. A failed listing can be retried in place.

## 0.3.0

- Select a whole source folder and uncheck individual folders at any depth. Newly added folders and files are included automatically outside excluded branches.
- Compare, Update, and Mirror respect the same folder exclusions. Existing pairs keep their selected-subfolder settings, and the command line supports repeatable `--exclude-folder` arguments.
- Activity and the setup guide explain how Drive for desktop and DriveSync share Google’s daily upload allowance, how request throttling works, and when DriveSync will retry. Folder rows identify which upload is waiting and which folders are queued.

## 0.2.0

- DriveSync is now Apple silicon only. The app and its sync engine both target macOS 14 and run natively without Rosetta.
- Update protects newer Drive files. Compare shows them separately and counts folders that need creating. Mirror continues to treat the Mac as the source.
- Folder-pair settings offer checksum comparison. The Compare screen supports path search, status filters and a right-click action to exclude a file or folder.
- Each backup run has its own version folder. Recover Versions browses both new runs and existing daily archives and restores individual files to the Mac. Restore checks the available Drive checksum before saving.
- Mirror keeps custom filters inside the selected subfolders. Preview-based Mirror verifies the reviewed removal list even when the preview found zero removals. Backup profiles using the same connection must have separate Drive destinations.
- Mirror archives reviewed files individually and preserves their enclosing folders, including folders with skipped Google Drive shortcuts.
- Improved pause, cancellation, time windows, quota retries and recovery after a worker exits. The CLI distinguishes profile names from mode arguments.
- Time spent paused before copying counts toward the run window. Turning off a nightly schedule preserves an already queued Google retry, which can be cancelled separately.
- Overlap checks recognize different connection names for the same Drive root. Runs wait for separate destinations to be verified when overlapping paths have unknown identities.
- Connections includes Google Cloud setup instructions and accepts a downloaded Desktop OAuth client JSON file. New connections can use limited access for a fresh backup folder.
- Activity, the menu bar and run history show Google Drive throttling, upload-limit responses and retry timing. A background backup can send a limit notification.
