#!/usr/bin/env bash
#
# refresh_raycast.sh — one-shot production build and refresh for the
# Photo Search Raycast extension without leaving a `ray develop` daemon running.
#
# Usage:
#   scripts/refresh_raycast.sh [--from-hook]
#
# Set PHOTO_SEARCH_SKIP_RAYCAST_REFRESH=1 to skip without failing.
set -euo pipefail

FROM_HOOK=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-hook) FROM_HOOK=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ "${PHOTO_SEARCH_SKIP_RAYCAST_REFRESH:-0}" == "1" ]]; then
  exit 0
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RAYCAST_DIR="$REPO_ROOT/raycast"

if [[ "$FROM_HOOK" -eq 1 ]]; then
  if [[ "${CI:-}" == "true" || "$(uname -s)" != "Darwin" || ! -d "/Applications/Raycast.app" || ! -f "$RAYCAST_DIR/package.json" ]]; then
    exit 0
  fi
fi

export PATH="$HOME/.local/share/mise/shims:/opt/homebrew/bin:/usr/local/bin:$PATH"

if [[ "$FROM_HOOK" -eq 1 ]]; then
  CLI_PID_FILE="$HOME/.config/raycast/extensions/photo-search/cli.pid"
  if [[ -f "$CLI_PID_FILE" ]]; then
    pid="$(tr -d '[:space:]' < "$CLI_PID_FILE" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && ps -p "$pid" -o command= 2>/dev/null | grep -q 'ray develop'; then
      echo "[raycast-refresh] ray develop is already running (PID $pid); skipping duplicate build."
      exit 0
    fi
  fi
fi

if [[ ! -f "$RAYCAST_DIR/package.json" ]]; then
  echo "[raycast-refresh] Missing $RAYCAST_DIR/package.json" >&2
  exit 1
fi

if ! command -v npm >/dev/null 2>&1; then
  echo "[raycast-refresh] npm not found in PATH; install Node/npm and run 'cd raycast && npm run build'." >&2
  if [[ "$FROM_HOOK" -eq 1 ]]; then
    exit 0
  fi
  exit 1
fi

if [[ ! -x "$RAYCAST_DIR/node_modules/.bin/ray" ]]; then
  echo "[raycast-refresh] Raycast CLI not installed; run 'cd raycast && npm install'." >&2
  if [[ "$FROM_HOOK" -eq 1 ]]; then
    exit 0
  fi
  exit 1
fi

cd "$RAYCAST_DIR"
if npm run build; then
  echo "[raycast-refresh] Rebuilt and refreshed Photo Search in Raycast."
else
  status=$?
  if [[ "$FROM_HOOK" -eq 1 ]]; then
    echo "[raycast-refresh] Build failed; fix errors or run 'cd raycast && npm install && npm run build'." >&2
    exit 0
  fi
  exit "$status"
fi
