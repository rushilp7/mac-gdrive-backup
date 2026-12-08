#!/bin/bash
# Removes mac-gdrive-backup from this Mac. Your backup in Google Drive is NOT touched.
set -uo pipefail

LABEL="local.mac-backup"
BASE="$HOME/.mac-backup"
remote="$(sed -n 's/^RCLONE_REMOTE="\{0,1\}\([^" ]*\).*/\1/p' "$BASE/config" "$BASE/mac-backup.sh" 2>/dev/null | head -1)"

ask() { local a; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy] ]]; }

if p=$(cat "$BASE/state/lock/pid" 2>/dev/null) && kill -0 "$p" 2>/dev/null; then
  ask "A backup is running. Stop it and uninstall?" || exit 1
  kill "$p" 2>/dev/null; sleep 3
fi

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null && echo "Stopped the schedule."
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
pkill -x MacBackupProgress 2>/dev/null
rm -rf "$HOME/Applications/Mac Backup Progress.app" "$HOME/Applications/Mac Backup Sign-In.app"
echo "Removed the schedule and the two apps."

if [ -f /etc/sudoers.d/mac-backup ]; then
  grep -q "SleepDisabled[[:space:]]*1" <<<"$(pmset -g)" && sudo -n /usr/bin/pmset -a disablesleep 0
  echo "Removing the lid-closed permission (needs your admin password):"
  sudo rm -f /etc/sudoers.d/mac-backup && echo "Removed /etc/sudoers.d/mac-backup."
fi

if ask "Delete ~/.mac-backup (scripts, settings, restore lists) and the logs?"; then
  rm -rf "$BASE" "$HOME/Library/Logs/mac-backup"
  echo "Deleted."
fi

cat <<EOF

Left in place on purpose:
  • Your backup in Google Drive (My Drive → MacBackup). Delete it there if you want.
  • The rclone remote. Remove it with:  rclone config delete ${remote:-macbackup}
  • The Full Disk Access entry for "mac-backup". Remove it in System Settings →
    Privacy & Security → Full Disk Access.
EOF
