#!/bin/sh
# Connect Claude Code (user scope, all projects) and, if it's installed, Codex to Work
# Tracker's assistant tools.
#
#   scripts/connect-claude.sh
#   WORKTRACKER_APP=/tmp/test/WorkTracker.app scripts/connect-claude.sh   # a test build
#
# Both get `worktracker mcp` from inside the app: a stdio MCP server that passes every
# message to the running app's assistant server and reads the app's current key each
# time. So their settings hold no key, and New Key in Settings ▸ Assistants doesn't lock
# them out. This script never turns the assistant server on; if it's off, it says where.
set -eu

APP="${WORKTRACKER_APP:-/Applications/WorkTracker.app}"
TOOL="$APP/Contents/Helpers/worktracker"
if [ ! -x "$TOOL" ]; then
    echo "No $TOOL. Install a Work Tracker that has the worktracker command first (scripts/build-app.sh, then move the app to /Applications)." >&2
    exit 1
fi
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
if [ "$BUNDLE_ID" = com.worktracker.app ]; then
    NAME="${MCP_NAME:-work-tracker}"
else
    # A test build gets its own entry, so it never replaces the real one.
    NAME="${MCP_NAME:-work-tracker-${BUNDLE_ID##*.}}"
fi

if command -v claude >/dev/null 2>&1; then
    claude mcp remove --scope user "$NAME" >/dev/null 2>&1 || true
    claude mcp add --scope user "$NAME" -- "$TOOL" mcp >/dev/null
    echo "Claude Code: added \"$NAME\" (new sessions pick it up)."
else
    echo "Claude Code isn't on PATH. Run this yourself:" >&2
    echo "  claude mcp add --scope user $NAME -- \"$TOOL\" mcp" >&2
fi

if command -v codex >/dev/null 2>&1; then
    codex mcp remove "$NAME" >/dev/null 2>&1 || true
    codex mcp add "$NAME" -- "$TOOL" mcp >/dev/null
    echo "Codex: added \"$NAME\"."
fi

if [ "$(defaults read "$BUNDLE_ID" assistantServerEnabled 2>/dev/null || echo 0)" != 1 ]; then
    cat <<EOF

One switch is left, and this script doesn't flip it for you: in Work Tracker, turn on
Settings ▸ Assistants ▸ "Let AI assistants use Work Tracker". Until then the assistants
see Work Tracker's tools fail with that same hint.
EOF
elif "$TOOL" status >/dev/null 2>&1; then
    echo "Checked: Work Tracker answers."
else
    echo "The assistant server is on, but Work Tracker isn't answering right now. Start it (open -b $BUNDLE_ID); the assistants don't start it themselves."
fi
