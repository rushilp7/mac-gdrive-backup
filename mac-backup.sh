#!/bin/bash
# Monthly Mac -> Google Drive mirror backup.
#
# Mirrors your home folder (minus caches/junk listed in filters.txt) to
# "MacBackup" in your Google Drive using `rclone sync`: only new/changed files
# are uploaded, and files you deleted on the Mac are removed from the backup
# (they sit in Drive's trash for 30 days first). Before each run it refreshes
# ~/.mac-backup/manifest/ — lists of everything that is skipped (apps,
# extensions, Python packages, ...) so RESTORE.md can tell you how to get it back.
#
# Usage:
#   mac-backup.sh            Scheduled mode (launchd runs this daily + at login):
#                            does nothing unless a backup is due.
#   mac-backup.sh --now      Back up right now (ignores schedule and power).
#   mac-backup.sh --dry-run  Show what would be uploaded/deleted; changes nothing.
#   mac-backup.sh --status   Show when the last backup ran and how it went.
#   mac-backup.sh --check    Test the setup (Drive login, Full Disk Access, internet).
#   mac-backup.sh --reconnect  Sign in to Google again (opens the browser), then
#                            start the backup if it's due. The "Mac Backup Sign-In"
#                            app in ~/Applications runs exactly this.
#
# Google expires the sign-in 7 days after each "Allow" (the Google Cloud app is in
# Testing mode), so each monthly backup normally starts with a notification asking
# you to open "Mac Backup Sign-In". Nothing pops open on its own.

# The whole script is wrapped in { ... } so bash reads it completely before
# running. That makes it safe to edit this file while a backup is in progress.
{
set -o pipefail

# ---------------- settings ----------------
RCLONE_REMOTE="macbackup"  # name of the rclone remote (set up by install.sh)
DRIVE_FOLDER="MacBackup"    # folder in My Drive that holds the mirror
INTERVAL_DAYS=30            # how often to back up
BWLIMIT=""                  # e.g. "08:00,5M 23:00,off" to throttle uploads by day
SHOW_PROGRESS_WINDOW=1      # 1 = open the "Mac Backup Progress" window when a backup starts
KEEP_AWAKE_LID_CLOSED=1     # 1 = keep running with the lid closed (only while uploading on the charger)
PAUSE_ON_BATTERY=0          # 1 = only start on the charger, and pause automatically when unplugged
PAUSE_MAX_HOURS=24          # a paused backup resumes by itself after this long
TRANSFERS=32                # files uploaded in parallel (Drive is slow per file; more = faster)
# ------------------------------------------

REMOTE="$RCLONE_REMOTE:$DRIVE_FOLDER"

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOMEBREW_NO_AUTO_UPDATE=1
[ -n "$HOME" ] || exit 1
BASE="$HOME/.mac-backup"
STATE="$BASE/state"
MANIFEST="$BASE/manifest"
LOGDIR="$HOME/Library/Logs/mac-backup"
LOCK="$STATE/lock"
LABEL="local.mac-backup"
RCLONE="$(command -v rclone)"
mkdir -p "$STATE" "$LOGDIR"

now=$(date +%s)
last_ok=$(cat "$STATE/last-success" 2>/dev/null || echo 0)
last_try=$(cat "$STATE/last-attempt" 2>/dev/null || echo 0)

say()    { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
notify() { osascript -e "display notification \"$2\" with title \"Mac Backup\" subtitle \"$1\"" >/dev/null 2>&1 || true; }
when()   { if [ "$1" -gt 0 ]; then date -r "$1" '+%a %b %-d %Y, %-I:%M %p'; else echo "never"; fi; }
on_ac()  { pmset -g batt | grep -q "AC Power"; }
running_pid() { local p; p=$(cat "$LOCK/pid" 2>/dev/null) && [ -n "$p" ] && kill -0 "$p" 2>/dev/null && echo "$p"; }
latest_log()  { ls -1t "$LOGDIR"/backup-*.log 2>/dev/null | head -1; }

has_remote() { [ -n "$RCLONE" ] && "$RCLONE" listremotes 2>/dev/null | grep -qx "$RCLONE_REMOTE:"; }
online()     { curl -s --max-time 15 -o /dev/null https://www.googleapis.com/; }
signed_in()  { "$RCLONE" about "$RCLONE_REMOTE:" >/dev/null 2>&1; }

# Lid-closed awake mode uses `pmset disablesleep`, allowed without a password by
# /etc/sudoers.d/mac-backup (only "disablesleep 1" and "disablesleep 0").
lid_rule_ok()      { sudo -n -l /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1; }
set_lid()          { sudo -n /usr/bin/pmset -a disablesleep "$1" >/dev/null 2>&1; }
lid_awake_is_on()  { pmset -g 2>/dev/null | grep -q "SleepDisabled[[:space:]]*1"; }

# Runs in the background during a sync. It:
#  - applies Pause/Resume (the progress window creates/removes $STATE/paused),
#  - if PAUSE_ON_BATTERY=1, pauses automatically on battery (unless you chose
#    "Resume anyway" in the window, which creates $STATE/allow-battery),
#  - keeps the Mac from idle-sleeping while uploading, and
#  - keeps it awake with the lid closed only while uploading AND on the charger.
# Unplugging or pausing restores normal sleep within ~3 seconds.
watch_power() {
  local rpid=$1 caf="" lid="" want paused reason stopped=0 lid_ok=0
  [ "$KEEP_AWAKE_LID_CLOSED" = 1 ] && lid_rule_ok && lid_ok=1
  while kill -0 "$rpid" 2>/dev/null; do
    paused=0; reason=""
    if [ -f "$STATE/paused" ]; then
      if [ $(( $(date +%s) - $(stat -f %m "$STATE/paused") )) -ge $((PAUSE_MAX_HOURS*3600)) ]; then
        rm -f "$STATE/paused"; notify "Backup resumed" "It had been paused for ${PAUSE_MAX_HOURS} hours."
      else
        paused=1; reason="from the progress window"
      fi
    fi
    if [ $paused = 0 ] && [ "$PAUSE_ON_BATTERY" = 1 ] && [ ! -f "$STATE/allow-battery" ] && ! on_ac; then
      paused=1; reason="on battery"
    fi
    if [ "$reason" = "on battery" ]; then : > "$STATE/battery-paused"; else rm -f "$STATE/battery-paused"; fi
    if [ $paused = 1 ] && [ $stopped = 0 ]; then kill -STOP "$rpid"; stopped=1; say "Paused ($reason)." >> "$LOG"; fi
    if [ $paused = 0 ] && [ $stopped = 1 ]; then kill -CONT "$rpid"; stopped=0; say "Resumed." >> "$LOG"; fi
    if [ $paused = 0 ]; then
      { [ -n "$caf" ] && kill -0 "$caf" 2>/dev/null; } || { caffeinate -i -s -w "$rpid" & caf=$!; }
    elif [ -n "$caf" ]; then
      kill "$caf" 2>/dev/null; caf=""
    fi
    if [ $lid_ok = 1 ]; then
      if [ $paused = 0 ] && on_ac; then want=1; else want=0; fi
      if [ "$want" != "$lid" ] && set_lid "$want"; then lid=$want; fi
    fi
    sleep 3
  done
  [ -n "$caf" ] && kill "$caf" 2>/dev/null
  [ $lid_ok = 1 ] && set_lid 0
}

cleanup() {
  if [ -n "${RPID:-}" ] && kill -0 "$RPID" 2>/dev/null; then kill -CONT "$RPID"; kill -TERM "$RPID"; fi
  [ -n "${WPID:-}" ] && kill "$WPID" 2>/dev/null
  lid_awake_is_on && set_lid 0
  rm -rf "$LOCK" "$STATE/rc.json" "$STATE/paused" "$STATE/rclone.pid" "$STATE/battery-paused" "$STATE/allow-battery"
}

# Starts rclone with the given args plus the power/pause watcher; returns rclone's exit code.
run_rclone() {
  "$RCLONE" "$@" &
  RPID=$!
  echo "$RPID" > "$STATE/rclone.pid"
  watch_power "$RPID" &
  WPID=$!
  local rc=0
  wait "$RPID" || rc=$?
  wait "$WPID" 2>/dev/null
  RPID=""; WPID=""
  return $rc
}

# True if the log has errors and every one is a file that changed or vanished
# while it was being uploaded (live databases, preferences being rewritten, ...).
only_changing_file_errors() {
  local errs
  errs=$(grep " ERROR : " "$LOG") || return 1
  ! grep -v -E "corrupted on transfer|source file is being updated|failed to open source object|no such file or directory|not deleting (files|directories) as there were IO errors|Attempt [0-9]+/[0-9]+ failed with" <<<"$errs" | grep -q .
}
# Without Full Disk Access these protected folders can't be listed, and the
# backup would silently miss them. (Only folders that exist are tested.)
has_fda() {
  local p
  for p in Library/Mail Library/Messages Library/Safari Desktop Documents; do
    [ -e "$HOME/$p" ] || continue
    ls "$HOME/$p" >/dev/null 2>&1 || return 1
  done
  return 0
}

# ---------- restore lists for everything filters.txt skips ----------
make_restore_lists() {
  local M="$MANIFEST" app n src cask bid ver cfg v rel f ed
  rm -rf "$M" && mkdir -p "$M/python-venvs"

  { sw_vers; echo; for t in node npm python3 rustc docker; do
      command -v "$t" >/dev/null && printf "%-8s %s\n" "$t" "$("$t" --version 2>&1 | head -1)"; done
  } > "$M/system-and-tool-versions.txt" 2>/dev/null

  # Apps, and where each one comes from
  local casks=""
  command -v brew >/dev/null && casks=$(brew info --json=v2 --installed --cask 2>/dev/null |
    jq -r '.casks[] | .token as $t | .artifacts[]? | objects | select(has("app")) | .app[] | strings | "\(.)\t\($t)"' 2>/dev/null)
  {
    printf "%-38s %-14s %s\n" "APP" "VERSION" "HOW TO GET IT BACK"
    for app in /Applications/*.app "$HOME"/Applications/*.app; do
      [ -d "$app" ] || continue
      n=$(basename "$app")
      bid=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app/Contents/Info.plist" 2>/dev/null)
      ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist" 2>/dev/null)
      cask=$(printf '%s\n' "$casks" | awk -F'\t' -v n="$n" '$1==n {print $2; exit}')
      if   [ -d "$app/Contents/_MASReceipt" ]; then src="App Store (Purchased / search \"${n%.app}\")"
      elif [ -n "$cask" ];                     then src="Homebrew: brew install --cask $cask"
      elif [[ "$bid" == com.apple.* ]];        then src="Built into macOS"
      else src="Download from the developer's website"; fi
      printf "%-38s %-14s %s\n" "${n%.app}" "${ver:0:14}" "$src"
    done
  } > "$M/applications.txt"

  command -v brew >/dev/null && brew bundle dump --force --file="$M/Brewfile" >/dev/null 2>&1

  # Editor extensions (the extensions themselves are skipped; settings are backed up)
  for ed in .vscode .cursor .antigravity .antigravity-ide; do
    f="$HOME/$ed/extensions/extensions.json"
    [ -f "$f" ] && jq -r '.[].identifier.id' "$f" 2>/dev/null | sort -u > "$M/extensions-${ed#.}.txt"
  done

  # Python virtualenvs (skipped) -> one requirements file each
  find "$HOME" -xdev \( -path "$HOME/Library" -o -path "$HOME/.Trash" -o -name node_modules \) -prune \
       -o -name pyvenv.cfg -print 2>/dev/null |
  while IFS= read -r cfg; do
    v=$(dirname "$cfg"); rel=${v#"$HOME"/}
    f="$M/python-venvs/$(printf '%s' "$rel" | tr '/ ' '__').txt"
    {
      echo "# Virtualenv: ~/$rel   ($(grep -m1 -E '^version' "$cfg"))"
      echo "# Recreate:   python3 -m venv \"\$HOME/$rel\" && \"\$HOME/$rel/bin/pip\" install -r \"$(basename "$f")\""
      if ! "$v/bin/python" -m pip list --format=freeze 2>/dev/null; then
        ls "$v"/lib/python*/site-packages 2>/dev/null | sed -n 's/^\(.*\)-\([^-]*\)\.dist-info$/\1==\2/p'
      fi
    } > "$f"
  done

  # pip --user packages in ~/Library/Python (skipped) -> one list per Python version
  for sp in "$HOME"/Library/Python/*/lib/python/site-packages; do
    [ -d "$sp" ] || continue
    ver=$(basename "$(dirname "$(dirname "$(dirname "$sp")")")")
    {
      echo "# pip --user packages for Python $ver"
      echo "# Reinstall:  python$ver -m pip install --user -r python-user-packages-$ver.txt"
      ls "$sp" | sed -n 's/^\(.*\)-\([^-]*\)\.dist-info$/\1==\2/p'
    } > "$M/python-user-packages-$ver.txt"
  done

  # Node projects (node_modules skipped; package.json + lockfiles are backed up)
  find "$HOME" -xdev \( -path "$HOME/Library" -o -path "$HOME/.Trash" -o -path "$HOME/.npm" -o -path "$HOME/.vscode" \
       -o -path "$HOME/.cursor" -o -path "$HOME/.antigravity" -o -path "$HOME/.antigravity-ide" \) -prune \
       -o -type d -name node_modules -prune -print 2>/dev/null | sed "s|/node_modules\$||; s|^$HOME|~|" > "$M/node-projects.txt"
  command -v npm >/dev/null && npm ls -g --depth=0 > "$M/npm-global-packages.txt" 2>/dev/null

  # Rust
  command -v rustup >/dev/null && { rustup toolchain list; echo; rustup target list --installed; } > "$M/rust-toolchains.txt" 2>/dev/null
  command -v cargo  >/dev/null && cargo install --list > "$M/cargo-installed.txt" 2>/dev/null

  # Docker (the VM disk is skipped)
  if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
    { echo "## Images"; docker image ls; echo; echo "## Volumes (DATA IN THESE IS NOT BACKED UP)"; docker volume ls; echo; echo "## Containers"; docker ps -a; } > "$M/docker.txt" 2>&1
  else
    echo "Docker wasn't running at backup time, so images/volumes couldn't be listed." > "$M/docker.txt"
  fi

  # Steam games
  ls -1 "$HOME/Library/Application Support/Steam/steamapps/common" > "$M/steam-games.txt" 2>/dev/null
  return 0
}

mode=scheduled
dry=""
case "${1:-}" in
  "")        ;;
  --now)     mode=now ;;
  --dry-run) mode=now; dry="--dry-run" ;;
  --check)
    rc=0
    if has_remote; then echo "rclone remote:           OK"; else echo "rclone remote:           MISSING"; rc=1; fi
    if has_fda;    then echo "Full Disk Access:        OK"; else echo "Full Disk Access:        MISSING"; rc=1; fi
    if online;     then echo "Internet:                OK"; else echo "Internet:                OFFLINE"; rc=1; fi
    if has_remote && signed_in; then echo "Google Drive sign-in:    OK"; else echo "Google Drive sign-in:    EXPIRED/FAILED (run --reconnect)"; rc=1; fi
    exit $rc ;;
  --reconnect)
    has_remote || { echo "The rclone remote '$RCLONE_REMOTE' isn't set up (run install.sh)."; exit 1; }
    echo "Opening Google sign-in in your browser... (choose your account, then Continue/Allow)"
    if "$RCLONE" config update "$RCLONE_REMOTE" scope=drive.file >/dev/null 2>&1 && signed_in; then
      echo "Signed in. Google keeps this sign-in for 7 days."
      if [ $((now - last_ok)) -ge $((INTERVAL_DAYS*86400 - 43200)) ]; then
        notify "Signed in" "Backup starting now."
        launchctl kickstart "gui/$(id -u)/$LABEL" >/dev/null 2>&1
      else
        notify "Signed in" "Next backup due $(when $((last_ok + INTERVAL_DAYS*86400)))."
      fi
      exit 0
    fi
    echo "Sign-in didn't complete."; notify "Sign-in failed" "Open Mac Backup Sign-In to try again."
    exit 1 ;;
  --status)
    echo "Last successful backup: $(when "$last_ok")"
    if [ "$last_ok" -eq 0 ]; then
      echo "Next backup:            at the next daily check (8 PM or login)"
    else
      echo "Next backup due:        $(when $((last_ok + INTERVAL_DAYS*86400))) (at the daily check)"
    fi
    if [ "$last_try" -gt "$last_ok" ]; then echo "Last attempt FAILED:    $(when "$last_try") (retries at the next daily check)"; fi
    if p=$(running_pid); then
      if [ -f "$STATE/paused" ]; then echo "Status:                 BACKUP PAUSED (pid $p)"
      elif [ -f "$STATE/battery-paused" ]; then echo "Status:                 BACKUP PAUSED - on battery, continues when plugged in (pid $p)"
      else echo "Status:                 BACKUP RUNNING NOW (pid $p)"; fi
    fi
    if lid_awake_is_on; then echo "Lid-closed awake:       ON (backup uploading on the charger)"; fi
    if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then echo "Scheduler:              active"; else echo "Scheduler:              NOT LOADED"; fi
    if l=$(latest_log) && [ -n "$l" ]; then
      echo "Latest log:             $l"
      grep -E "^(Transferred|Checks|Deleted|Errors|Elapsed time):" "$l" | tail -6 | sed 's/^/    /'
    fi
    exit 0 ;;
  *) echo "usage: $0 [--now | --dry-run | --status | --check]" >&2; exit 2 ;;
esac

# ---------- scheduled mode: is a backup due? ----------
if [ "$mode" = scheduled ]; then
  # Safety net: if a backup was killed abruptly, make sure normal sleep is back.
  if ! running_pid >/dev/null && lid_awake_is_on && lid_rule_ok; then set_lid 0; say "Restored normal sleep."; fi
  # (12h of slack so the daily check doesn't slip a day due to timing jitter)
  [ $((now - last_ok)) -lt $((INTERVAL_DAYS*86400 - 43200)) ] && exit 0
  online || { say "Backup is due, but there's no internet; will check again tomorrow."; exit 0; }
  if has_remote && ! signed_in; then
    say "Backup is due, but the Google sign-in has expired; asked you to sign in."
    notify "Monthly backup needs a quick sign-in" "Cmd-Space, open \\\"Mac Backup Sign-In\\\", click Allow."
    exit 0
  fi
  if [ "$PAUSE_ON_BATTERY" = 1 ] && ! on_ac; then
    say "Backup is due, but the Mac is on battery; will check again tomorrow."; exit 0
  fi
fi

# ---------- single instance ----------
if ! mkdir "$LOCK" 2>/dev/null; then
  if p=$(running_pid); then say "A backup is already running (pid $p)."; exit 0; fi
  rm -rf "$LOCK"; mkdir "$LOCK" || exit 1
fi
echo $$ > "$LOCK/pid"
rm -f "$STATE/paused"
trap cleanup EXIT
trap 'exit 143' TERM INT HUP

# ---------- preflight ----------
if ! has_remote; then
  say "rclone or its '$RCLONE_REMOTE' remote is missing."
  notify "Setup incomplete" "rclone remote '$RCLONE_REMOTE' is not configured."
  echo "$now" > "$STATE/last-attempt"; exit 1
fi
if ! has_fda; then
  say "No Full Disk Access - aborting."
  notify "Needs Full Disk Access" "Add ~/.mac-backup/bin/mac-backup in System Settings > Privacy & Security > Full Disk Access."
  echo "$now" > "$STATE/last-attempt"; exit 1
fi
if ! online; then   # offline isn't a failure; just try again at the next check
  say "No internet connection; will try again later."
  exit 0
fi

# ---------- refresh restore lists, then sync ----------
LOG="$LOGDIR/backup-$(date +%Y-%m-%d_%H%M%S).log"
ls -1t "$LOGDIR"/backup-*.log 2>/dev/null | tail -n +13 | xargs rm -f   # keep the last 12 logs
say "Starting backup ($mode${dry:+, dry run}) -> $REMOTE" | tee -a "$LOG"

# Live progress: rclone serves stats on a local, password-protected port that the
# "Mac Backup Progress" window reads (fresh random password every run).
RC_PORT=55720
while lsof -nP -iTCP:"$RC_PORT" -sTCP:LISTEN >/dev/null 2>&1; do RC_PORT=$((RC_PORT + 1)); done
export RCLONE_RC_USER="macbackup" RCLONE_RC_PASS="$(openssl rand -hex 24)"
( umask 077; printf '{"url":"http://127.0.0.1:%s/","user":"%s","pass":"%s"}\n' \
    "$RC_PORT" "$RCLONE_RC_USER" "$RCLONE_RC_PASS" > "$STATE/rc.json" )
PROGRESS_APP="$HOME/Applications/Mac Backup Progress.app"
if [ "$SHOW_PROGRESS_WINDOW" = 1 ] && [ -d "$PROGRESS_APP" ]; then
  open -g "$PROGRESS_APP" >/dev/null 2>&1 || true   # -g: open in background, don't steal focus
fi

make_restore_lists
say "Restore lists refreshed in $MANIFEST" >> "$LOG"

args=(sync "$HOME" "$REMOTE"
  --filter-from "$BASE/filters.txt"
  --exclude-if-present .nobackup
  --exclude-if-present pyvenv.cfg
  --links                      # store symlinks as small .rclonelink files
  --one-file-system
  --local-no-check-updated     # don't fail on files that change mid-upload (databases, logs)
  --no-update-dir-modtime      # setting folder dates costs one Drive call per folder
  --max-backlog 1000000        # let the queue grow so file totals/ETA are accurate
  --rc --rc-addr "127.0.0.1:$RC_PORT"
  --transfers "$TRANSFERS" --checkers "$TRANSFERS"
                               # (No --fast-list: on Drive it lists everything before uploading anything.)
  --drive-pacer-min-sleep 10ms --drive-pacer-burst 200
  --drive-chunk-size 16M       # memory per large upload; keeps 32 parallel uploads light
  --retries 3 --retries-sleep 30s --low-level-retries 20
  --stats 15m
  --log-level INFO --log-file "$LOG")
[ -n "$dry" ] && args+=("$dry")
[ -n "$BWLIMIT" ] && args+=(--bwlimit "$BWLIMIT")

rc=0
run_rclone "${args[@]}" || rc=$?

# Files that change while they upload (open databases, preferences) make rclone
# report errors, and after any error it won't mirror deletions. If those are
# the only errors, run one quick follow-up pass that retries them and does
# mirror deletions; whatever is still changing gets picked up next month.
warn=""
if [ $rc -ne 0 ] && [ -z "$dry" ] && only_changing_file_errors; then
  say "Only files that were changing during the backup failed; running a quick follow-up pass." >> "$LOG"
  rc2=0
  run_rclone "${args[@]}" --ignore-errors --retries 1 || rc2=$?
  if [ $rc2 -eq 0 ] || only_changing_file_errors; then
    rc=0
    warn=" A few files that kept changing (e.g. open databases) will be picked up next time."
  fi
fi

summary=$(grep -E "^(Transferred|Deleted|Errors):" "$LOG" | tail -4 | tr -s ' ' | paste -sd ';' -)
if [ -n "$dry" ]; then
  say "Dry run finished (exit $rc). See $LOG" | tee -a "$LOG"
  exit $rc
fi

# Put the restore guide at the top of the backup folder so it's easy to find.
"$RCLONE" copyto "$BASE/RESTORE.md" "$REMOTE/HOW TO RESTORE.md" --log-file "$LOG" --log-level NOTICE

echo "$now" > "$STATE/last-attempt"
if [ $rc -eq 0 ]; then
  echo "$now" > "$STATE/last-success"
  say "Backup finished OK.$warn $summary" | tee -a "$LOG"
  notify "Backup complete" "Your Mac is backed up to Google Drive."
else
  say "Backup FAILED (rclone exit $rc). $summary" | tee -a "$LOG"
  notify "Backup didn't finish" "Will retry at tomorrow's check. Log: ~/Library/Logs/mac-backup"
fi
exit $rc
}
