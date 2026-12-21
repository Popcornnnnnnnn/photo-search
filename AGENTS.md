Photo Search provides local semantic search over Apple Photos. Read [PROJECT.md](PROJECT.md) for the backend, checks and working tree rules.

- Run `scripts/verify.sh` and inspect the snapshot. Use `--no-visual` for build and tests only or `swift test` for tests alone.
- SwiftPM product `LiquidGlassDemo` targets Swift 6 and macOS 15. Run one instance with `swift run LiquidGlassDemo`. Keep `--snapshot <path> [--size WxH] [--view about]` and `--icon <path>` windowless and deterministic, with onboarding disabled for snapshots.
- Prefer SwiftUI, SF Symbols and macOS HIG conventions. Gate newer APIs with availability checks and fallbacks. Keep the Debug menu behind `#if DEBUG`.
- Use four spaces, async/await and actors. Extract pure logic and cover it with one Swift Testing `@Suite` per subject in `Tests/LiquidGlassDemoTests/`. Use `@Test`, `#expect` and `@MainActor` for UI isolation.
- Document public APIs, parameters, results and errors. Restrict private comments to non-obvious intent. Use `AppLog` categories, `L10n` resource tables and the shared `ErrorStore` alert.
- Use DesignSystem tokens, theme colors and `.themedBorder`. Keep `ThemeStore.palettes` aligned with `ThemeSwatch.all`. Label controls and combine system and app accessibility overrides through `GlassA11y` and environment keys.
- Keep single main and About windows. Share the app's ThemeStore with the tray. ContentView owns UIState, TransparencyModel and SystemAppearance and publishes focused values for ShellCommands.
- Keep UI observables on the main actor and `@State` private. Restore Prefs keys at initialization and persist changes in didSet. Recreate LaunchAtLogin when settings open.
- Bridge missing SwiftUI features via WindowConfigurator with observed version changes. Inject ThemeStore into each HeaderAccessoryController hosting view.
- Parse packaged `photosearch://` links in DeepLink and route in ContentView. Preserve packaged-app guards for LaunchAtLogin and Sparkle, including feed and key checks.
- After any `raycast/` edit run `./scripts/refresh_raycast.sh` to rebuild into `~/.config/raycast/extensions/photo-search`. Run `./scripts/install_git_hooks.sh` once per clone. Stop interactive `npm run dev` after debugging.
- Deliver through `main`. See [RELEASE.md](RELEASE.md) for signing and notarization. Keep `app.yml` public-only. `scripts/build_app.sh` packages the app.
- On the writer Mac, `./scripts/release.sh --version <X.Y.Z> [--build N] [--prerelease]` publishes the signed DMG. Commit and push regenerated `appcast.xml` to origin/main and install the stapled app into `/Applications/Photo Search.app`.
- For requested reader updates use Sparkle only, never remote rebuilds or signing. Fast-forward backend and Raycast changes preserving local edits, then refresh changed Raycast code. Preserve `sync_role = reader` and `com.popcornnn.photo-search.reader-sync`. Never install writer worker/network agents or LM Studio configs there.
