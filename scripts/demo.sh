#!/bin/sh
# Run Work Tracker with made-up data: a build with its own bundle ID, so it has its own
# settings, database and sync folder and never touches the real ones.
#
#   scripts/demo.sh            # build, start with fresh made-up data (scripts/seed-demo.py)
#   scripts/demo.sh --keep     # start the existing demo again, data as it was
#   scripts/demo.sh --quit     # quit the demo
#
# The demo's assistant server is on, at port 47617 (DEMO_PORT), so its own `worktracker`
# command and the seed script (through that command) can reach it:
#   .build/demo/WorkTracker.app/Contents/Helpers/worktracker status
# Sync between Macs, the calendar and the global call shortcut stay off.
set -eu
cd "$(dirname "$0")/.."

BUNDLE_ID=com.worktracker.app.demo
PORT="${DEMO_PORT:-47617}"
OUT=.build/demo
APP="$OUT/WorkTracker.app"
DATA="$HOME/Library/Application Support/WorkTracker ($BUNDLE_ID)"

if [ "$PORT" = 47615 ]; then
    echo "demo: 47615 is the installed app's port; pick another DEMO_PORT" >&2
    exit 1
fi

quit_demo() {
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    tries=0
    while pgrep -f "$APP/Contents/MacOS/WorkTracker" >/dev/null; do
        tries=$((tries + 1))
        [ "$tries" -le 40 ] || { echo "demo: the demo didn't quit" >&2; exit 1; }
        sleep 0.25
    done
}

case "${1:-}" in
    --quit) quit_demo; echo "demo: quit"; exit 0 ;;
    --keep | "") ;;
    *) echo "usage: scripts/demo.sh [--keep | --quit]" >&2; exit 64 ;;
esac

quit_demo
if [ "${1:-}" != --keep ] || [ ! -d "$APP" ]; then
    rm -rf "$APP"
    BUNDLE_ID="$BUNDLE_ID" scripts/build-app.sh "$OUT"
fi
# Never start anything but the demo build.
built_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
if [ "$built_id" != "$BUNDLE_ID" ]; then
    echo "demo: $APP is $built_id, not $BUNDLE_ID; nothing started" >&2
    exit 1
fi

fresh=0
if [ "${1:-}" != --keep ] || [ ! -d "$DATA" ]; then
    fresh=1
    # Only ever the demo's own folder and settings.
    case "$DATA" in *"($BUNDLE_ID)") rm -rf "$DATA" ;; *) exit 1 ;; esac
    defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
    mkdir -p "$DATA/Sync"
    defaults write "$BUNDLE_ID" assistantServerEnabled -bool true
    defaults write "$BUNDLE_ID" assistantServerPort -int "$PORT"
    defaults write "$BUNDLE_ID" assistantServerToken -string "$(openssl rand -hex 24)"
    # Should someone turn sync on in the demo, it syncs with a folder of its own.
    defaults write "$BUNDLE_ID" syncFolder -string "$DATA/Sync"
    defaults write "$BUNDLE_ID" callTrackingEnabled -bool true
    defaults write "$BUNDLE_ID" callShortcut -string none
    defaults write "$BUNDLE_ID" callDepartments -array Credit Operations "Private Banking"
    defaults write "$BUNDLE_ID" dailyQuoteEnabled -bool false
fi

open "$APP"
if [ "$fresh" = 1 ]; then
    tries=0
    until nc -z 127.0.0.1 "$PORT" 2>/dev/null; do
        tries=$((tries + 1))
        [ "$tries" -le 60 ] || { echo "demo: the demo's assistant server didn't start on port $PORT" >&2; exit 1; }
        sleep 0.5
    done
    python3 scripts/seed-demo.py "$APP"
fi
echo "demo: running $APP ($BUNDLE_ID), data in $DATA"
echo "demo: $APP/Contents/Helpers/worktracker status; scripts/demo.sh --quit to quit"
