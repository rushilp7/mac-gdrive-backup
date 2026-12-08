#!/bin/bash
# Installs mac-gdrive-backup into ~/.mac-backup and turns on the monthly schedule.
#
#   ./install.sh [path/to/client_secret_XXXX.json]
#
# The JSON is the Google OAuth client you create by following
# docs/google-cloud-setup.md. Safe to re-run: it keeps your settings
# (~/.mac-backup/config), your filters.txt, your Google sign-in and your Full
# Disk Access permission.
set -euo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
BASE="$HOME/.mac-backup"
LABEL="local.mac-backup"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APPS="$HOME/Applications"
UID_NUM="$(id -u)"

step() { printf '\n\033[1m%s\033[0m\n' "$*"; }
ask()  { local a; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]; }
die()  { printf '\nError: %s\n' "$*" >&2; exit 1; }
# Read KEY's value from a config file or mac-backup.sh (quoted or not).
setting() { sed -nE "s/^$1=\"([^\"]*)\".*/\1/p; s/^$1=([^\" #][^ #]*).*/\1/p" "$2" 2>/dev/null | head -1; }
SETTINGS="RCLONE_REMOTE DRIVE_FOLDER INTERVAL_DAYS CHECK_HOUR CHECK_MINUTE BWLIMIT TRANSFERS FIRST_BACKUP_STREAMS SHOW_PROGRESS_WINDOW KEEP_AWAKE_LID_CLOSED PAUSE_ON_BATTERY PAUSE_MAX_HOURS"
# Writes ~/.mac-backup/config with every setting. Values come from $1 (settings
# edited into an older mac-backup.sh) when present, otherwise the defaults.
write_config() {
  local k v
  {
    echo "# Mac Backup settings. Change them in the Settings window (gear button in"
    echo "# \"Mac Backup Progress\") or here; the top of mac-backup.sh explains each one."
    for k in $SETTINGS; do
      v=""; [ -n "${1:-}" ] && v="$(setting "$k" "$1")"
      [ -z "$v" ] && v="$(setting "$k" "$REPO/mac-backup.sh")"
      printf '%s="%s"\n' "$k" "$v"
    done
  } > "$BASE/config"
}

[ "$(uname)" = Darwin ] || die "This only works on macOS."
if p=$(cat "$BASE/state/lock/pid" 2>/dev/null) && kill -0 "$p" 2>/dev/null; then
  die "A backup is running right now. Pause it or wait for it to finish, then run this again."
fi

# --------------------------------------------------------------------------
step "1/7  Checking requirements"
if ! command -v clang >/dev/null || ! command -v swiftc >/dev/null; then
  xcode-select --install 2>/dev/null || true
  die "The Xcode Command Line Tools are needed (an installer window should have opened). Run this again when they're installed."
fi
if ! command -v rclone >/dev/null; then
  command -v brew >/dev/null || die "Install Homebrew (https://brew.sh) or rclone (https://rclone.org/install/) first."
  brew install rclone
fi
command -v jq >/dev/null || die "jq is needed (built into macOS 15+, otherwise: brew install jq)."
echo "  OK"

# --------------------------------------------------------------------------
step "2/7  Installing files to $BASE"
mkdir -p "$BASE/bin" "$BASE/src" "$BASE/state" "$APPS" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs/mac-backup"
if [ -f "$BASE/config" ]; then
  echo "  Kept your settings (~/.mac-backup/config)."
elif [ -f "$BASE/mac-backup.sh" ]; then
  write_config "$BASE/mac-backup.sh"   # older versions kept settings inside the script
  echo "  Moved your settings into ~/.mac-backup/config."
else
  write_config
fi
install -m 0755 "$REPO/mac-backup.sh" "$BASE/mac-backup.sh.new" && mv "$BASE/mac-backup.sh.new" "$BASE/mac-backup.sh"
# filters.txt and RESTORE.md are yours to edit. An edited copy is kept, and the
# current defaults go next to it as *.default (also used to spot edits later).
for f in filters.txt RESTORE.md; do
  ref="$BASE/$f.default"; [ -f "$ref" ] || ref="$REPO/$f"
  if [ -f "$BASE/$f" ] && ! cmp -s "$BASE/$f" "$ref"; then
    echo "  Kept your $f (the current defaults are in $f.default)."
  else
    install -m 0644 "$REPO/$f" "$BASE/$f"
  fi
  install -m 0644 "$REPO/$f" "$BASE/$f.default"
done
cp "$REPO/src/ProgressApp.swift" "$REPO/src/build-progress-app.sh" "$REPO/launchd/$LABEL.plist" "$BASE/src/"
echo "  OK"

# --------------------------------------------------------------------------
step "3/7  Building the helper and the two small apps"
# The launcher is what you grant Full Disk Access to. Rebuilding it would make
# macOS forget that permission, so only rebuild when its source changed.
if [ ! -x "$BASE/bin/mac-backup" ] || ! cmp -s "$REPO/src/launcher.c" "$BASE/src/launcher.c"; then
  cp "$REPO/src/launcher.c" "$BASE/src/launcher.c"
  clang -O2 -o "$BASE/bin/mac-backup" "$BASE/src/launcher.c"
  codesign -f -s - -i "$LABEL" "$BASE/bin/mac-backup" 2>/dev/null
  echo "  Built ~/.mac-backup/bin/mac-backup"
else
  echo "  ~/.mac-backup/bin/mac-backup is up to date"
fi
bash "$BASE/src/build-progress-app.sh" | sed 's/^/  /'
rm -rf "$APPS/Mac Backup Sign-In.app"
osacompile -o "$APPS/Mac Backup Sign-In.app" \
  -e 'do shell script "\"$HOME/.mac-backup/mac-backup.sh\" --reconnect > /dev/null 2>&1 || true"'
echo "  Built ~/Applications/Mac Backup Sign-In.app"

# --------------------------------------------------------------------------
step "4/7  Connecting to Google Drive"
REMOTE_NAME="$(setting RCLONE_REMOTE "$BASE/config")"; REMOTE_NAME="${REMOTE_NAME:-macbackup}"
if grep -qx "$REMOTE_NAME:" <<<"$(rclone listremotes 2>/dev/null)"; then
  echo "  rclone remote '$REMOTE_NAME' already exists, keeping it."
else
  JSON="${1:-}"
  if [ -z "$JSON" ]; then
    echo "  You need a Google OAuth client first. See docs/google-cloud-setup.md (about 5 minutes)."
    read -r -p "  Drag the downloaded client_secret_….json here and press Enter: " JSON
  fi
  JSON="${JSON%\"}"; JSON="${JSON#\"}"; JSON="${JSON%\'}"; JSON="${JSON#\'}"; JSON="${JSON% }"
  JSON="${JSON/#\~/$HOME}"; JSON="${JSON//\\ / }"
  [ -f "$JSON" ] || die "File not found: $JSON"
  ID="$(jq -r '.installed.client_id // empty' "$JSON")"
  SECRET="$(jq -r '.installed.client_secret // empty' "$JSON")"
  [ -n "$ID" ] && [ -n "$SECRET" ] || die "That isn't a Desktop-app OAuth client JSON (see docs/google-cloud-setup.md)."
  install -m 0600 "$JSON" "$BASE/google-oauth-client.json"
  echo "  A browser tab will open. Pick your Google account. \"Google hasn't verified this app\" is"
  echo "  expected (it's your own app): click Continue, then Allow."
  rclone config create "$REMOTE_NAME" drive scope=drive.file client_id="$ID" client_secret="$SECRET" >/dev/null
  chmod 600 "$(rclone config file | tail -1)"
  rclone about "$REMOTE_NAME:" >/dev/null 2>&1 || die "Couldn't reach Google Drive with the new sign-in."
  echo "  Connected."
fi

# --------------------------------------------------------------------------
step "5/7  Full Disk Access"
# Runs `mac-backup --check` exactly the way the scheduler will, and prints its report.
scheduler_check() {
  local tmp_plist out
  tmp_plist="$(mktemp -t mac-backup-check).plist"; out="$(mktemp -t mac-backup-check-out)"
  cat > "$tmp_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL.check</string>
  <key>ProgramArguments</key><array><string>$BASE/bin/mac-backup</string><string>--check</string></array>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$out</string>
  <key>StandardErrorPath</key><string>$out</string>
</dict></plist>
EOF
  launchctl bootout "gui/$UID_NUM/$LABEL.check" 2>/dev/null || true
  launchctl bootstrap "gui/$UID_NUM" "$tmp_plist"
  for _ in $(seq 1 90); do grep -q "sign-in" "$out" 2>/dev/null && break; sleep 1; done
  launchctl bootout "gui/$UID_NUM/$LABEL.check" 2>/dev/null || true
  cat "$out"; rm -f "$tmp_plist" "$out"
}
report="$(scheduler_check)"
if grep -q "Full Disk Access:  *OK" <<<"$report"; then
  echo "  Already granted."
else
  echo "  macOS only lets a background job read Desktop, Documents, Mail, Messages, etc."
  echo "  if you allow it. Grant it to the one small helper, not to Terminal or bash:"
  echo "    System Settings → Privacy & Security → Full Disk Access → +  →  ~/.mac-backup/bin/mac-backup"
  open "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles" 2>/dev/null || true
  open -R "$BASE/bin/mac-backup" 2>/dev/null || true
  read -r -p "  (A Finder window shows the file, so you can drag it into the list.) Press Enter when it's switched on... " _
  report="$(scheduler_check)"
  grep -q "Full Disk Access:  *OK" <<<"$report" \
    || echo "  ⚠️  Full Disk Access isn't working yet. Backups will remind you until it is."
fi
sed 's/^/  /' <<<"$report"

# --------------------------------------------------------------------------
step "6/7  Keep running with the lid closed (optional)"
echo "  While a backup is uploading AND the charger is in, the Mac can stay awake with"
echo "  the lid closed. Normal sleep comes back within seconds when you unplug, pause,"
echo "  or the backup ends. This needs your admin password once, to allow exactly two"
echo "  commands: 'pmset -a disablesleep 1' and 'pmset -a disablesleep 0'."
if [ -f /etc/sudoers.d/mac-backup ]; then
  echo "  Already enabled."
elif ask "  Enable it?"; then
  rule="$(mktemp)"
  printf '# mac-gdrive-backup: keep the Mac awake with the lid closed during backups on AC power.\n%s ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0\n' "$(id -un)" > "$rule"
  /usr/sbin/visudo -cf "$rule" >/dev/null || die "Generated sudoers rule failed validation."
  sudo /usr/bin/install -m 0440 -o root -g wheel "$rule" /etc/sudoers.d/mac-backup
  rm -f "$rule"
  echo "  Enabled."
else
  echo "  Skipped. Closing the lid will pause backups until you open it."
fi

# --------------------------------------------------------------------------
step "7/7  Turning on the schedule"
bash "$BASE/mac-backup.sh" --apply-schedule | sed 's/^/  /'
echo "  Checks at that time daily and at login; backs up every $(setting INTERVAL_DAYS "$BASE/config") days."

cat <<EOF

Done!
  • The first backup starts now. It can take a day or more if you have lots of
    small files (plug in and it keeps going with the lid closed); later monthly
    runs take minutes.
  • Watch it:     open "$APPS/Mac Backup Progress.app"  (gear button = Settings)
  • Preview it:   ~/.mac-backup/mac-backup.sh --dry-run   (log in ~/Library/Logs/mac-backup)
  • Status:       ~/.mac-backup/mac-backup.sh --status
  • Skip folders: edit ~/.mac-backup/filters.txt, or put an empty .nobackup file in a folder.
EOF
