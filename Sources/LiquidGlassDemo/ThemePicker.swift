import SwiftUI

/// One theme swatch's preview colors (adaptive light/dark).
struct ThemeSwatch: Identifiable {
    let themeID: ThemeID
    let name: String
    let desc: String
    let bg: Color
    let sidebar: Color
    let title: Color
    let sub: Color
    let pill: Color
    let pillBorder: Color

    var id: String { name }

    /// Display name for a theme id (hero card badge, inspector readout).
    static func name(for id: ThemeID) -> String {
        all.first { $0.themeID == id }?.name ?? id.rawValue.capitalized
    }

    // NOTE: these are mini-mockup preview colors, intentionally distinct from the
    // real palettes in `ThemeStore.palettes`. Keep the two tables in sync when a
    // theme's identity changes.
    static let all: [ThemeSwatch] = [
        ThemeSwatch(themeID: .slate, name: "Slate", desc: "Neutral darkroom slate with Optical Cobalt accent",
                    bg: Color(lightHex: 0xFAFAFB, darkHex: 0x111318),
                    sidebar: Color(lightHex: 0xF1F3F6, darkHex: 0x1A1E26),
                    title: Color(lightHex: 0x181B20, darkHex: 0xE6EAF0),
                    sub: Color(lightHex: 0x525B66, darkHex: 0x9AA3B0),
                    pill: Color(lightHex: 0xDDE7FB, darkHex: 0x243356),
                    pillBorder: Color(lightHex: 0x2457C5, darkHex: 0x6B9BFF)),
        ThemeSwatch(themeID: .nous, name: "Nous", desc: "Cool gallery neutrals with deep sapphire accents",
                    bg: Color(lightHex: 0xFAFBFD, darkHex: 0x0E1420),
                    sidebar: Color(lightHex: 0xEFF3FA, darkHex: 0x161E2E),
                    title: Color(lightHex: 0x181B20, darkHex: 0xE6EAF0),
                    sub: Color(lightHex: 0x525B66, darkHex: 0x9AA3B0),
                    pill: Color(lightHex: 0xDCE7FE, darkHex: 0x1E2E52),
                    pillBorder: Color(lightHex: 0x2057C9, darkHex: 0x699BF7)),
        ThemeSwatch(themeID: .midnight, name: "Midnight", desc: "Deep blue-violet with cool indigo accents",
                    bg: Color(lightHex: 0xFBFBFD, darkHex: 0x12122A),
                    sidebar: Color(lightHex: 0xF2F0FA, darkHex: 0x1B1B38),
                    title: Color(lightHex: 0x181B20, darkHex: 0xE6EAF0),
                    sub: Color(lightHex: 0x525B66, darkHex: 0x9AA3B0),
                    pill: Color(lightHex: 0xE7E2F7, darkHex: 0x2A2552),
                    pillBorder: Color(lightHex: 0x5748BF, darkHex: 0xA498F7)),
        ThemeSwatch(themeID: .ember, name: "Ember", desc: "Warm archival paper and bronze accents",
                    bg: Color(lightHex: 0xFFFBF8, darkHex: 0x1E1210),
                    sidebar: Color(lightHex: 0xF6ECE5, darkHex: 0x2A1B16),
                    title: Color(lightHex: 0x181B20, darkHex: 0xE6EAF0),
                    sub: Color(lightHex: 0x525B66, darkHex: 0x9AA3B0),
                    pill: Color(lightHex: 0xF9E3D3, darkHex: 0x3E2318),
                    pillBorder: Color(lightHex: 0xA33F1B, darkHex: 0xF08B54)),
        ThemeSwatch(themeID: .mono, name: "Mono", desc: "Pure grayscale for distraction-free color grading",
                    bg: Color(lightHex: 0xFAFAFA, darkHex: 0x111111),
                    sidebar: Color(lightHex: 0xF0F0F0, darkHex: 0x1A1A1A),
                    title: Color(lightHex: 0x181B20, darkHex: 0xE6EAF0),
                    sub: Color(lightHex: 0x525B66, darkHex: 0x9AA3B0),
                    pill: Color(lightHex: 0xE8E8E8, darkHex: 0x252525),
                    pillBorder: Color(lightHex: 0x454950, darkHex: 0xB8BEC7)),
        ThemeSwatch(themeID: .cyberpunk, name: "Cyberpunk", desc: "High-contrast forest terminal with emerald accent",
                    bg: Color(lightHex: 0xF9FCF9, darkHex: 0x060A06),
                    sidebar: Color(lightHex: 0xEEF6EF, darkHex: 0x0E160E),
                    title: Color(lightHex: 0x181B20, darkHex: 0xE6EAF0),
                    sub: Color(lightHex: 0x525B66, darkHex: 0x9AA3B0),
                    pill: Color(lightHex: 0xD9F2DB, darkHex: 0x112B14),
                    pillBorder: Color(lightHex: 0x147514, darkHex: 0x56E856))
    ]
}

/// The "Theme" section: header + Light/Dark/System mode control, a search field,
/// and the grid of theme cards.
struct ThemePicker: View {
    @Bindable var ui: UIState
    @Environment(ThemeStore.self) private var theme
    @Environment(\.effectiveReduceMotion) private var reduceMotion

    private let columns = [GridItem(.adaptive(minimum: 180), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.theme).font(Typography.label).foregroundStyle(theme.textPrimary)
                    Text("Follows macOS appearance by default, or preview Light and Dark directly.")
                        .font(Typography.footnote).foregroundStyle(theme.textSecondary)
                }
                Spacer()
                modePicker
            }

            // Removed unnecessary "Search themes…" field above just 6 palettes
            // (`settings.md › Best practices` & `SKILL.md › Remove one accessory`).
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(ThemeSwatch.all) { card($0) }
            }
        }
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach(AppearanceMode.allCases) { m in
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { ui.mode = m }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: m.icon).font(Typography.iconTiny)
                        Text(m.rawValue).font(Typography.control)
                    }
                    .foregroundStyle(ui.mode == m ? theme.textPrimary : theme.textSecondary)
                    .padding(.horizontal, 11).padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control)
                            .fill(ui.mode == m ? theme.background : .clear)
                            .themedBorder(Radius.control, width: ui.mode == m ? 1 : 0)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: Radius.control))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: Radius.field).fill(theme.textSecondary.opacity(0.14)))
    }

    private func card(_ s: ThemeSwatch) -> some View {
        let isSelected = theme.id == s.themeID
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { theme.id = s.themeID }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                preview(s)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(s.name).font(Typography.heading).foregroundStyle(theme.textPrimary)
                        Spacer()
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(theme.accent)
                                .accessibilityHidden(true)
                        }
                    }
                    Text(s.desc).font(Typography.caption).foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Radius.content)
                    .fill(isSelected ? theme.selectionFill : theme.background.opacity(0.65))
            )
            .themedBorder(Radius.content, color: isSelected ? theme.accent : theme.border, width: isSelected ? 2 : 1)
            .contentShape(RoundedRectangle(cornerRadius: Radius.content))
        }
        .buttonStyle(.plain)
        // One VoiceOver element per card: name + selected state, not the mockup.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(s.name)
        .accessibilityHint("Applies the theme")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Mini window mockup. Sizes are relative to the card width so cards scale
    /// down gracefully as the adaptive grid reflows to fewer columns.
    private func preview(_ s: ThemeSwatch) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .topLeading) {
                s.bg
                HStack(spacing: 0) {
                    s.sidebar.frame(width: w * 0.20)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 9) {
                    Capsule().fill(s.title).frame(width: w * 0.32, height: 11)
                    Capsule().fill(s.sub).frame(width: w * 0.54, height: 9)
                }
                .padding(.top, 20)
                .padding(.leading, w * 0.30)
            }
            .overlay(alignment: .bottomTrailing) {
                Capsule()
                    .fill(s.pill)
                    .overlay(Capsule().stroke(s.pillBorder, lineWidth: 1))
                    .frame(width: w * 0.26, height: 22)
                    .padding(12)
            }
            .clipShape(RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
            .themedBorder(Radius.field, color: theme.border.opacity(0.6))
        }
        .frame(height: 92)
    }
}

#Preview {
    ThemePicker(ui: UIState())
        .padding()
        .frame(width: 640)
        .environment(ThemeStore())
}
