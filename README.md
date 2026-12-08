# mac-gdrive-backup

Mirror your Mac's home folder to Google Drive about once a month, automatically.
Only new and changed files are uploaded. Your backup stays as normal files you
can browse in Drive. Built on [rclone](https://rclone.org) and macOS's own
scheduler, with a small native progress window.

<p align="center"><img src="docs/progress-window.png" width="460" alt="Mac Backup progress window"></p>

## What it does

- **Mirrors `~` to `My Drive/MacBackup`** with `rclone sync`. It keeps the latest
  copy only, no version history. Files you delete on the Mac are removed from the
  backup and stay in Drive's trash for 30 days.
- **Skips what doesn't need backing up.** The default
  [`filters.txt`](filters.txt) leaves out caches, logs, build output,
  `node_modules`, Python virtualenvs, Docker and VM disks, Xcode device support,
  Steam games, app data that re-downloads by itself, other cloud folders (Drive,
  iCloud, Box) and the Trash. On a typical developer Mac this cut the file count
  from about 880k to 255k and the size from 230 GB to 79 GB.
- **Tells you how to get every skipped thing back.** Before each backup it writes
  restore lists to `~/.mac-backup/manifest/`, which are backed up too:
  - every app, labelled App Store, Homebrew command, built-in or developer download
  - a `Brewfile`
  - VS Code, Cursor and Antigravity extension lists
  - a `pip` requirements file for each virtualenv
  - Node projects, Rust toolchains, Docker images and volumes, Steam games

  [`RESTORE.md`](RESTORE.md) (also uploaded as `MacBackup/HOW TO RESTORE.md`)
  explains each one.
- **Runs on its own.** It checks daily (8 PM by default) and at login, and backs
  up once 30 days have passed. If the Mac is asleep at check time, the check runs
  when it wakes.
- **Shows progress in a native window** that opens without taking keyboard focus.
  It has a **Pause/Resume** button, and a forgotten pause resumes itself after 24 hours.
  When no backup is running, it has a **Back up now** button.
- **Has a Settings window** (the gear button): how often to back up, the daily
  check time, an upload speed limit, how many files upload at once, lid-closed
  mode, "only on the charger", and when a paused backup resumes. Settings are
  plain `KEY="value"` lines in `~/.mac-backup/config`.
- **Makes the first backup several times faster.** Google Drive makes each
  upload process create folders one at a time, so a home folder with many small
  folders (Messages keeps every attachment in its own folder) can crawl along at
  under one file per second. The first backup therefore splits your files into
  8 groups of folders with similar amounts of work and uploads them in parallel,
  then runs the normal sync to make the mirror exact.
- **Optionally keeps going with the lid closed**, but only while uploading on the
  charger. Unplugging, pausing or finishing restores normal sleep within seconds.
- **Gets Full Disk Access the narrow way:** you grant it to one tiny helper binary,
  not to Terminal or `/bin/bash`.

## Is this for you?

Use it if you want a free, hands-off, *browsable* mirror of your Mac in Google
Drive and you're comfortable running a script in Terminal. Look elsewhere if you
want:
- **Version history or encryption:** [Arq](https://www.arqbackup.com),
  [Kopia](https://kopia.io) or [restic](https://restic.net).
- **A full GUI app:** ChronoSync or GoodSync.
- **A bootable clone:** Carbon Copy Cloner or Time Machine to a local disk.

## Requirements

- macOS 14 or later
- Xcode Command Line Tools (`xcode-select --install`)
- [Homebrew](https://brew.sh) (the installer uses it to install rclone)
- A Google account with enough Drive storage
- About 5 minutes in Google Cloud Console to create your own sign-in client (free)

## Install

1. **Create your Google sign-in client:** follow
   [docs/google-cloud-setup.md](docs/google-cloud-setup.md) and download the
   `client_secret_….json` file.
2. **Run the installer:**
   ```sh
   git clone https://github.com/rushilp7/mac-gdrive-backup.git
   cd mac-gdrive-backup
   ./install.sh ~/Downloads/client_secret_*.json
   ```
   It walks you through signing in to Google (one browser tab), granting Full
   Disk Access to `~/.mac-backup/bin/mac-backup`, and the optional lid-closed mode.
3. **Let it run.** The first backup starts right away. With a few hundred
   thousand files it takes several hours, because Google Drive accepts only a
   handful of new files per second. Plug in overnight and it keeps going with
   the lid closed. Monthly runs after that upload only what changed, but still
   take one to two hours (see Limitations), almost all of it idle waiting.

## Everyday use

| | |
|---|---|
| Watch progress | Open **Mac Backup Progress** (Spotlight). It also opens by itself when a backup starts. |
| Change settings | The gear button in that window, or edit `~/.mac-backup/config` |
| Back up now | **Back up now** in that window, or `~/.mac-backup/mac-backup.sh --now` |
| Status | `~/.mac-backup/mac-backup.sh --status` |
| Preview what would change | `~/.mac-backup/mac-backup.sh --dry-run`, then read the log in `~/Library/Logs/mac-backup/` |
| Check the setup | `~/.mac-backup/mac-backup.sh --check` |
| Skip a folder | Put an empty `.nobackup` file in it, or add a rule to `~/.mac-backup/filters.txt` (updates keep your edited copy and put the new defaults in `filters.txt.default`) |

The gear button opens Settings:

<p align="center"><img src="docs/settings-window.png" width="380" alt="Mac Backup Settings window"></p>

### The monthly sign-in

The Google Cloud app you create stays in *Testing* mode, and Google expires a
Testing app's sign-in 7 days after each approval. So when a backup comes due,
you'll get a notification. Open **Mac Backup Sign-In** (Spotlight), pick your
account and click Allow, which takes about 10 seconds. Nothing opens by itself.
To skip this, publish the app instead (see the setup doc).

## How it works

```
launchd (daily check + login)
  └─ ~/.mac-backup/bin/mac-backup      tiny C launcher; holds Full Disk Access
       └─ mac-backup.sh                reads ~/.mac-backup/config; due? online? signed in?
            ├─ write restore lists
            ├─ first backup only: 8 parallel `rclone copy` groups (shared parent folders
            │  are created first, one at a time, so no folder is ever created twice)
            ├─ rclone sync ~ → <remote>:MacBackup   (--rc on 127.0.0.1, random password)
            ├─ watch_power loop        Pause/Resume, caffeinate, lid-closed awake on AC only
            └─ open -g "Mac Backup Progress.app"    SwiftUI panel polling rclone's stats;
                                                    its Settings window edits the config
```

Everything lives in `~/.mac-backup/`, logs in `~/Library/Logs/mac-backup/`, and the
schedule in `~/Library/LaunchAgents/local.mac-backup.plist`.

## Security notes

- **Google access uses the `drive.file` scope**, so rclone can only see files it
  created. It can't read anything else in your Drive.
- **Full Disk Access goes to one tiny binary** you build yourself
  ([`src/launcher.c`](src/launcher.c)), which runs only `~/.mac-backup/mac-backup.sh`.
  Anything that can edit that script as you could use the permission. The same is
  true of any FDA-holding script runner.
- **Lid-closed mode** adds `/etc/sudoers.d/mac-backup`, allowing your user to run
  exactly `pmset -a disablesleep 1` and `pmset -a disablesleep 0` without a password.
  Don't put the Mac in a bag while it's plugged in and uploading: it will stay awake.
- **The progress port** listens on `127.0.0.1` only and needs a random password
  that's new for every run (`~/.mac-backup/state/rc.json`, mode 600), so web pages
  can't control rclone.
- **Your OAuth client file and rclone token** stay on your Mac (`~/.mac-backup/`,
  `~/.config/rclone/`). The client file is also included in the backup so you can
  restore on a new Mac.

## Limitations

- It isn't a bootable backup. Apps and macOS are reinstalled, not restored (the
  restore lists help).
- There's no version history beyond Drive's 30-day trash.
- Open databases (Messages, browsers) are copied as they are at that moment.
- Data inside Docker volumes and VM disks isn't backed up.
- Every run takes one to two hours, even when little changed. To mirror
  deletions, rclone has to look at every folder on Drive, and Drive answers only
  so many queries per minute per user: about an hour for ~200,000 files in
  ~45,000 folders (`--fast-list` measured even slower). Usually there are two
  passes: files that change during the first pass (open databases) stop rclone
  from mirroring deletions, so a second pass retries them and does the deletions.
  It uses very little CPU while waiting.
- Google Drive's per-file speed limit makes the first upload take hours for big
  trees of small files. More than about 32 uploads at once makes Drive throttle
  and go slower, which is why `TRANSFERS` defaults to 32. An upload speed limit
  turns off the parallel first backup, because each parallel upload would get
  the full limit.

## Restore

See [RESTORE.md](RESTORE.md). In short: use Drive for desktop or drive.google.com
for a few files, or `rclone copy <remote>:MacBackup ~ --links` for everything.

## Uninstall

```sh
./uninstall.sh
```
It removes the schedule, apps and sudoers rule, and optionally `~/.mac-backup`.
Your backup in Google Drive is left alone.

## License

MIT, see [LICENSE](LICENSE). Uses [rclone](https://rclone.org) (MIT).
