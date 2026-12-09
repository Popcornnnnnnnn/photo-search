import SwiftUI
import AppKit

enum ThemeID: String, CaseIterable, Identifiable {
    case slate, nous, midnight, ember, mono, cyberpunk
    var id: String { rawValue }
}

/// A full semantic palette (each color adaptive to light/dark + increased contrast).
struct Palette {
    let background, panel, border, divider: Color
    let textPrimary, textSecondary, accent, accentFill, gridLine: Color
    let bgLightHex, bgDarkHex: UInt32
    /// Accent as raw hex per appearance, for pure-hex color math (mesh tinting).
    let accentLightHex, accentDarkHex: UInt32
}

/// Observable theme store. Injected through the SwiftUI environment
/// (`@Environment(ThemeStore.self)`) and owned by `ContentView`, so switching
/// `id` re-colors the whole app and persists. AppKit bridge points that can't
/// read the environment (the window `configure` pass and the `NSHostingView`
/// titlebar accessories) receive the same instance explicitly.
@Observable
@MainActor
final class ThemeStore {
    var id: ThemeID = .slate {
        didSet {
            UserDefaults.standard.set(id.rawValue, forKey: Prefs.theme)
            p = Self.palettes[id] ?? Self.slate
        }
    }

    init() {
        if let raw = UserDefaults.standard.string(forKey: Prefs.theme),
           let t = ThemeID(rawValue: raw) {
            id = t
        }
    }

    /// The current palette, resolved once per `id` change rather than on every
    /// color read (every themed view reads several of these properties).
    private var p: Palette = ThemeStore.slate

    /// The active palette, for callers that derive colors (e.g. mesh tinting).
    var palette: Palette { p }

    var background: Color { p.background }
    var panel: Color { p.panel }
    var border: Color { p.border }
    var divider: Color { p.divider }
    var textPrimary: Color { p.textPrimary }
    var textSecondary: Color { p.textSecondary }
    var accent: Color { p.accent }
    /// Prominent button fill calibrated so white text stays >= 5.4:1 in both Light & Dark.
    var accentFill: Color { p.accentFill }
    var gridLine: Color { p.gridLine }
    var success: Color { Color(lightHex: 0x1D7A46, darkHex: 0x4CD97B) }
    var warning: Color { Color(lightHex: 0xA65400, darkHex: 0xF5A623) }
    var danger: Color { Color(lightHex: 0xC62828, darkHex: 0xFF6B6B) }

    /// Subtle theme-aware fill for hovered icon buttons (adapts light/dark instead
    /// of a hardcoded white that vanishes in light mode).
    var hoverFill: Color { textPrimary.opacity(0.08) }

    /// Fill for a selected list/nav row — clear visual separation in both modes.
    var selectionFill: Color { accent.opacity(0.13) }

    /// AppKit dynamic color for the window/titlebar fill (resolves per appearance).
    var backgroundNSColor: NSColor {
        let light = p.bgLightHex, dark = p.bgDarkHex
        return NSColor(name: nil) { $0.isDark ? NSColor(hex: dark) : NSColor(hex: light) }
    }

    // Shared across themes — calibrated for WCAG AA/AAA (>= 6.2:1 on panel)
    // with automatic Increased Contrast variants per Apple HIG (color.md / dark-mode.md).
    private static let textPrimary = Color(lightHex: 0x181B20, darkHex: 0xE6EAF0)
    private static let textSecondary = Color(lightHex: 0x525B66, darkHex: 0x9AA3B0,
                                             highContrastLightHex: 0x3C434D,
                                             highContrastDarkHex: 0xBCC4D0)
    private static let gridLine = Color(lightHex: 0x000000, darkHex: 0xFFFFFF)

    /// Default "Darkroom / Slate" palette: chromatically neutral gallery paper & darkroom slate
    /// so photographs render without color cast, paired with Optical Cobalt accent.
    static let slate = Palette(
        background: Color(lightHex: 0xFAFAFB, darkHex: 0x111318),
        panel: Color(lightHex: 0xF1F3F6, darkHex: 0x1A1E26),
        border: Color(lightHex: 0xD6DCE3, darkHex: 0x2C3240,
                      highContrastLightHex: 0x8C95A1, highContrastDarkHex: 0x566074),
        divider: Color(lightHex: 0xDDE2E8, darkHex: 0x303746),
        textPrimary: textPrimary, textSecondary: textSecondary,
        accent: Color(lightHex: 0x2457C5, darkHex: 0x6B9BFF),
        accentFill: Color(lightHex: 0x2457C5, darkHex: 0x2E62D6),
        gridLine: gridLine, bgLightHex: 0xFAFAFB, bgDarkHex: 0x111318,
        accentLightHex: 0x2457C5, accentDarkHex: 0x6B9BFF)

    static let palettes: [ThemeID: Palette] = [
        .slate: slate,
        .nous: Palette(
            background: Color(lightHex: 0xFAFBFD, darkHex: 0x0E1420),
            panel: Color(lightHex: 0xEFF3FA, darkHex: 0x161E2E),
            border: Color(lightHex: 0xD2DCEA, darkHex: 0x25304A),
            divider: Color(lightHex: 0xD8E1EE, darkHex: 0x2E3B5A),
            textPrimary: textPrimary, textSecondary: textSecondary,
            accent: Color(lightHex: 0x2057C9, darkHex: 0x699BF7),
            accentFill: Color(lightHex: 0x2057C9, darkHex: 0x2B5FD0),
            gridLine: gridLine, bgLightHex: 0xFAFBFD, bgDarkHex: 0x0E1420,
            accentLightHex: 0x2057C9, accentDarkHex: 0x699BF7),
        .midnight: Palette(
            background: Color(lightHex: 0xFBFBFD, darkHex: 0x12122A),
            panel: Color(lightHex: 0xF2F0FA, darkHex: 0x1B1B38),
            border: Color(lightHex: 0xD8D3EA, darkHex: 0x2E2C55),
            divider: Color(lightHex: 0xDDD9EE, darkHex: 0x38356A),
            textPrimary: textPrimary, textSecondary: textSecondary,
            accent: Color(lightHex: 0x5748BF, darkHex: 0xA498F7),
            accentFill: Color(lightHex: 0x5748BF, darkHex: 0x5B4CC4),
            gridLine: gridLine, bgLightHex: 0xFBFBFD, bgDarkHex: 0x12122A,
            accentLightHex: 0x5748BF, accentDarkHex: 0xA498F7),
        .ember: Palette(
            background: Color(lightHex: 0xFFFBF8, darkHex: 0x1E1210),
            panel: Color(lightHex: 0xF6ECE5, darkHex: 0x2A1B16),
            border: Color(lightHex: 0xE2D0C4, darkHex: 0x3E2A22),
            divider: Color(lightHex: 0xE6D7CC, darkHex: 0x4A2E24),
            textPrimary: textPrimary, textSecondary: textSecondary,
            accent: Color(lightHex: 0xA33F1B, darkHex: 0xF08B54),
            accentFill: Color(lightHex: 0xA33F1B, darkHex: 0xB34620),
            gridLine: gridLine, bgLightHex: 0xFFFBF8, bgDarkHex: 0x1E1210,
            accentLightHex: 0xA33F1B, accentDarkHex: 0xF08B54),
        .mono: Palette(
            background: Color(lightHex: 0xFAFAFA, darkHex: 0x111111),
            panel: Color(lightHex: 0xF0F0F0, darkHex: 0x1A1A1A),
            border: Color(lightHex: 0xD5D5D5, darkHex: 0x2E2E2E),
            divider: Color(lightHex: 0xDCDCDC, darkHex: 0x353535),
            textPrimary: textPrimary, textSecondary: textSecondary,
            accent: Color(lightHex: 0x454950, darkHex: 0xB8BEC7),
            accentFill: Color(lightHex: 0x454950, darkHex: 0x454950),
            gridLine: gridLine, bgLightHex: 0xFAFAFA, bgDarkHex: 0x111111,
            accentLightHex: 0x454950, accentDarkHex: 0xB8BEC7),
        .cyberpunk: Palette(
            background: Color(lightHex: 0xF9FCF9, darkHex: 0x060A06),
            panel: Color(lightHex: 0xEEF6EF, darkHex: 0x0E160E),
            border: Color(lightHex: 0xCADEC9, darkHex: 0x1C2A1C),
            divider: Color(lightHex: 0xD2E4D2, darkHex: 0x24361F),
            textPrimary: textPrimary, textSecondary: textSecondary,
            accent: Color(lightHex: 0x147514, darkHex: 0x56E856),
            accentFill: Color(lightHex: 0x147514, darkHex: 0x187A18),
            gridLine: gridLine, bgLightHex: 0xF9FCF9, bgDarkHex: 0x060A06,
            accentLightHex: 0x147514, accentDarkHex: 0x56E856)
    ]
}

extension Color {
    /// A single 0xRRGGBB literal (used for mode-independent colors like the icon).
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }

    /// An adaptive color: `lightHex` in light appearance, `darkHex` in dark,
    /// with optional Increased Contrast variants (`color.md › Best practices`).
    init(lightHex: UInt32, darkHex: UInt32,
         highContrastLightHex: UInt32? = nil, highContrastDarkHex: UInt32? = nil) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let highContrast = appearance.isHighContrast
            if appearance.isDark {
                return NSColor(hex: highContrast ? (highContrastDarkHex ?? darkHex) : darkHex)
            } else {
                return NSColor(hex: highContrast ? (highContrastLightHex ?? lightHex) : lightHex)
            }
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }
}

extension NSAppearance {
    var isDark: Bool {
        bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            .map { $0 == .darkAqua || $0 == .accessibilityHighContrastDarkAqua } ?? false
    }

    var isHighContrast: Bool {
        bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            .map { $0 == .accessibilityHighContrastAqua || $0 == .accessibilityHighContrastDarkAqua } ?? false
    }
}
