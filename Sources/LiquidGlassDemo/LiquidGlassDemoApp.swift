import AppKit
import SwiftUI

/// Entry point. Runs the normal windowed app, unless invoked with
/// `--snapshot <path>`, in which case it renders `ContentView` to a PNG in-process
/// and exits. The snapshot path needs no Screen Recording permission and no visible
/// window, which makes it the visual-confirmation artifact for `verify.sh`.
@main
struct Main {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--search-json") {
            exit(PhotoSearchBridgeHandler.runCLI(args: args))
        }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let size = parseSize(args) ?? CGSize(width: 800, height: 600)
            MainActor.assumeIsolated {
                Snapshot.write(to: args[i + 1], size: size,
                               theme: value(of: "--theme", in: args),
                               appearance: value(of: "--appearance", in: args),
                               view: value(of: "--view", in: args))
            }
            return
        }
        if let i = args.firstIndex(of: "--icon"), i + 1 < args.count {
            MainActor.assumeIsolated {
                AppIcon.writePNG(to: args[i + 1])
            }
            return
        }
        LiquidGlassDemoApp.main()
    }

    /// Parses `--size WxH` (e.g. `--size 1200x800`), if present.
    private static func parseSize(_ args: [String]) -> CGSize? {
        guard let i = args.firstIndex(of: "--size"), i + 1 < args.count else { return nil }
        let parts = args[i + 1].split(separator: "x")
        guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]) else { return nil }
        return CGSize(width: w, height: h)
    }

    /// Returns the value following `flag` (e.g. `--theme nous`), if present.
    private static func value(of flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

struct LiquidGlassDemoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var updater = Updater()
    // Owned here (not in ContentView) so the MenuBarExtra scene shares the same
    // store — switching a theme from the tray recolors the window live.
    @State private var theme = ThemeStore()

    var body: some Scene {
        // Single-window scene (not WindowGroup): one instance ever, so there are
        // no File ▸ New Window duplicates and `openWindow(id:)` from the tray
        // always brings the same window to front.
        Window("Photo Search", id: "main") {
            ContentView(encoder: appDelegate.encoder, sync: appDelegate.sync)
                // Room for the sidebars + a padded main column on all sides.
                .frame(minWidth: 820, minHeight: 560)
                // Keep an accessible window name; the native toolbar hides its
                // visual title and supplies the active page's controls instead.
                .navigationTitle("Photo Search")
                .environment(theme)
        }
        .handlesExternalEvents(matching: ["*"])
        // AppKit lays out the traffic lights and toolbar as one native row.
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1180, height: 760)
        .defaultPosition(.center)
        .commands { ShellCommands(theme: theme, updater: updater) }

        // Themed About panel, opened from the app menu (ShellCommands replaces
        // the stock About item). Single fixed-size instance.
        Window("About \(AppInfo.name)", id: "about") {
            AboutView()
                .environment(theme)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // System tray: open the window, quick theme switch, updates, quit.
        MenuBarExtra {
            TrayMenu(updater: updater)
                .environment(theme)
        } label: {
            // The app icon at menu-bar size (color); SF Symbol fallback.
            if let tray = AppIcon.tray {
                Image(nsImage: tray)
            } else {
                Image(systemName: "drop.fill")
            }
        }
    }
}

/// The menu bar extra's dropdown: window access plus the actions worth reaching
/// without opening the app — theme switching, updates, quit.
private struct TrayMenu: View {
    let updater: Updater

    @Environment(ThemeStore.self) private var theme
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var theme = theme
        Button("Open Photo Search") {
            // Single `Window` scene: this reopens it when closed, focuses it
            // when visible — never a duplicate.
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        // Picker renders as a "Theme ▸" submenu with a native checkmark on the
        // current theme — no manual selection tracking.
        Picker("Theme", selection: $theme.id) {
            ForEach(ThemeSwatch.all) { swatch in
                Text(swatch.name).tag(swatch.themeID)
            }
        }
        Divider()
        Button("Check for Updates…") { updater.checkForUpdates() }
            .disabled(!updater.canCheckForUpdates)
        Divider()
        Button("Quit Photo Search") { NSApp.terminate(nil) }
    }
}

/// Makes this SwiftPM executable behave like a normal app: a Dock icon, a menu
/// bar, and a window that activates/comes-to-front on click. Without `.regular`,
/// a non-bundled executable defaults to an accessory policy (no Dock, can't
/// become the active app).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let encoder = PhotoEncoderStore()
    let sync = PhotoSyncStore()
    private var bridge: PhotoSearchBridgeServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.app.notice("Launched \(AppInfo.name, privacy: .public) \(AppInfo.versionString, privacy: .public)")
        Task { await sync.pullIfNeeded() }
        let background = CommandLine.arguments.contains("--background")
            || ProcessInfo.processInfo.environment["PHOTO_SEARCH_BACKGROUND"] == "1"
        NSApp.setActivationPolicy(.regular)
        if let icon = AppIcon.make() {
            NSApp.applicationIconImage = icon
        }
        let server = PhotoSearchBridgeServer(
            encoder: encoder,
            idleOffloadInterval: 600,
            shouldIdleOffload: {
                await MainActor.run {
                    !NSApp.windows.contains { $0.isVisible && $0.title == "Photo Search" }
                }
            }
        )
        do {
            try server.start()
            bridge = server
        } catch {
            AppLog.app.error("Failed to start search bridge socket: \(error.localizedDescription, privacy: .public)")
        }
        if background {
            DispatchQueue.main.async {
                for window in NSApp.windows {
                    window.orderOut(nil)
                }
                NSApp.hide(nil)
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        bridge?.stop()
        bridge = nil
        encoder.shutdown()
    }

    // Keep the app running after its last window closes (standard macOS behavior):
    // the menu bar stays, and clicking the Dock icon reopens a window.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // Recreate a window when the app is reactivated (Dock click / ⌘-Tab) with no
    // visible windows. `Window` supplies the window; this just asks AppKit to
    // restore one. (Under `swift run` reopen is a no-op — use the tray's Open.)
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        true
    }
}

/// Renders a SwiftUI view to a PNG file using `ImageRenderer` — no window, no
/// screen-capture permission required.
@MainActor
enum Snapshot {
    /// Renders `ContentView` to a PNG. `theme` (a `ThemeID` raw value like `nous`)
    /// and `appearance` (`light`/`dark`) let the README asset script capture varied
    /// shots — they seed `UserDefaults` and force the app appearance so the adaptive
    /// palette resolves for the requested mode before `ImageRenderer` rasterizes.
    /// `view` selects what to render: the main shell (default) or the About panel.
    static func write(to path: String, size: CGSize, theme: String? = nil,
                      appearance: String? = nil, view: String? = nil) {
        if let theme { UserDefaults.standard.set(theme, forKey: Prefs.theme) }

        let dark = appearance?.lowercased() == "dark"
        if appearance != nil {
            UserDefaults.standard.set(dark ? "Dark" : "Light", forKey: Prefs.mode)
        }
        let scheme: ColorScheme = dark ? .dark : .light

        // Disable the behind-window vibrancy (no live desktop to sample offscreen)
        // and paint an opaque theme fill behind the content so the translucent
        // sidebars/margins read as clean chrome instead of desktop bleed.
        let store = ThemeStore()
        let nsAppearance = NSAppearance(named: dark ? .darkAqua : .aqua)

        if view == "connection-model" || view == "connection-index" {
            let issue: PhotoConnectionIssue = view == "connection-model" ? .model("Qwen 4090") : .index
            let notice = PhotoConnectionNotice(issue: issue, isChecking: false, onRetry: {}, onSettings: {})
                .padding(24)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity, alignment: .bottom)
                .frame(width: size.width)
                .background(store.background)
                .environment(store)
                .environment(\.colorScheme, scheme)
            PNGRenderer.write(notice, to: path, scale: 2, label: "connection notice", appearance: nsAppearance)
            return
        }

        if view == "about" {
            // The About panel at its intrinsic size (no window to match).
            let about = AboutView()
                .background(store.background)
                .environment(store)
                .environment(\.colorScheme, scheme)
            PNGRenderer.write(about, to: path, scale: 2, label: "about",
                              appearance: nsAppearance)
            return
        }

        if view == "sidebar" {
            // The library sidebar alone, at its default width, so the footer
            // status can be checked without opening a window.
            let sidebar = PhotoSidebar(store: PhotoSearchStore(),
                                       activity: PhotoIndexActivityStore().activity,
                                       ui: UIState(),
                                       onRandomBrowse: {}, onReview: {})
                .frame(width: Layout.leftSidebarWidth, height: size.height)
                .background(store.background)
                .environment(store)
                .environment(\.colorScheme, scheme)
            PNGRenderer.write(sidebar, to: path, scale: 2, label: "sidebar", appearance: nsAppearance)
            return
        }

        let content = ContentView(
            windowMaterial: nil,
            showsOnboarding: false,
            showsPointerEffects: false,
            startsInLibrary: view == "library" || view == "indexing",
            opensSettingsSection: view == "indexing" ? .indexing : nil
        )
            .frame(width: size.width, height: size.height)
            .background(store.background)
            .environment(store)
            // ImageRenderer ignores `.preferredColorScheme`, so drive the scheme via
            // the environment directly — that's what SwiftUI resolves adaptive
            // colors against, giving genuinely different light/dark snapshots.
            .environment(\.colorScheme, scheme)
        PNGRenderer.write(content, to: path, scale: 2, label: "snapshot",
                          appearance: nsAppearance)
    }
}
