#!/bin/bash
# Installs the helper as a launchd agent that starts at login and restarts if it stops.
#   helper/install.sh            install or update, then (re)start
#   helper/install.sh uninstall  stop and remove
# Override LABEL, PORT, NODE or CLAUDE_BIN_DIR in the environment.
set -euo pipefail
HELPER="$(cd "$(dirname "$0")" && pwd)"
LABEL="${LABEL:-com.rcsessions.helper}"
PORT="${PORT_OVERRIDE:-4748}"
NODE="${NODE:-$(command -v node || true)}"
CLAUDE_BIN_DIR="${CLAUDE_BIN_DIR:-$HOME/.local/bin}"
PLIST="$HELPER/launchd/$LABEL.plist"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"

if [[ "${1:-}" == uninstall ]]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  rm -f "$AGENT" "$PLIST"
  echo "Removed $LABEL"; exit 0
fi

[[ -x "$NODE" ]] || { echo "Node.js 18+ not found; install it or set NODE=/path/to/node" >&2; exit 1; }
mkdir -p "$HELPER/launchd" "$HELPER/.logs" "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$NODE</string><string>$HELPER/server.js</string></array>
  <key>WorkingDirectory</key><string>$HELPER</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$CLAUDE_BIN_DIR:$(dirname "$NODE"):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>PORT</key><string>$PORT</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$HELPER/.logs/server.log</string>
  <key>StandardErrorPath</key><string>$HELPER/.logs/server.log</string>
</dict>
</plist>
PLIST
ln -sf "$PLIST" "$AGENT"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT"
echo "Started $LABEL. Log: $HELPER/.logs/server.log"
sleep 3
grep 'Phone setup link' "$HELPER/.logs/server.log" | tail -1 || true
