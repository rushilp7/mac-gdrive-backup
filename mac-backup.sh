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
#                            does nothing unless a backup is due, or you clicked
#                            "Back up now" in the Mac Backup window.
#   mac-backup.sh --now      Back up right now (ignores schedule and power).
#   mac-backup.sh --dry-run  Show what would be uploaded/deleted; changes nothing.
#   mac-backup.sh --status   Show when the last backup ran and how it went.
#   mac-backup.sh --check    Test the setup (Drive login, Full Disk Access, internet).
#   mac-backup.sh --reconnect  Sign in to Google again (opens the browser), then
#                            start the backup if it's due. The "Mac Backup Sign-In"
#                            app in ~/Applications runs exactly this.
#   mac-backup.sh --apply-schedule   Apply CHECK_HOUR/CHECK_MINUTE to the scheduler.
#   mac-backup.sh --enable-lid-mode  Ask for your admin password once to allow
#                            lid-closed backups (see KEEP_AWAKE_LID_CLOSED).
#
# Google expires the sign-in 7 days after each "Allow" (the Google Cloud app is in
# Testing mode), so each monthly backup normally starts with a notification asking
# you to open "Mac Backup Sign-In". Nothing pops open on its own.

# The whole script is wrapped in { ... } so bash reads it completely before
# running. That makes it safe to edit this file while a backup is in progress.
{
set -o pipefail

# ---------------- default settings ----------------
# Change these in Mac Backup's Settings window, or in ~/.mac-backup/config
# (same KEY="value" lines), which overrides the defaults below.
RCLONE_REMOTE="macbackup"   # name of the rclone remote (set up by install.sh)
DRIVE_FOLDER="MacBackup"    # folder in My Drive that holds the mirror
INTERVAL_DAYS=30            # how often to back up
CHECK_HOUR=20               # time of the daily "is a backup due?" check
CHECK_MINUTE=0
BWLIMIT=""                  # e.g. "5M", or "08:00,5M 23:00,off" to limit only by day
TRANSFERS=32                # files uploaded in parallel (Drive throttles above ~32)
FIRST_BACKUP_STREAMS=8      # parallel uploads for the first, big backup (1 = off)
SHOW_PROGRESS_WINDOW=1      # 1 = open the "Mac Backup Progress" window when a backup starts
KEEP_AWAKE_LID_CLOSED=1     # 1 = keep running with the lid closed (only while uploading on the charger)
PAUSE_ON_BATTERY=0          # 1 = only start on the charger, and pause automatically when unplugged
PAUSE_MAX_HOURS=24          # a paused backup resumes by itself after this long
# ---------------------------------------------------

[ -n "$HOME" ] || exit 1
BASE="$HOME/.mac-backup"
CONFIG="$BASE/config"
STATE="$BASE/state"
MANIFEST="$BASE/manifest"
LOGDIR="$HOME/Library/Logs/mac-backup"
LOCK="$STATE/lock"
LABEL="local.mac-backup"

# Reads KEY="value" lines from the config file. Only the settings above are
# accepted, and the file is parsed, never executed.
load_config() {
  local line k v known=" RCLONE_REMOTE DRIVE_FOLDER INTERVAL_DAYS CHECK_HOUR CHECK_MINUTE BWLIMIT TRANSFERS FIRST_BACKUP_STREAMS SHOW_PROGRESS_WINDOW KEEP_AWAKE_LID_CLOSED PAUSE_ON_BATTERY PAUSE_MAX_HOURS "
  local re_line='^[[:space:]]*([A-Z_]+)=(.*)$' re_dq='^"([^"]*)"' re_sq="^'([^']*)'"
  [ -f "$CONFIG" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ $re_line ]] || continue
    k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    case "$known" in *" $k "*) ;; *) continue ;; esac
    if   [[ "$v" =~ $re_dq ]]; then v=${BASH_REMATCH[1]}
    elif [[ "$v" =~ $re_sq ]]; then v=${BASH_REMATCH[1]}
    else v=${v%%[[:space:]#]*}; fi
    printf -v "$k" '%s' "$v"
  done < "$CONFIG"
}
# Numbers outside their range fall back to the default.
check_number() {  # name min max default
  local v=${!1}
  if ! [[ "$v" =~ ^[0-9]+$ ]] || [ "$v" -lt "$2" ] || [ "$v" -gt "$3" ]; then printf -v "$1" '%s' "$4"; fi
}
load_config
check_number INTERVAL_DAYS 1 365 30
check_number CHECK_HOUR 0 23 20
check_number CHECK_MINUTE 0 59 0
check_number TRANSFERS 1 64 32
check_number FIRST_BACKUP_STREAMS 1 16 8
check_number SHOW_PROGRESS_WINDOW 0 1 1
check_number KEEP_AWAKE_LID_CLOSED 0 1 1
check_number PAUSE_ON_BATTERY 0 1 0
check_number PAUSE_MAX_HOURS 1 720 24
REMOTE="$RCLONE_REMOTE:$DRIVE_FOLDER"

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HOMEBREW_NO_AUTO_UPDATE=1
RCLONE="$(command -v rclone)"
mkdir -p "$STATE" "$LOGDIR"

now=$(date +%s)
last_ok=$(cat "$STATE/last-success" 2>/dev/null || echo 0)
last_try=$(cat "$STATE/last-attempt" 2>/dev/null || echo 0)

say()    { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
notify() { osascript -e "display notification \"$2\" with title \"Mac Backup\" subtitle \"$1\"" >/dev/null 2>&1 || true; }
when()   { if [ "$1" -gt 0 ]; then date -r "$1" '+%a %b %-d %Y, %-I:%M %p'; else echo "never"; fi; }
check_time() { date -j -f '%H:%M' "$CHECK_HOUR:$CHECK_MINUTE" '+%-I:%M %p' 2>/dev/null; }
on_ac()  { grep -q "AC Power" <<<"$(pmset -g batt)"; }
running_pid() { local p; p=$(cat "$LOCK/pid" 2>/dev/null) && [ -n "$p" ] && kill -0 "$p" 2>/dev/null && echo "$p"; }
latest_log()  { ls -1t "$LOGDIR"/backup-*.log 2>/dev/null | grep -v -- '-fast\.log$' | head -1; }

has_remote() { [ -n "$RCLONE" ] && grep -qx "$RCLONE_REMOTE:" <<<"$("$RCLONE" listremotes 2>/dev/null)"; }
online()     { curl -s --max-time 15 -o /dev/null https://www.googleapis.com/; }
signed_in()  { "$RCLONE" about "$RCLONE_REMOTE:" >/dev/null 2>&1; }

# Lid-closed awake mode uses `pmset disablesleep`, allowed without a password by
# /etc/sudoers.d/mac-backup (only "disablesleep 1" and "disablesleep 0").
lid_rule_ok()      { sudo -n -l /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1; }
set_lid()          { sudo -n /usr/bin/pmset -a disablesleep "$1" >/dev/null 2>&1; }
lid_awake_is_on()  { grep -q "SleepDisabled[[:space:]]*1" <<<"$(pmset -g 2>/dev/null)"; }

# Runs in the background while rclone uploads (args: the rclone PIDs). It:
#  - applies Pause/Resume (the progress window creates/removes $STATE/paused),
#  - if PAUSE_ON_BATTERY=1, pauses automatically on battery (unless you chose
#    "Resume anyway" in the window, which creates $STATE/allow-battery),
#  - keeps the Mac from idle-sleeping while uploading, and
#  - keeps it awake with the lid closed only while uploading AND on the charger.
# Unplugging or pausing restores normal sleep within ~3 seconds.
watch_power() {
  local caf="" lid="" want paused reason stopped=0 lid_ok=0 p alive
  [ "$KEEP_AWAKE_LID_CLOSED" = 1 ] && lid_rule_ok && lid_ok=1
  while :; do
    alive=0; for p in "$@"; do if kill -0 "$p" 2>/dev/null; then alive=1; break; fi; done
    [ $alive = 1 ] || break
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
    if [ $paused = 1 ] && [ $stopped = 0 ]; then kill -STOP "$@" 2>/dev/null; stopped=1; say "Paused ($reason)." >> "$LOG"; fi
    if [ $paused = 0 ] && [ $stopped = 1 ]; then kill -CONT "$@" 2>/dev/null; stopped=0; say "Resumed." >> "$LOG"; fi
    if [ $paused = 0 ]; then
      { [ -n "$caf" ] && kill -0 "$caf" 2>/dev/null; } || { caffeinate -i -s -w "$p" & caf=$!; }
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

RPIDS=()
cleanup() {
  local p
  for p in "${RPIDS[@]}"; do kill -0 "$p" 2>/dev/null && { kill -CONT "$p"; kill -TERM "$p"; }; done
  [ -n "${WPID:-}" ] && kill "$WPID" 2>/dev/null
  lid_awake_is_on && set_lid 0
  rm -rf "$LOCK" "$STATE/rc.json" "$STATE/paused" "$STATE/rclone.pid" "$STATE/battery-paused" "$STATE/allow-battery" "$STATE"/fast-*
}

# Live progress: each rclone serves stats on a local, password-protected port
# that the "Mac Backup Progress" window reads (fresh random password every run).
export RCLONE_RC_USER="macbackup" RCLONE_RC_PASS="$(openssl rand -hex 24)"
USED_PORTS=" "
free_port() {
  local p=55720
  while case "$USED_PORTS" in *" $p "*) true ;; *) false ;; esac || lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; do
    p=$((p + 1))
  done
  USED_PORTS="$USED_PORTS$p "; echo "$p"
}
write_rc_json() {  # args: ports
  local p urls=""
  for p in "$@"; do urls="$urls${urls:+,}\"http://127.0.0.1:$p/\""; done
  ( umask 077; printf '{"url":"http://127.0.0.1:%s/","urls":[%s],"user":"%s","pass":"%s"}\n' \
      "$1" "$urls" "$RCLONE_RC_USER" "$RCLONE_RC_PASS" > "$STATE/rc.json" )
}

# start_rclone ARGS... starts one rclone in the background; wait_rclones then
# waits for all of them under the power/pause watcher and returns the first
# non-zero exit code.
start_rclone() { "$RCLONE" "$@" & RPIDS+=($!); }
wait_rclones() {
  local rc=0 r p
  echo "${RPIDS[*]}" > "$STATE/rclone.pid"
  watch_power "${RPIDS[@]}" &
  WPID=$!
  for p in "${RPIDS[@]}"; do r=0; wait "$p" || r=$?; [ $rc -eq 0 ] && rc=$r; done
  wait "$WPID" 2>/dev/null
  RPIDS=(); WPID=""
  return $rc
}

# Lines in the log so far; an rclone run's own lines start after this.
log_lines() { if [ -f "$LOG" ]; then wc -l < "$LOG" | tr -d ' '; else echo 0; fi; }
# Errors from the last attempt of the rclone run whose lines start at line $1.
# (rclone retries the whole sync; earlier attempts' errors no longer matter.)
last_attempt_errors() {
  awk -v from="$1" 'NR < from || !/ ERROR : / { next }
    /Attempt [0-9]+\/[0-9]+ failed with/ { last = cur; cur = ""; next }
    { cur = cur $0 "\n" }
    END { printf "%s%s", last, cur }' "$LOG"
}
# True if that attempt had errors and every one is a file that changed or
# vanished while it was being uploaded (live databases, preferences, ...).
# Network and Drive errors don't count: the backup is then retried tomorrow.
only_changing_file_errors() {
  local errs
  errs=$(last_attempt_errors "$1")
  [ -n "$errs" ] || return 1
  [ -z "$(grep -v -E "corrupted on transfer|source file is being updated|failed to open source object|no such file or directory|error reading source directory: directory not found|not deleting (files|directories) as there were IO errors" <<<"$errs")" ]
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

# ---------- fast first backup ----------
# Each rclone process creates Google Drive folders one at a time, so a first
# backup of a tree with many small folders crawls (Messages, for example, keeps
# every attachment in its own folder: ~0.5 files/s). Several rclone processes
# working on separate groups of folders go many times faster. This phase only
# copies (it never deletes); the normal sync afterwards makes the mirror exact and
# catches anything this phase missed or that changed meanwhile.

# Common flags for every rclone that reads the home folder.
SCAN_ARGS=(--exclude-if-present .nobackup --exclude-if-present pyvenv.cfg
  --links                      # store symlinks as small .rclonelink files
  --one-file-system)
UPLOAD_ARGS=(--local-no-check-updated     # don't fail on files that change mid-upload (databases, logs)
  --no-update-dir-modtime      # setting folder dates costs one Drive call per folder
  --drive-pacer-min-sleep 10ms --drive-pacer-burst 200
  --drive-chunk-size 16M       # memory per large upload; keeps many parallel uploads light
  --low-level-retries 20)

# Reads file paths (relative to $HOME) on stdin and splits them into about N
# groups of folders with similar amounts of work. Work = files + 2 per folder,
# since a new Drive folder costs about two slow, one-at-a-time requests. Prints:
#   M<TAB>folder         a shared parent folder to create on Drive first
#   G<TAB>n<TAB>folder   folder belongs to upload group n
# Files lying directly in a split folder belong to no group; the "rest" upload
# takes them.
plan_groups() {
  awk -v N="$1" -v MIN=2000 -v MAXD=12 -v DIRW=2 '
    { n = split($0, f, "/"); p = ""
      for (i = 1; i < n && i <= MAXD; i++) {
        q = (i == 1) ? f[i] : p "/" f[i]; pre[i] = q
        if (!(q in w)) { kids[p] = kids[p] "\034" q; for (j = 1; j <= i; j++) w[pre[j]] += DIRW; W += DIRW }
        p = q
      }
      for (j = 1; j < n && j <= MAXD; j++) w[pre[j]] += 1
      W += 1
    }
    # Split folder d: big subfolders are split further, the others become units.
    function walk(d,   arr, n, i, c, deeper) {
      n = split(substr(kids[d], 2), arr, "\034"); deeper = 0
      for (i = 1; i <= n; i++) {
        c = arr[i]
        if (w[c] > target && (c in kids)) { walk(c); deeper = 1 }
        else printf "U\t%d\t%s\n", w[c], c
      }
      if (!deeper && d != "") printf "M\t%s\n", d
    }
    END {
      if (N < 2 || W < 2 * MIN) exit
      target = W / (4 * N); if (target < MIN) target = MIN   # small units pack into N even groups
      walk("")
    }' |
  sort -t "$(printf '\t')" -k1,1 -k2,2nr |
  awk -F '\t' -v N="$1" '
    $1 == "M" { print; next }
    { b = 1; for (i = 2; i <= N; i++) if (load[i] < load[b]) b = i   # least-loaded group
      load[b] += $2; printf "G\t%d\t%s\n", b, $3 }'
}
glob_escape() { sed 's/[][*?{}\\]/\\&/g'; }

fast_first_backup() {
  local plan="$STATE/fast-plan.txt" list="$STATE/fast-files.txt" fastlog="${LOG%.log}-fast.log"
  local g d t f ports=() groups per
  say "Planning a fast first upload (up to $FIRST_BACKUP_STREAMS parallel streams)..." >> "$LOG"
  "$RCLONE" lsf -R --files-only "$HOME" --filter-from "$BASE/filters.txt" "${SCAN_ARGS[@]}" > "$list" 2>/dev/null
  plan_groups "$FIRST_BACKUP_STREAMS" < "$list" > "$plan"; rm -f "$list"
  groups=$(awk -F '\t' '$1 == "G" {print $2}' "$plan" | sort -un)
  if [ -z "$groups" ]; then rm -f "$plan"; say "Small enough for a single stream." >> "$LOG"; return 0; fi

  # Create the shared parent folders one at a time, so two parallel uploads can
  # never create the same Drive folder twice. (Each group's own folders belong
  # to that group alone.)
  "$RCLONE" mkdir "$REMOTE" --log-file "$fastlog" --log-level NOTICE
  while IFS=$'\t' read -r t d; do
    "$RCLONE" mkdir "$REMOTE/$d" --log-file "$fastlog" --log-level NOTICE
  done < <(grep '^M' "$plan")

  for g in $groups; do
    { cat "$BASE/filters.txt"; echo
      awk -F '\t' -v g="$g" '$1 == "G" && $2 == g {print $3}' "$plan" | glob_escape | sed 's|^|+ /|; s|$|/**|'
      echo "- **"; } > "$STATE/fast-$g.filter"
  done
  { cat "$BASE/filters.txt"; echo
    awk -F '\t' '$1 == "G" {print $3}' "$plan" | glob_escape | sed 's|^|- /|; s|$|/**|'; } > "$STATE/fast-rest.filter"

  set -- "$STATE"/fast-*.filter
  per=$(( (TRANSFERS + $# - 1) / $# )); [ $per -lt 4 ] && per=4
  say "Uploading in $# parallel streams ($per files at a time each)." >> "$LOG"
  for f in "$@"; do
    ports+=("$(free_port)")
    start_rclone copy "$HOME" "$REMOTE" --filter-from "$f" "${SCAN_ARGS[@]}" "${UPLOAD_ARGS[@]}" \
      --transfers "$per" --checkers 8 --retries 1 \
      --rc --rc-addr "127.0.0.1:${ports[${#ports[@]}-1]}" \
      --stats 15m --log-level INFO --log-file "$fastlog"
  done
  write_rc_json "${ports[@]}"
  wait_rclones || say "Some parallel uploads reported errors; the full sync next retries them." >> "$LOG"
  rm -f "$plan" "$STATE"/fast-*.filter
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
      if [ $((now - last_ok)) -ge $((INTERVAL_DAYS*86400 - 43200)) ] || [ -f "$STATE/run-now" ]; then
        notify "Signed in" "Backup starting now."
        launchctl kickstart "gui/$(id -u)/$LABEL" >/dev/null 2>&1
      else
        notify "Signed in" "Next backup due $(when $((last_ok + INTERVAL_DAYS*86400)))."
      fi
      exit 0
    fi
    echo "Sign-in didn't complete."; notify "Sign-in failed" "Open Mac Backup Sign-In to try again."
    exit 1 ;;
  --apply-schedule)
    if p=$(running_pid); then echo "A backup is running (pid $p); change the schedule after it finishes."; exit 1; fi
    tpl="$BASE/src/$LABEL.plist"; plist="$HOME/Library/LaunchAgents/$LABEL.plist"
    [ -f "$tpl" ] || { echo "Missing $tpl; run install.sh again."; exit 1; }
    sed "s|__HOME__|$HOME|g" "$tpl" > "$plist.tmp" &&
      plutil -replace StartCalendarInterval.Hour -integer "$CHECK_HOUR" "$plist.tmp" &&
      plutil -replace StartCalendarInterval.Minute -integer "$CHECK_MINUTE" "$plist.tmp" &&
      plutil -lint -s "$plist.tmp" && mv "$plist.tmp" "$plist" || { rm -f "$plist.tmp"; exit 1; }
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
    launchctl bootstrap "gui/$(id -u)" "$plist" || exit 1
    echo "Daily check now runs at $(check_time)."
    exit 0 ;;
  --enable-lid-mode)
    if lid_rule_ok; then echo "Lid-closed mode is already allowed."; exit 0; fi
    rule=$(mktemp -t mac-backup-sudoers) || exit 1
    printf '# mac-gdrive-backup: keep the Mac awake with the lid closed during backups on AC power.\n%s ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0\n' "$(id -un)" > "$rule"
    chmod 644 "$rule"
    osascript -e "do shell script \"/usr/sbin/visudo -cf '$rule' && /usr/bin/install -m 0440 -o root -g wheel '$rule' /etc/sudoers.d/mac-backup\" with prompt \"Mac Backup wants to keep your Mac awake with the lid closed while a backup uploads on the charger.\" with administrator privileges" >/dev/null 2>&1
    rm -f "$rule"
    if lid_rule_ok; then echo "Lid-closed mode allowed."; exit 0; fi
    echo "Not allowed (cancelled?)."; exit 1 ;;
  --status)
    echo "Last successful backup: $(when "$last_ok")"
    if [ -f "$STATE/run-now" ]; then
      echo "Next backup:            starting now (you clicked Back up now)"
    elif [ "$last_ok" -eq 0 ]; then
      echo "Next backup:            at the next daily check ($(check_time) or login)"
    else
      echo "Next backup due:        $(when $((last_ok + INTERVAL_DAYS*86400))) (at the daily check, $(check_time))"
    fi
    if [ "$last_try" -gt "$last_ok" ]; then echo "Last attempt FAILED:    $(when "$last_try") (retries at the next daily check)"; fi
    if p=$(running_pid); then
      if [ -f "$STATE/paused" ]; then echo "Status:                 BACKUP PAUSED (pid $p)"
      elif [ -f "$STATE/battery-paused" ]; then echo "Status:                 BACKUP PAUSED - on battery, continues when plugged in (pid $p)"
      else echo "Status:                 BACKUP RUNNING NOW (pid $p)"; fi
    fi
    if lid_awake_is_on; then echo "Lid-closed awake:       ON (backup uploading on the charger)"; fi
    if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then echo "Scheduler:              active"; else echo "Scheduler:              NOT LOADED"; fi
    echo "Settings:               every $INTERVAL_DAYS days to $REMOTE; ${TRANSFERS} uploads at a time${BWLIMIT:+; limit $BWLIMIT}"
    if l=$(latest_log) && [ -n "$l" ]; then
      echo "Latest log:             $l"
      grep -E "^(Transferred|Checks|Deleted|Errors|Elapsed time):" "$l" | tail -6 | sed 's/^/    /'
    fi
    exit 0 ;;
  *) echo "usage: $0 [--now | --dry-run | --status | --check | --reconnect | --apply-schedule | --enable-lid-mode]" >&2; exit 2 ;;
esac

# ---------- scheduled mode: is a backup due? ----------
if [ "$mode" = scheduled ]; then
  # Safety net: if a backup was killed abruptly, make sure normal sleep is back.
  if ! running_pid >/dev/null && lid_awake_is_on && lid_rule_ok; then set_lid 0; say "Restored normal sleep."; fi
  asked=0; [ -f "$STATE/run-now" ] && asked=1     # "Back up now" in the Mac Backup window
  # (12h of slack so the daily check doesn't slip a day due to timing jitter)
  [ $asked = 0 ] && [ $((now - last_ok)) -lt $((INTERVAL_DAYS*86400 - 43200)) ] && exit 0
  online || { say "Backup is due, but there's no internet; will check again tomorrow."; exit 0; }
  if has_remote && ! signed_in; then
    say "Backup is due, but the Google sign-in has expired; asked you to sign in."
    notify "Backup needs a quick sign-in" "Cmd-Space, open \\\"Mac Backup Sign-In\\\", click Allow."
    exit 0
  fi
  if [ $asked = 0 ] && [ "$PAUSE_ON_BATTERY" = 1 ] && ! on_ac; then
    say "Backup is due, but the Mac is on battery; will check again tomorrow."; exit 0
  fi
  [ $asked = 1 ] && mode="requested from the Mac Backup window"
fi

# ---------- single instance ----------
if ! mkdir "$LOCK" 2>/dev/null; then
  if p=$(running_pid); then say "A backup is already running (pid $p)."; exit 0; fi
  rm -rf "$LOCK"; mkdir "$LOCK" || exit 1
fi
echo $$ > "$LOCK/pid"
rm -f "$STATE/paused" "$STATE/run-now"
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
ls -1t "$LOGDIR"/backup-*.log 2>/dev/null | tail -n +25 | xargs rm -f   # keep the last 12 runs (2 logs each at most)
say "Starting backup ($mode${dry:+, dry run}) -> $REMOTE" | tee -a "$LOG"

RC_PORT=$(free_port)
write_rc_json "$RC_PORT"   # so the window shows "Getting ready" right away
PROGRESS_APP="$HOME/Applications/Mac Backup Progress.app"
if [ "$SHOW_PROGRESS_WINDOW" = 1 ] && [ -d "$PROGRESS_APP" ]; then
  open -g "$PROGRESS_APP" >/dev/null 2>&1 || true   # -g: open in background, don't steal focus
fi

make_restore_lists
say "Restore lists refreshed in $MANIFEST" >> "$LOG"

# First backup: upload in parallel streams first (needs no upload limit, since a
# limit applies per stream).
if [ "$last_ok" -eq 0 ] && [ -z "$dry" ] && [ "$FIRST_BACKUP_STREAMS" -gt 1 ] && [ -z "$BWLIMIT" ]; then
  fast_first_backup
  write_rc_json "$RC_PORT"
fi

args=(sync "$HOME" "$REMOTE"
  --filter "- /HOW TO RESTORE.md"   # uploaded separately below; the mirror mustn't delete it
  --filter-from "$BASE/filters.txt"
  "${SCAN_ARGS[@]}" "${UPLOAD_ARGS[@]}"
  --max-backlog 1000000        # let the queue grow so file totals/ETA are accurate
  --rc --rc-addr "127.0.0.1:$RC_PORT"
  --transfers "$TRANSFERS" --checkers "$TRANSFERS"
  --retries 1                  # Drive caps queries per minute per user, so every full pass
                               # takes about an hour for ~200k files (--fast-list is slower
                               # still). Retry by running again, not with whole-sync retries.
  --stats 15m
  --log-level INFO --log-file "$LOG")
[ -n "$dry" ] && args+=("$dry")
[ -n "$BWLIMIT" ] && args+=(--bwlimit "$BWLIMIT")

rc=0; from=$(( $(log_lines) + 1 ))
start_rclone "${args[@]}"
wait_rclones || rc=$?

# Files that change while they upload (open databases, preferences) make rclone
# report errors, and after any error it won't mirror deletions. If those are
# the only errors, run one follow-up pass that retries them and does mirror
# deletions; whatever is still changing gets picked up next month.
# --ignore-errors treats a folder it can't read as empty, so it's only used
# after the first pass showed every folder could be read. Deleted files go to
# Drive's trash (kept 30 days), not straight to permanent deletion.
warn=""
if [ $rc -ne 0 ] && [ -z "$dry" ] && only_changing_file_errors "$from"; then
  say "Only files that were changing during the backup failed; running a follow-up pass." >> "$LOG"
  rc2=0; from=$(( $(log_lines) + 1 ))
  start_rclone "${args[@]}" --ignore-errors --retries 1
  wait_rclones || rc2=$?
  if [ $rc2 -eq 0 ] || only_changing_file_errors "$from"; then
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
"$RCLONE" copyto "$BASE/RESTORE.md" "$REMOTE/HOW TO RESTORE.md" --log-file "$LOG" --log-level NOTICE ||
  warn="$warn Couldn't update HOW TO RESTORE.md in Drive this time."

echo "$now" > "$STATE/last-attempt"
if [ $rc -eq 0 ]; then
  echo "$now" > "$STATE/last-success"
  say "Backup finished OK.$warn $summary" | tee -a "$LOG"
  notify "Backup complete" "Your Mac is backed up to Google Drive."
else
  say "Backup FAILED (rclone exit $rc). $summary" | tee -a "$LOG"
  notify "Backup didn't finish" "Will retry at the next daily check. Log: ~/Library/Logs/mac-backup"
fi
exit $rc
}
