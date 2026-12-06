#!/bin/zsh
set -eu

no_load=0
force=0
for arg in "$@"; do
  case "$arg" in
    --no-load) no_load=1 ;;
    --force) force=1 ;;
    *)
      print -u2 -- "Unknown option: $arg"
      exit 2
      ;;
  esac
done

project_dir="${0:A:h:h}"
agent_dir="$HOME/Library/LaunchAgents"
app_home="$HOME/Library/Application Support/PhotoSearch"
db_path="$app_home/photo-search.sqlite3"
explicit_sync_dir="${PHOTO_SEARCH_SYNC_DIR:-}"
sync_dir="${explicit_sync_dir:-$HOME/Library/Mobile Documents/com~apple~CloudDocs/PhotoSearchSync}"
user_id="$(id -u)"

if (( !force )) && [[ -f "$db_path" ]]; then
  /usr/bin/python3 - "$db_path" <<'PY'
import sqlite3
import sys

db_path = sys.argv[1]
conn = sqlite3.connect(db_path, timeout=2.0)
try:
    conn.execute("PRAGMA query_only = ON")
    has_table = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='sync_state'"
    ).fetchone()
    if has_table:
        row = conn.execute("SELECT value FROM sync_state WHERE key='sync_role'").fetchone()
        if row and row[0] == "writer":
            sys.stderr.write(
                f"Refusing to install reader sync on a writer Mac ({db_path}); pass --force to override.\n"
            )
            sys.exit(1)
finally:
    conn.close()
PY
fi

mkdir -p "$agent_dir" "$app_home/logs"

reader_plist="$agent_dir/com.popcornnn.photo-search.reader-sync.plist"

/usr/bin/python3 - "$reader_plist" "$project_dir" "$app_home" "$sync_dir" "$explicit_sync_dir" <<'PY'
import plistlib
import sys
from pathlib import Path

plist_path, project, app_home, sync_dir, explicit_sync_dir = (
    Path(sys.argv[1]),
    Path(sys.argv[2]),
    Path(sys.argv[3]),
    Path(sys.argv[4]),
    sys.argv[5],
)

env = {"PYTHONUNBUFFERED": "1"}
if explicit_sync_dir:
    env["PHOTO_SEARCH_SYNC_DIR"] = explicit_sync_dir

payload = {
    "Label": "com.popcornnn.photo-search.reader-sync",
    "ProcessType": "Background",
    "LowPriorityIO": True,
    "MaterializeDatalessFiles": True,
    "EnvironmentVariables": env,
    "ProgramArguments": [str(project / ".venv/bin/photo-search"), "sync-pull"],
    "RunAtLoad": True,
    "StartInterval": 300,
    "ThrottleInterval": 15,
    "WatchPaths": [str(sync_dir), str(sync_dir / "manifest.json")],
    "StandardOutPath": str(app_home / "logs/reader-sync.log"),
    "StandardErrorPath": str(app_home / "logs/reader-sync-error.log"),
}

with plist_path.open("wb") as handle:
    plistlib.dump(payload, handle, sort_keys=False)
PY

# The app starts the visual-search encoder itself; this only tells it where the
# backend environment lives, so a relocated checkout still works.
/usr/bin/python3 - "$app_home/backend.json" "$project_dir" <<'PY'
import json
import sys
from pathlib import Path

path, project = Path(sys.argv[1]), Path(sys.argv[2])
path.write_text(
    json.dumps(
        {"encoder_command": [str(project / ".venv/bin/photo-search"), "encoder-serve"]},
        indent=2,
    )
    + "\n",
    encoding="utf-8",
)
path.chmod(0o600)
PY

if (( !no_load )); then
  for label in \
    com.popcornnn.photo-search.reader-sync \
    com.popcornnn.photo-search.worker \
    com.popcornnn.photo-search.network \
    com.popcornnn.photo-search.web; do
    launchctl bootout "gui/$user_id/$label" 2>/dev/null || true
  done
  launchctl bootstrap "gui/$user_id" "$reader_plist"
  launchctl kickstart -k "gui/$user_id/com.popcornnn.photo-search.reader-sync"
fi
