# Repository Working Agreement

Read [PROJECT.md](PROJECT.md) for the overall product layout, verification commands, and dirty working tree preservation rules, and [CLAUDE.md](CLAUDE.md) for SwiftUI/AppKit code and test conventions.

## Raycast Extension (`raycast/`)

- Whenever you edit any file under `raycast/`, run `./scripts/refresh_raycast.sh` (which runs `npm run build` / `ray build -e dist` to compile into `~/.config/raycast/extensions/photo-search` and refresh Raycast in ~1 second) before finishing.
- Do **not** leave `npm run dev` (`ray develop`) running in the background or ask the user to keep a terminal window open. Use `npm run dev` only interactively when live Raycast logs are needed, and stop it afterward.
- Run `./scripts/install_git_hooks.sh` once per clone to auto-refresh Raycast after Git commits, merges/pulls, branch checkouts, and rebases touching `raycast/`.

## Multi-Mac Sync (Primary Writer Mac + Reader Mac)

- Deliver verified Photo Search changes (Swift app, backend, or Raycast extension) through the `Popcornnnnnnnn/photo-search` Git repository (`main`) so all Macs stay on the same commit.
- **Standard macOS app release & update flow (Sparkle):**
  1. On the primary writer Mac, cut a signed, notarized Sparkle release with `./scripts/release.sh --version <X.Y.Z> [--build N] [--prerelease]` (using the configured Developer ID certificate and either the `notarytool` keychain profile or `PHOTO_SEARCH_NOTARY_KEY` / `PHOTO_SEARCH_NOTARY_KEY_ID` / `PHOTO_SEARCH_NOTARY_ISSUER`).
  2. Commit and push the regenerated `appcast.xml` to `origin/main` so `SUFeedURL` serves the new build immediately.
  3. Install the stapled `dist/Photo Search.app` into `/Applications/Photo Search.app` on the primary writer Mac.
  4. On any companion reader Mac (e.g., Ember), update the app in-app via Sparkle (**Photo Search → Check for Updates…**); do **not** rebuild or run `codesign` over SSH on the reader Mac.
- **Backend / Raycast sync on companion reader Mac** (see your local `DEVICES.md` / linked environments for its checkout path):
  1. Fast-forward/pull the latest `main` commit (preserving any unrelated local changes).
  2. Run `./scripts/refresh_raycast.sh` when `raycast/` changed.
  3. Preserve the reader Mac's `sync_role = reader` configuration and `com.popcornnn.photo-search.reader-sync` LaunchAgent; never install writer LaunchAgents (`worker` / `network`) or LM Studio configs on a reader Mac.
