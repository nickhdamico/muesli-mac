#!/bin/bash
# Stops Muesli and removes the app and its login agent. Notes and recordings are kept.
set -uo pipefail
LABEL=local.muesli
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
pkill -x Muesli 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/Muesli.app"
echo "removed. Kept: ~/Documents/Meetings and ~/Library/Application Support/Muesli"
