# Repository Working Agreement

Read [PROJECT.md](PROJECT.md) for the overall product layout, verification commands, and dirty working tree preservation rules, and [CLAUDE.md](CLAUDE.md) for SwiftUI/AppKit code and test conventions.

## Raycast Extension (`raycast/`)

- Whenever you edit any file under `raycast/`, run `./scripts/refresh_raycast.sh` (which runs `npm run build` / `ray build -e dist` to compile into `~/.config/raycast/extensions/photo-search` and refresh Raycast in ~1 second) before finishing.
- Do **not** leave `npm run dev` (`ray develop`) running in the background or ask the user to keep a terminal window open. Use `npm run dev` only interactively when live Raycast logs are needed, and stop it afterward.
- Run `./scripts/install_git_hooks.sh` once per clone to auto-refresh Raycast after Git commits, merges/pulls, branch checkouts, and rebases touching `raycast/`.

## Multi-Mac Sync (Primary Writer Mac + Reader Mac)

- Deliver verified Photo Search changes (Swift app, backend, or Raycast extension) through the `Popcornnnnnnnn/photo-search` Git repository (`main`) so both Macs stay on the same commit.
- Whenever you update Photo Search on the primary writer Mac, also update the companion reader Mac (e.g. `Ember` at `~/MacLocal/Workspace/photo-search`, via T3 linked environment or SSH):
  1. Fast-forward/pull the latest `main` commit (preserving any unrelated local changes).
  2. Rebuild and reinstall `/Applications/Photo Search.app` (using the local signing identity available on that Mac) and run `./scripts/refresh_raycast.sh`.
  3. Preserve the reader Mac's `sync_role = reader` configuration and `com.popcornnn.photo-search.reader-sync` LaunchAgent; never install writer LaunchAgents (`worker` / `network`) or LM Studio configs on a reader Mac.
