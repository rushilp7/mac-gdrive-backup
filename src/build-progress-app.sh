#!/bin/bash
# Builds ~/Applications/Mac Backup Progress.app from ProgressApp.swift.
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/Mac Backup Progress.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/MacBackupProgress" "$SRC/ProgressApp.swift"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Mac Backup Progress</string>
    <key>CFBundleDisplayName</key><string>Mac Backup Progress</string>
    <key>CFBundleIdentifier</key><string>local.mac-backup.progress</string>
    <key>CFBundleExecutable</key><string>MacBackupProgress</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
codesign --force -s - "$APP"
echo "Built $APP"
