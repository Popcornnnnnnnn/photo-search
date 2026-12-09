import SwiftUI

struct PhotoCard: View {
    @Environment(ThemeStore.self) private var theme
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    let photo: IndexedPhoto
    let selected: Bool
    let contentMode: ContentMode

    @State private var hovering = false

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                PhotoThumbnailView(
                    path: photo.thumbnailPath,
                    assetID: photo.id,
                    contentMode: contentMode,
                    maxPixelSize: 560,
                    animatesContentMode: true
                )
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(hovering && !reduceMotion ? 1.02 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: hovering)

                // Photography-first framing: keep >65% of the image unobstructed;
                // anchor metadata cleanly in a compact bottom scrim that never
                // vanishes on hover (`accessibility.md › Cognitive`).
                ZStack {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .clear, location: 0.60),
                            .init(color: .black.opacity(0.45), location: 0.80),
                            .init(color: .black.opacity(0.74), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .top, spacing: Layout.photoCardTextSpacing) {
                            // Omit redundant "Photo" tag on regular photos; keep non-photo types clear.
                            if photo.assetType != "photo" {
                                Text(verbatim: photo.displayAssetType)
                                    .font(Typography.footnote.weight(.medium))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.black.opacity(0.58), in: Capsule())
                            }
                            Spacer(minLength: 0)
                            if photo.isVideo, let duration = photo.displayDuration {
                                Label(duration, systemImage: "play.fill")
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.black.opacity(0.62), in: Capsule())
                            }
                        }

                        Spacer(minLength: 0)

                        if let evidence = photo.matchEvidence, !evidence.label.isEmpty {
                            Text(evidence.label)
                                .font(Typography.footnote.weight(.medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .lineLimit(1)
                                .padding(.bottom, 2)
                        }
                        HStack(alignment: .lastTextBaseline, spacing: 8) {
                            Text(verbatim: photo.cardTitle)
                                .font(Typography.label)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                            if let date = photo.cardDate {
                                Text(verbatim: date)
                                    .font(Typography.footnote)
                                    .foregroundStyle(.white.opacity(0.88))
                                    .fixedSize()
                                    .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                            }
                        }
                    }
                    .padding(Layout.photoCardInset)
                    .foregroundStyle(.white)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .allowsHitTesting(false)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .frame(height: Layout.photoPreviewHeight)
        .background(theme.panel)
        .clipShape(.rect(cornerRadius: Radius.content))
        .themedBorder(
            Radius.content,
            color: selected ? theme.accent : (hovering ? theme.accent.opacity(0.55) : theme.border.opacity(0.75)),
            width: selected ? 2 : Layout.hairline
        )
        .shadow(color: .black.opacity(selected ? 0.14 : 0.05), radius: selected ? 8 : 3, y: 2)
        .contentShape(.rect(cornerRadius: Radius.content))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(photo.cardTitle), \(photo.displayAssetType)\(photo.cardDate.map { ", \($0)" } ?? "")\(photo.matchEvidence.map { ", \($0.label)" } ?? "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
    }
}

private enum PhotoCardDateFormatters {
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = ISO8601DateFormatter()
    nonisolated(unsafe) static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions.insert(.withFractionalSeconds)
        return f
    }()
}

private extension IndexedPhoto {
    var cardTitle: String {
        // Reuse existing labels without rewriting the stored caption or inventing a summary.
        let candidates = assetType == "photo" ? annotation?.entities : annotation?.topics
        var labels: [String] = []
        for candidate in candidates ?? [] {
            let label = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, label.count <= 24,
                  !labels.contains(where: { $0.localizedCaseInsensitiveCompare(label) == .orderedSame }) else { continue }
            labels.append(label)
            if labels.count == 2 { break }
        }
        return labels.isEmpty
            ? (shortCaption.isEmpty ? filename : shortCaption)
            : labels.joined(separator: " · ")
    }

    var cardDate: String? {
        guard let capturedAt else { return nil }
        let date = PhotoCardDateFormatters.iso.date(from: capturedAt)
            ?? PhotoCardDateFormatters.isoFractional.date(from: capturedAt)
        return date?.formatted(date: .abbreviated, time: .omitted)
    }
}
