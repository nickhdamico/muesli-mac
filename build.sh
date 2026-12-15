#!/bin/bash
# Builds build/Muesli.app with the command line tools only (no Xcode project).
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Muesli.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O -swift-version 5 -target arm64-apple-macos14.4 \
  -framework AppKit -framework AVFoundation -framework CoreAudio \
  -framework Accelerate -framework UserNotifications \
  Sources/*.swift -o "$APP/Contents/MacOS/Muesli"

# Ad-hoc signature: enough for macOS to remember privacy permissions for this build.
codesign --force --sign - --identifier local.muesli "$APP"
echo "built $APP"
