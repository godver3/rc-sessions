#!/usr/bin/env bash
# One-line install of the RC Sessions helper on a Mac:
#   curl -fsSL https://raw.githubusercontent.com/godver3/rc-sessions/main/install.sh | bash
# Clones (or updates) the repo into ~/rc-sessions (RCS_DIR to change it) and installs the helper as a
# launchd agent. Run it again to update.
set -euo pipefail
REPO="${RCS_REPO:-https://github.com/godver3/rc-sessions.git}"
DIR="${RCS_DIR:-$HOME/rc-sessions}"

[[ "$(uname)" == Darwin ]] || { echo "The helper runs on macOS only." >&2; exit 1; }
command -v git >/dev/null || { echo "git is missing: run xcode-select --install" >&2; exit 1; }
command -v node >/dev/null || { echo "Node.js 18+ is missing: brew install node (or nodejs.org)" >&2; exit 1; }
[[ "$(node -p 'process.versions.node.split(".")[0]')" -ge 18 ]] || { echo "Node.js 18+ is needed (found $(node -v))" >&2; exit 1; }
command -v claude >/dev/null || [[ -x "$HOME/.local/bin/claude" ]] || echo "warning: Claude Code (claude) not found; install it before starting sessions" >&2

if [[ -d "$DIR/.git" ]]; then
  echo "Updating $DIR"
  git -C "$DIR" pull --ff-only -q
else
  echo "Cloning into $DIR"
  git clone -q --depth 1 "$REPO" "$DIR"
fi

CLAUDE_BIN_DIR="${CLAUDE_BIN_DIR:-$(dirname "$(command -v claude 2>/dev/null || echo "$HOME/.local/bin/claude")")}" \
  "$DIR/helper/install.sh"

cat <<MSG

Done. Next:
  - Open the "Phone setup link" above on your phone (AirDrop it, or paste it into Notes and tap it),
    or enter this Mac's address (port 4748) and the token from $DIR/helper/.token in the app's Settings.
  - Web app: http://$(scutil --get LocalHostName 2>/dev/null || hostname).local:4748/
  - Apps: https://github.com/godver3/rc-sessions/releases
Keep port 4748 on your home network or Tailscale; anyone with the token can run Claude Code on this Mac.
MSG
