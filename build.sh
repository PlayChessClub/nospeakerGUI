#!/bin/sh
# Rebuilds "MIDI 播放器工厂.app" from MidiStudio.swift.
set -e
cd "$(dirname "$0")"
APP="MIDI 播放器工厂.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" mcache
swiftc -O -parse-as-library -module-cache-path ./mcache MidiStudio.swift -o "$APP/Contents/MacOS/MidiStudio"
cp Info.plist "$APP/Contents/Info.plist"
cp player-template.swift "$APP/Contents/Resources/player-template.swift"
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --deep --sign - "$APP" 2>/dev/null || true
echo "built $APP"
