# How to restore your Mac from this backup

This folder (**My Drive → MacBackup**) is a mirror of your Mac's home folder,
refreshed about once a month by `~/.mac-backup/mac-backup.sh`. It holds the
newest copy only. Files deleted from the Mac stay in Drive's **Trash** for
30 days, then they're gone.

The lists mentioned below are in **MacBackup/.mac-backup/manifest/**. They're
regenerated before every backup, so they always match the latest backup.
(Folders starting with "." are hidden in Finder. Press Cmd-Shift-. to show them,
or browse drive.google.com.)

---

## 1. Getting backed-up files back

**A few files:** open Finder → Google Drive → My Drive → MacBackup, find the
file, and **hold Option while dragging it out**. A plain drag *moves* the file
out of Drive. Or download it from drive.google.com.

**Everything, onto a new Mac:**
1. Install Homebrew (https://brew.sh), then `brew install rclone`.
2. Connect rclone to Drive with the **same Google Cloud client ID** the backup
   used. That matters: rclone can only see files made with that client ID. Get
   the ID and secret from `MacBackup/.mac-backup/google-oauth-client.json`
   (download it from drive.google.com), then:
   `rclone config create macbackup drive scope=drive.file client_id=ID client_secret=SECRET`
3. Copy it all back (`--links` turns the `.rclonelink` files back into symlinks):
   `rclone copy macbackup:MacBackup ~ --links --progress`
4. Turn the monthly backup back on: clone
   https://github.com/rushilp7/mac-gdrive-backup and run `./install.sh`. It
   reuses the rclone remote from step 2.

---

## 2. Things the backup skips on purpose, and how to get each back

Everything below either re-downloads by itself, can be reinstalled from a
list, or was already in the cloud. Exact rules: `.mac-backup/filters.txt`.

| What was skipped | How to get it back | List to use |
|---|---|---|
| **Apps** (`/Applications`) | Each app's line says where it comes from: App Store, a Homebrew command, built into macOS, or the developer's website. | `applications.txt` |
| **Homebrew packages & apps** | `brew bundle --file=~/.mac-backup/manifest/Brewfile` | `Brewfile` |
| **Editor extensions** (VS Code, Cursor, Antigravity) | VS Code: `xargs -n1 code --install-extension < extensions-vscode.txt` (same idea with `cursor` / `antigravity`). Editor *settings* are backed up. | `extensions-*.txt` |
| **Python virtualenvs** (`.venv`, `venv`, `~/.virtualenvs`) | Each file starts with the exact command to recreate that environment. | `python-venvs/*.txt` |
| **`node_modules` folders** | Run `npm install` in each listed project (`package.json` and lockfiles *are* backed up). Global packages: `npm install -g <name>`. | `node-projects.txt`, `npm-global-packages.txt` |
| **Rust toolchains** (`~/.rustup`) | Install rustup from https://rustup.rs, then `rustup toolchain install <name>`. Crates re-download on first build. `cargo install <name>` for tools. | `rust-toolchains.txt`, `cargo-installed.txt` |
| **Download caches** (`~/.npm`, `~/.cache`, `~/.m2/repository`, `~/.gradle/caches`, `~/.cargo/registry`) | Nothing to do. Tools re-download what they need on the next build or run. | n/a |
| **Docker** (its virtual disk) | Reinstall Docker Desktop and `docker pull` the images you need. ⚠️ **Data inside Docker volumes is NOT backed up.** If a volume matters, export it first: `docker run --rm -v VOL:/v -v ~/docker-exports:/out alpine tar czf /out/VOL.tgz -C /v .` | `docker.txt` |
| **Virtual machines** (Parallels, UTM, VMware Fusion) | Not backed up: they're huge single files that change constantly. Copy them to an external drive if you need them. | n/a |
| **Xcode extras** (`~/Library/Developer`: device support, simulators, build data) | Device support downloads automatically when you connect an iPhone/Watch. Simulators: Xcode → Settings → Components. Build data rebuilds itself. | n/a |
| **Steam games** | Reinstall from your Steam Library. Saves sync through Steam Cloud. | `steam-games.txt` |
| **Chrome's on-device AI model & browser caches** | Re-downloads automatically. Chrome profiles *are* backed up, and Chrome Sync has your bookmarks and passwords. | n/a |
| **Build output** (`DerivedData`, `.build`, `ModuleCache.noindex`, `__pycache__`) | Rebuilt on the next build. | n/a |
| **pip `--user` packages** (`~/Library/Python`) | Each file starts with the reinstall command. | `python-user-packages-*.txt` |
| **Browser extras** (Chrome extensions & per-site file storage, Live Caption language packs, Safe Browsing lists, shared dictionaries) | Extensions reinstall through Chrome Sync. The rest re-downloads by itself. Your profiles, history, cookies and site data *are* backed up. | n/a |
| **Re-downloadable app data** (Office font previews & add-in packages, Teams web view, Zoom avatars/filters/backgrounds, Spotify offline cache, Steam app cache, Java language-server workspace data, widget cache) | Comes back on its own when the app runs. Re-download Spotify offline playlists in the app. | n/a |
| **This Mac's device-only data** (`~/Library/Keychains/<ID>` local-items keychain, IdentityServices, PersonalizationPortrait, Shortcuts ToolKit) | Tied to this Mac's hardware, so it wouldn't work on another Mac. Passwords come back through iCloud Keychain. Your login keychain *is* backed up. | n/a |
| **App caches, logs, crash reports** (all apps, incl. Slack, VS Code, Claude, Teams) | Rebuilt automatically when the app runs. | n/a |
| **App sandbox shortcuts** (the symlinks inside `~/Library/Containers/*/Data` that point back to Desktop, Downloads, Music and so on) | macOS recreates them the first time each app opens. The app data in those containers *is* backed up. | n/a |
| **macOS system data** (Caches, Logs, Spotlight index, Biome, Intelligence data, saved window state) | Rebuilt automatically by macOS. | n/a |
| **Dynamic/aerial wallpapers** | System Settings → Wallpaper, click the wallpaper to download it again. | n/a |
| **Messages preview caches & temp files** | Regenerated automatically. Your actual Messages history and attachments *are* backed up. | n/a |
| **WebEx, Google Updater, Box helper files; Steam app files** | Reinstall the app (see `applications.txt`). | n/a |
| **Google Drive, Box, iCloud Drive folders** (and their sync databases in `Library/Application Support/FileProvider`) | Already in the cloud. Reinstall the app and sign in. | n/a |
| **Trash** | Not backed up, by design. | n/a |
| **Folders containing a `.nobackup` file** | You chose to skip these. | n/a |

Also not copied, because they live outside your home folder: macOS itself,
`/Applications` (see above), and system-wide tools like Homebrew. Their
versions are recorded in `system-and-tool-versions.txt`.
