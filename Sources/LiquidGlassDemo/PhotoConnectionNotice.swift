import SwiftUI

struct PhotoConnectionNotice: View {
    let issue: PhotoConnectionIssue
    let isChecking: Bool
    let onRetry: () -> Void
    let onSettings: () -> Void

    @Environment(ThemeStore.self) private var theme
    @Environment(\.effectiveReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.title)
                    .font(Typography.label)
                    .foregroundStyle(theme.textPrimary)
                Text(issue.message)
                    .font(Typography.caption)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 16)
            if isChecking {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Checking Connection")
            }
            if case .model = issue {
                Button("Models", action: onSettings)
                    .buttonStyle(ConnectionNoticeButtonStyle(prominent: false))
            }
            Button("Check Again", action: onRetry)
                .buttonStyle(ConnectionNoticeButtonStyle(prominent: true))
                .disabled(isChecking)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background {
            if reduceTransparency {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(theme.panel)
            } else if #available(macOS 26, *) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(theme.panel.opacity(0.75))
                    .glassEffect(.regular, in: .rect(cornerRadius: 14))
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial)
            }
        }
        .themedBorder(14)
        .shadow(color: .black.opacity(0.10), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Connection notice")
    }
}

private struct ConnectionNoticeButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(ThemeStore.self) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typography.control)
            .foregroundStyle(prominent ? Color.white : theme.textPrimary)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(
                prominent
                    ? theme.accentFill.opacity(hovering ? 0.90 : 1.0)
                    : theme.textPrimary.opacity(hovering ? 0.11 : 0.06),
                in: Capsule()
            )
            .overlay {
                if !prominent {
                    Capsule().strokeBorder(theme.border, lineWidth: 1)
                }
            }
            .contentShape(Capsule())
            .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.78 : 1)
            .onHover { hovering = $0 }
    }
}
