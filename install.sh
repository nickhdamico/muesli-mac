#!/bin/bash
# Builds Muesli, installs it to ~/Applications and registers a login agent that
# starts it at login and restarts it if it crashes. Quit from the menu stays quit
# until the next login.
set -euo pipefail
cd "$(dirname "$0")"

LABEL=local.muesli
APP="$HOME/Applications/Muesli.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

./build.sh

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
pkill -x Muesli 2>/dev/null || true
sleep 1

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$APP"
cp -R build/Muesli.app "$APP"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>$APP/Contents/MacOS/Muesli</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key>
    <dict><key>SuccessfulExit</key><false/></dict>
    <key>ProcessType</key><string>Interactive</string>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>AssociatedBundleIdentifiers</key>
    <array><string>$LABEL</string></array>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$UID" "$PLIST"
echo "installed $APP, login agent $LABEL loaded"
