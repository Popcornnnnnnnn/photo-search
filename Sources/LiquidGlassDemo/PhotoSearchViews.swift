import AVKit
import SwiftUI

struct PhotoSidebar: View {
    @Environment(ThemeStore.self) private var theme
    let store: PhotoSearchStore
    let activity: PhotoIndexActivity
    @Bindable var ui: UIState
    let onRandomBrowse: () -> Void
    let onReview: () -> Void

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 2) {
            Text("Library")
                .font(Typography.footnote.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 5)

            ForEach(PhotoSection.allCases) { section in
                PhotoSidebarRow(
                    section: section,
                    selected: store.section == section
                ) {
                    if store.isViewerPresented { store.closeViewer() }
                    store.section = section
                }
            }

            // Relocated from bottom edge into a top-aligned Discover section
            // (`sidebars.md › Desktop (macOS)`): avoids hiding critical actions when
            // windows are repositioned, and removes redundant Settings row (`⌘,`).
            Text("Discover")
                .font(Typography.footnote.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.top, 16)
                .padding(.bottom, 5)

            PhotoSidebarActionRow(
                title: "Browse Randomly",
                systemImage: "shuffle",
                help: "Show a Random Photo",
                action: onRandomBrowse
            )

            PhotoSidebarActionRow(
                title: "Review Photos",
                systemImage: "checklist",
                help: "Review Possible Blank, Blurred, or Accidental Photos",
                action: onReview
            )

            Spacer(minLength: 12)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: activity.statusIcon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(activityTint)
                        .accessibilityHidden(true)
                    Text("\(store.stats.indexed.formatted()) of \(store.stats.total.formatted()) indexed")
                        .font(Typography.footnote.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(theme.textPrimary)
                }

                ProgressView(
                    value: Double(store.stats.indexed),
                    total: Double(max(1, store.stats.total))
                )
                .progressViewStyle(.linear)
                .controlSize(.mini)
                .tint(theme.accent)

                if let caption = activity.caption {
                    Text(caption)
                        .foregroundStyle(theme.textSecondary)
                }

                if store.stats.failed > 0 {
                    Label(
                        "\(store.stats.failed.formatted()) will retry automatically",
                        systemImage: "arrow.clockwise.circle"
                    )
                    .foregroundStyle(theme.textSecondary)
                }
            }
            .font(Typography.footnote)
            .foregroundStyle(theme.textSecondary)
            .padding(10)
            .background(theme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
            .themedBorder(Radius.field, color: theme.border.opacity(0.7))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(store.stats.indexed) of \(store.stats.total) photos indexed, \(activity.caption ?? "Ready")")
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var activityTint: Color {
        switch activity {
        case .indexing: theme.accent
        case .paused, .completeWithErrors: theme.warning
        case .complete: theme.success
        case .idle, .waiting, .stale: theme.textSecondary
        }
    }
}

private struct PhotoSidebarActionRow: View {
    @Environment(ThemeStore.self) private var theme
    let title: String
    let systemImage: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(Typography.icon)
                    .foregroundStyle(theme.textSecondary)
                    .frame(width: 17)
                Text(title)
                    .font(Typography.body)
                    .foregroundStyle(theme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle(horizontalPadding: 0, verticalPadding: 0, cornerRadius: Radius.row))
        .help(help)
    }
}

private struct PhotoSidebarRow: View {
    @Environment(ThemeStore.self) private var theme
    let section: PhotoSection
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: section.systemImage)
                    .font(Typography.icon)
                    .frame(width: 17)
                    .foregroundStyle(selected ? theme.accent : theme.textSecondary)
                Text(section.title)
                    .font(selected ? Typography.body.weight(.medium) : Typography.body)
                    .foregroundStyle(selected ? theme.textPrimary : theme.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background {
                RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                    .fill(selected ? theme.selectionFill : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle(horizontalPadding: 0, verticalPadding: 0, cornerRadius: Radius.row))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct PhotoSearchBar: View {
    @Environment(ThemeStore.self) private var theme
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    let store: PhotoSearchStore
    let history: SearchHistoryStore
    let encoder: PhotoEncoderStore
    @Binding var thumbnailContentMode: ContentMode
    let onEmpty: () -> Void

    @FocusState private var focused: Bool
    @State private var hovering = false
    @State private var clearHovering = false

    var body: some View {
        @Bindable var store = store
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(focused ? theme.accent : theme.textSecondary)

            TextField("", text: $store.query,
                      prompt: Text("Search photos…").foregroundStyle(theme.textSecondary))
                .textFieldStyle(.plain)
                .font(Typography.body)
                .foregroundStyle(theme.textPrimary)
                .focused($focused)
                .onSubmit { store.submit(history: history, encoder: encoder) }

            if !store.query.isEmpty {
                Button {
                    store.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(clearHovering ? theme.textPrimary : theme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(clearHovering ? theme.hoverFill : .clear, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Clear Search")
                .accessibilityLabel("Clear Search")
                .onHover { clearHovering = $0 }
            }

            Rectangle()
                .fill(theme.divider)
                .frame(width: Layout.hairline, height: 13)

            if store.isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Searching Photos")
            }
            Text(resultCountLabel)
                .font(Typography.footnote)
                .monospacedDigit()
                .foregroundStyle(theme.textSecondary)
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: Layout.toolbarControlHeight)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.field, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.field, style: .continuous)
                .strokeBorder(
                    focused
                        ? theme.accent
                        : (hovering ? theme.textSecondary.opacity(0.45) : theme.border),
                    lineWidth: focused ? 1.5 : 1
                )
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: Radius.field))
        .onTapGesture { focused = true }
        .onHover { hovering = $0 }
        .onChange(of: store.query) { _, newValue in
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onEmpty()
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovering)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focused)
    }

    private var resultCountLabel: String {
        if store.submittedQuery.isEmpty {
            return store.section.countDescription(store.resultCount)
        }
        return store.resultCount == 1 ? "1 result" : "\(store.resultCount.formatted()) results"
    }
}

struct PhotoImageSizingPicker: View {
    @Environment(ThemeStore.self) private var theme
    @Environment(\.effectiveReduceMotion) private var reduceMotion
    @Binding var selection: ContentMode
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 2) {
            modeButton(.fit, title: "Fit", icon: "arrow.down.right.and.arrow.up.left",
                       help: "Show the Entire Image")
            modeButton(.fill, title: "Fill", icon: "arrow.up.left.and.arrow.down.right",
                       help: "Fill Each Card, Cropping the Edges")
        }
        .padding(3)
        .frame(height: Layout.toolbarControlHeight)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .themedBorder(8)
        .fixedSize()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: selection)
    }

    private func modeButton(_ mode: ContentMode, title: String, icon: String, help: String) -> some View {
        Button {
            selection = mode
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title)
            }
                .labelStyle(.titleAndIcon)
                .font(Typography.control)
                .foregroundStyle(selection == mode ? theme.accent : theme.textSecondary)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background {
                    if selection == mode {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(theme.background)
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(theme.border, lineWidth: 1)
                            }
                            .matchedGeometryEffect(id: "selection", in: highlight)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(ToolbarButtonStyle(cornerRadius: 6))
        .help(help)
        .accessibilityHint(help)
        .accessibilityAddTraits(selection == mode ? .isSelected : [])
    }
}

struct PhotoLandingSearchView: View {
    @Environment(ThemeStore.self) private var theme
    @Environment(\.effectiveReduceMotion) private var reduceMotion

    @Binding var query: String
    let encoder: PhotoEncoderStore
    let indexedCount: Int
    let onSubmit: () -> Void
    let onBrowse: () -> Void
    let onRandomBrowse: () -> Void
    let onSettings: () -> Void
    var showsQuickIndex: Bool = false
    var isIndexing: Bool = false
    var onSetup: (() -> Void)? = nil

    @FocusState private var focused: Bool
    @State private var hovering = false
    @State private var submitHovering = false

    private var canSubmit: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 22) {
            branding

            VStack(spacing: 16) {
                searchField
                    .frame(maxWidth: 680)

                EncoderLoadNotice(store: encoder)
                    .frame(maxWidth: 680)

                entries
            }
        }
        .frame(maxWidth: 680)
        .padding(.bottom, 28)
    }

    /// Quiet browse escapes — Settings already lives in the toolbar & `⌘,`.
    private var entries: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                LandingEntryButton(
                    title: "Browse Library",
                    systemImage: "photo.on.rectangle.angled",
                    action: onBrowse
                )
                LandingEntryButton(
                    title: "Browse Randomly",
                    systemImage: "shuffle",
                    action: onRandomBrowse
                )
                if showsQuickIndex, let onSetup {
                    LandingEntryButton(
                        title: isIndexing ? "Indexing…" : "Quick Index",
                        systemImage: isIndexing ? "arrow.triangle.2.circlepath" : "sparkles",
                        action: onSetup
                    )
                }
            }

            if indexedCount > 0 {
                Text("\(indexedCount.formatted()) photos indexed")
                    .font(Typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.textSecondary)
            }
        }
    }

    private var branding: some View {
        VStack(spacing: 0) {
            AppIconView()
                .scaleEffect(88 / 1024)
                .frame(width: 88, height: 88)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                .padding(.bottom, 14)

            VStack(spacing: 6) {
                // Native SF Pro optical tracking (`typography.md › macOS tracking values`).
                Text("Photo Search")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)

                Text("Find a photo from what you remember.")
                    .font(.system(size: 15))
                    .foregroundStyle(theme.textSecondary)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(focused ? theme.accent : theme.textSecondary)
                .accessibilityHidden(true)

            // Native `prompt:` keeps the hint visible when auto-focused on launch
            // while still allowing macOS IME marked text to replace it cleanly.
            TextField("", text: $query,
                      prompt: Text("Describe a photo, a moment, or text…").foregroundStyle(theme.textSecondary))
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .foregroundStyle(theme.textPrimary)
                .focused($focused)
                .onSubmit(submit)
                .accessibilityLabel("Search photos")
                .accessibilityHint("Describe a photo, a moment, or text")

            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(canSubmit ? Color.white : theme.textSecondary)
                    .frame(width: 34, height: 34)
                    .background(
                        canSubmit
                            ? theme.accentFill.opacity(submitHovering ? 0.88 : 1.0)
                            : theme.textPrimary.opacity(0.07),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .help("Search · Return")
            .accessibilityLabel("Search")
            .onHover { submitHovering = $0 }
        }
        .padding(.leading, 20)
        .padding(.trailing, 12)
        .frame(height: 58)
        .modifier(SearchGlassSurface(active: focused, hovering: hovering))
        // Signature Optical Glass capsule: calm neutral border at rest, crisp
        // calibrated Optical Cobalt accent ring when focused (no spinning rainbow).
        .overlay {
            Capsule()
                .strokeBorder(
                    focused
                        ? theme.accent
                        : (hovering ? theme.textSecondary.opacity(0.45) : theme.border),
                    lineWidth: focused ? 1.5 : 1
                )
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.06), radius: 18, y: 8)
        .shadow(
            color: theme.accent.opacity(focused ? 0.14 : 0),
            radius: 14,
            y: 4
        )
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .onHover { hovering = $0 }
        .task {
            focused = true
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: hovering)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: canSubmit)
    }

    private func submit() {
        guard canSubmit else { return }
        onSubmit()
    }
}

/// Shown while the visual-search encoder loads its model into memory.
///
/// The model is a 2B vision transformer held by a separate process, so the first
/// search after an offload has to wait for it. The bar tracks the real load
/// stages rather than animating on its own.
struct EncoderLoadNotice: View {
    @Environment(ThemeStore.self) private var theme
    let store: PhotoEncoderStore

    var body: some View {
        if store.isLoading {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "eye.circle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.accent)
                    Text("Preparing visual search")
                        .font(Typography.control)
                        .foregroundStyle(theme.textPrimary)
                    Spacer()
                    Text("\(Int((store.loadProgress * 100).rounded()))%")
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .monospacedDigit()
                }
                ProgressView(value: store.loadProgress)
                    .progressViewStyle(.linear)
                    .tint(theme.accent)
                Text(store.loadStage)
                    .font(Typography.footnote)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
            }
            .padding(12)
            .background(theme.background.opacity(0.55), in: RoundedRectangle(cornerRadius: Radius.content))
            .themedBorder(Radius.content)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Preparing visual search")
            .accessibilityValue(store.loadStage)
        }
    }
}

/// Secondary action on the landing screen: quiet capsule, icon plus a plain
/// command name, so the entries stay visible without competing with the field.
private struct LandingEntryButton: View {
    @Environment(ThemeStore.self) private var theme
    @Environment(\.effectiveReduceMotion) private var reduceMotion

    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(hovering ? theme.accent : theme.textSecondary)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(Capsule().fill(hovering ? theme.hoverFill : theme.panel))
            .overlay { Capsule().strokeBorder(theme.border, lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
    }
}

private struct SearchGlassSurface: ViewModifier {
    @Environment(ThemeStore.self) private var theme
    @Environment(\.effectiveReduceTransparency) private var reduceTransparency
    let active: Bool
    let hovering: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        // `liquid-glass.md › Which variant` + `Review checklist #5`:
        // Use `.regular` (not `.clear`) over plain surfaces, with an opaque
        // fallback when Reduce Transparency is enabled.
        if reduceTransparency {
            content
                .background(theme.panel, in: Capsule())
        } else if #available(macOS 26, *) {
            content
                .background(
                    theme.panel.opacity(active ? 0.55 : (hovering ? 0.48 : 0.42)),
                    in: Capsule()
                )
                .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            content
                .background(.regularMaterial, in: Capsule())
                .background(
                    theme.panel.opacity(active ? 0.55 : (hovering ? 0.45 : 0.36)),
                    in: Capsule()
                )
        }
    }
}

private struct PhotoGlassSurface: ViewModifier {
    @Environment(ThemeStore.self) private var theme
    let radius: CGFloat
    let tintOpacity: Double
    let interactive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            if interactive {
                content
                    .background(
                        theme.panel.opacity(tintOpacity),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous)
                    )
                    .glassEffect(.clear.interactive(), in: .rect(cornerRadius: radius))
            } else {
                content
                    .background(
                        theme.panel.opacity(tintOpacity),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous)
                    )
                    .glassEffect(.clear, in: .rect(cornerRadius: radius))
            }
        } else {
            content
                .background(
                    .ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: radius, style: .continuous)
                )
                .background(
                    theme.panel.opacity(max(0.26, tintOpacity)),
                    in: RoundedRectangle(cornerRadius: radius, style: .continuous)
                )
        }
    }
}

private extension View {
    func photoGlassSurface(radius: CGFloat,
                           tintOpacity: Double,
                           interactive: Bool = false) -> some View {
        modifier(PhotoGlassSurface(
            radius: radius,
            tintOpacity: tintOpacity,
            interactive: interactive
        ))
    }
}

struct PhotoGrid: View {
    @Environment(ThemeStore.self) private var theme
    let store: PhotoSearchStore
    let encoder: PhotoEncoderStore
    let thumbnailContentMode: ContentMode
    var scrollToPhotoID: String? = nil
    var scrollToken = 0
    let onSelect: (IndexedPhoto) -> Void
    var onSetup: (() -> Void)? = nil

    private let columns = [GridItem(.adaptive(minimum: 210, maximum: 280), spacing: 10)]

    var body: some View {
        @Bindable var store = store
        ScrollableContent(scrollToID: scrollToPhotoID, scrollToken: scrollToken) {
            if let details = store.searchNotice, !store.photos.isEmpty {
                SearchCoverageNotice(title: store.searchNoticeTitle, details: details)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
            }

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(store.photos) { photo in
                    PhotoCard(
                        photo: photo,
                        selected: store.selectedID == photo.id,
                        contentMode: thumbnailContentMode
                    )
                        .id(photo.id)
                        .onTapGesture(count: 2) { store.openViewer(for: photo) }
                        .simultaneousGesture(
                            TapGesture(count: 1).onEnded {
                                onSelect(photo)
                            }
                        )
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 20)

            if store.hasMore {
                HStack {
                    Spacer()
                    if store.isLoadingMore {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(String(localized: "Load more", bundle: .module)) {
                            Task { await store.loadMore() }
                        }
                        .buttonStyle(HoverButtonStyle())
                    }
                    Spacer()
                }
                .padding(.bottom, 20)
            }
        }
        .overlay {
            if store.isLoading && store.photos.isEmpty {
                if encoder.isLoading {
                    EncoderLoadNotice(store: encoder)
                        .frame(maxWidth: 420)
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                } else {
                    ProgressView("Loading photo index…")
                        .padding(22)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            } else if let error = store.errorMessage {
                if !FileManager.default.fileExists(atPath: PhotoSearchDatabase.path), let onSetup {
                    ContentUnavailableView {
                        Label("No photos indexed yet", systemImage: "photo.on.rectangle.angled")
                    } description: {
                        Text("Index your Apple Photos library locally to start searching without configuring a remote model.")
                    } actions: {
                        Button("Quick Index", action: onSetup)
                            .buttonStyle(.borderedProminent)
                            .tint(theme.accentFill)
                    }
                } else {
                    ContentUnavailableView("Unable to open the photo index",
                                           systemImage: "exclamationmark.triangle",
                                           description: Text(error))
                }
            } else if store.photos.isEmpty {
                if let details = store.searchNotice {
                    ContentUnavailableView {
                        Label(store.searchNoticeTitle ?? "No matching photos", systemImage: "magnifyingglass")
                    } description: {
                        Text(details)
                    }
                } else {
                    ContentUnavailableView.search(text: store.submittedQuery)
                }
            }
        }
    }
}

struct PhotoInspector: View {
    @Environment(ThemeStore.self) private var theme
    @Environment(ErrorStore.self) private var errors
    let store: PhotoSearchStore
    var showsThumbnail = true
    var onSelectTag: ((String) -> Void)? = nil

    @State private var revealsSensitiveText = false

    var body: some View {
        if let photo = store.selectedPhoto {
            ScrollableContent {
                VStack(alignment: .leading, spacing: 16) {
                    Button(String(localized: "Open in Photos", bundle: .module), systemImage: "arrow.up.forward.app") {
                        PhotoOriginal.open(assetID: photo.id, errors: errors)
                    }
                    .buttonStyle(HoverButtonStyle())
                    if showsThumbnail {
                        PhotoThumbnailView(path: photo.thumbnailPath, assetID: photo.id, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .frame(height: 180)
                            .background(theme.background.opacity(0.6))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .themedBorder(12, color: theme.border.opacity(0.75))
                    }

                    if containsSensitiveText(in: photo) {
                        HStack(spacing: 7) {
                            Label(
                                revealsSensitiveText ? "Sensitive text visible" : "Sensitive text hidden",
                                systemImage: revealsSensitiveText ? "eye" : "eye.slash"
                            )
                            Spacer(minLength: 8)
                            Button(revealsSensitiveText ? "Hide" : "Reveal") {
                                revealsSensitiveText.toggle()
                            }
                            .buttonStyle(HoverButtonStyle(horizontalPadding: 6, verticalPadding: 3))
                            .foregroundStyle(theme.accent)
                        }
                        .font(Typography.footnote.weight(.medium))
                        .foregroundStyle(theme.textSecondary)
                    }

                    inspectorSection("AI Summary") {
                        Text(display(photo.annotation?.shortCaption ?? photo.shortCaption))
                            .font(.body.weight(.medium))
                            .foregroundStyle(theme.textPrimary)
                    }

                    if let annotation = photo.annotation {
                        inspectorSection("Analysis") {
                            StructuredDescriptionView(
                                annotation: annotation,
                                revealsSensitiveText: revealsSensitiveText
                            )
                        }
                    }

                    let tags = uniqueTags((photo.annotation?.topics ?? []) + (photo.annotation?.entities ?? []))
                    if !tags.isEmpty {
                        inspectorSection("Tags") {
                            FlowTags(tags: Array(tags.prefix(16)).map(display), onSelectTag: onSelectTag)
                        }
                    }

                    inspectorSection("Details") {
                        metadataRow("Type", photo.displayAssetType)
                        if let duration = photo.displayDuration { metadataRow(String(localized: "Duration", bundle: .module), duration) }
                        if let model = photo.model { metadataRow("Model", model) }
                        if let capturedAt = photo.displayCapturedAt { metadataRow("Captured", capturedAt) }
                        if let location = photo.locationDisplayName {
                            metadataRow(String(localized: "Location", bundle: .module), location)
                        }
                        if let width = photo.width, let height = photo.height {
                            metadataRow("Size", "\(width) × \(height)")
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 14)
            }
            .onChange(of: store.selectedID) { _, _ in
                revealsSensitiveText = false
            }
        } else {
            ContentUnavailableView("Select a Photo", systemImage: "photo")
        }
    }

    private func inspectorSection<Content: View>(_ title: String,
                                                  @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(Typography.footnote.weight(.semibold))
                .foregroundStyle(theme.textSecondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(theme.textSecondary)
            Spacer(minLength: 8)
            Text(value)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
        }
        .font(.caption)
    }

    private func uniqueTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags.compactMap { tag in
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            return seen.insert(key).inserted ? trimmed : nil
        }
    }

    private func display(_ text: String) -> String {
        revealsSensitiveText ? text : SensitiveText.redact(text)
    }

    private func containsSensitiveText(in photo: IndexedPhoto) -> Bool {
        var values = [photo.shortCaption]
        if let annotation = photo.annotation {
            values += [
                annotation.shortCaption,
                annotation.detailedDescription,
                annotation.scene
            ].compactMap { $0 }
            values += annotation.observedFacts ?? []
            values += annotation.inferences ?? []
            values += annotation.uncertainties ?? []
            values += annotation.entities ?? []
            values += annotation.topics ?? []
        }
        return values.contains(where: SensitiveText.containsSensitiveContent)
    }
}

private struct StructuredDescriptionView: View {
    @Environment(ThemeStore.self) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let annotation: PhotoAnnotation
    let revealsSensitiveText: Bool

    @State private var showsFullDescription = false
    @State private var hoveredBlock: String?
    @State private var fullDescriptionHovering = false

    private var facts: [String] { Array((annotation.observedFacts ?? []).prefix(6)) }
    private var inferences: [String] { Array((annotation.inferences ?? []).prefix(3)) }
    private var uncertainties: [String] { Array((annotation.uncertainties ?? []).prefix(3)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let scene = annotation.scene, !scene.isEmpty {
                descriptionBlock(title: "Scene", systemImage: "viewfinder") {
                    Text(display(scene))
                }
            }

            if !facts.isEmpty {
                descriptionBlock(title: "Visible details", systemImage: "eye") {
                    bulletList(facts.map(display))
                }
            }

            if let actions = annotation.actions, !actions.isEmpty {
                descriptionBlock(title: "Actions", systemImage: "figure.walk.motion") {
                    FlowTags(tags: Array(actions.prefix(8)).map(display))
                }
            }

            if !inferences.isEmpty {
                descriptionBlock(title: "Interpretation", systemImage: "lightbulb") {
                    bulletList(inferences.map(display))
                }
            }

            if !uncertainties.isEmpty {
                descriptionBlock(title: "Uncertain", systemImage: "questionmark.circle") {
                    bulletList(uncertainties.map(display))
                }
            }

            if let full = annotation.detailedDescription, !full.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            showsFullDescription.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(showsFullDescription ? 90 : 0))
                                .accessibilityHidden(true)
                            Label("Full model description", systemImage: "text.alignleft")
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(showsFullDescription ? "Expanded" : "Collapsed")

                    if showsFullDescription {
                        Text(display(full))
                            .font(Typography.caption)
                            .foregroundStyle(theme.textSecondary)
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 8)
                    }
                }
                // `liquid-glass.md › Where the material belongs`: content cards use
                // calm opaque surfaces instead of stacked `.clear` Liquid Glass.
                .background(theme.background.opacity(0.82), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .themedBorder(9, color: fullDescriptionHovering ? theme.accent.opacity(0.55) : theme.border)
                .onHover { fullDescriptionHovering = $0 }
            }
        }
    }

    private func descriptionBlock<Content: View>(title: String,
                                                  systemImage: String,
                                                  @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: systemImage)
                .font(Typography.control)
                .foregroundStyle(theme.textPrimary)
            content()
                .font(Typography.caption)
                .foregroundStyle(theme.textSecondary)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.background.opacity(0.82), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .themedBorder(10, color: theme.border)
    }

    private func bulletList(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Circle()
                        .fill(theme.accent.opacity(0.8))
                        .frame(width: 4, height: 4)
                    Text(item)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func display(_ text: String) -> String {
        revealsSensitiveText ? text : SensitiveText.redact(text)
    }
}

struct PhotoOneUpView: View {
    @Environment(ThemeStore.self) private var theme
    @Environment(ErrorStore.self) private var errors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: PhotoSearchStore
    @Binding var infoVisible: Bool
    var showsToolbar = true
    var sidebarVisible = false
    var onToggleSidebar: (() -> Void)? = nil

    @FocusState private var focused: Bool
    @State private var zoom: CGFloat = 1
    @State private var rotationQuarterTurns = 0
    @State private var magnificationBase: CGFloat?
    @State private var panOffset: CGSize = .zero
    @State private var dragBase: CGSize?
    @State private var didCopyImage = false
    @State private var copyFeedbackGeneration = 0
    @State private var pagingOffset: CGFloat = 0
    @State private var pagingSettling = false

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                ZStack {
                    theme.background.opacity(0.96)

                    if let previous = store.previousPhoto {
                        viewerPhoto(previous, canvasSize: proxy.size)
                            .offset(x: pagingOffset - proxy.size.width)
                    }

                    if let photo = store.selectedPhoto {
                        viewerPhoto(photo, canvasSize: proxy.size, selected: true)
                            .offset(x: pagingOffset)
                        .onTapGesture(count: 2) {
                            guard !photo.isVideo else { return }
                            withAnimation(.easeInOut(duration: 0.18)) {
                                setZoom(zoom > 1 ? 1 : 2, canvasSize: proxy.size)
                            }
                        }
                    }

                    if let next = store.nextPhoto {
                        viewerPhoto(next, canvasSize: proxy.size)
                            .offset(x: pagingOffset + proxy.size.width)
                    }

                    TrackpadPagingObserver(
                        onChanged: { translation in
                            updatePaging(translation, canvasWidth: proxy.size.width)
                        },
                        onEnded: {
                            finishPaging(canvasWidth: proxy.size.width)
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .gesture(magnificationGesture(canvasSize: proxy.size))
                .simultaneousGesture(panGesture(canvasSize: proxy.size))
            }
            .clipped()
            .contentShape(Rectangle())
        }
        .toolbar { if showsToolbar { viewerToolbar } }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onChange(of: store.selectedID) { _, _ in
            resetTransform()
            copyFeedbackGeneration += 1
            didCopyImage = false
            if !pagingSettling { pagingOffset = 0 }
        }
        .onKeyPress(.leftArrow) {
            store.moveSelection(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            store.moveSelection(by: 1)
            return .handled
        }
        .onKeyPress(.escape) {
            store.closeViewer()
            return .handled
        }
    }

    @ToolbarContentBuilder
    private var viewerToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 4) {
                ViewerBackButton { store.closeViewer() }
                    .keyboardShortcut(.escape, modifiers: [])
                if let onToggleSidebar {
                    ViewerToolbarButton(systemImage: "sidebar.left",
                                        tooltip: sidebarVisible ? "Hide sidebar" : "Show sidebar",
                                        isActive: sidebarVisible, action: onToggleSidebar)
                }
            }
        }
        .customToolbarSurface()
        ToolbarItem(placement: .principal) {
            if let photo = store.selectedPhoto {
                VStack(spacing: 1) {
                    Text(photo.displayCapturedAt ?? photo.filename)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                    if let position = store.selectedPositionLabel {
                        let subtitle = photo.locationDisplayName.map { "\($0) · \(position)" } ?? position
                        Text(subtitle).font(.caption2).foregroundStyle(theme.textSecondary)
                    } else if let location = photo.locationDisplayName {
                        Text(location).font(.caption2).foregroundStyle(theme.textSecondary)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: 320)
            }
        }
        .customToolbarSurface()
        ToolbarItemGroup(placement: .primaryAction) {
            ViewerToolbarButton(systemImage: "arrow.up.forward.app", tooltip: String(localized: "Open in Photos", bundle: .module)) {
                if let photo = store.selectedPhoto { PhotoOriginal.open(assetID: photo.id, errors: errors) }
            }.disabled(store.selectedPhoto == nil)
            if store.selectedPhoto?.isVideo != true {
            ViewerToolbarButton(systemImage: "rotate.right", tooltip: "Rotate Clockwise") {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    rotationQuarterTurns += 1
                    panOffset = .zero
                }
            }
            ViewerToolbarButton(systemImage: didCopyImage ? "checkmark" : "doc.on.doc",
                                tooltip: didCopyImage ? "Copied" : "Copy Image") {
                copySelectedImage()
            }
            }
            ViewerToolbarButton(systemImage: "sidebar.right",
                                tooltip: infoVisible ? "Hide info" : "Show info",
                                isActive: infoVisible) {
                infoVisible.toggle()
            }
        }
        .customToolbarSurface()
    }

    private func copySelectedImage() {
        guard let photo = store.selectedPhoto else { return }
        guard PhotoClipboard.copy(photo) else {
            errors.present(
                title: "Unable to Copy Image",
                message: "The original image and its local preview could not be read."
            )
            return
        }

        copyFeedbackGeneration += 1
        let generation = copyFeedbackGeneration
        didCopyImage = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard generation == copyFeedbackGeneration else { return }
            didCopyImage = false
        }
    }

    @ViewBuilder
    private func viewerPhoto(_ photo: IndexedPhoto,
                             canvasSize: CGSize,
                             selected: Bool = false) -> some View {
        let turns = selected ? rotationQuarterTurns : 0
        let availableWidth = max(0, canvasSize.width - 48)
        let availableHeight = max(0, canvasSize.height - 48)
        if selected && photo.isVideo {
            PhotoVideoView(photo: photo)
                .id(photo.id)
                .frame(width: canvasSize.width, height: canvasSize.height)
        } else {
        PhotoThumbnailView(
            path: !photo.isVideo && FileManager.default.fileExists(atPath: photo.filePath)
                ? photo.filePath
                : photo.thumbnailPath,
            assetID: photo.id,
            contentMode: .fit,
            maxPixelSize: 3200,
            rotationDegrees: Double(turns * 90),
            onDisplayed: selected ? { PhotoViewHistory.record(photo.id) } : nil
        )
        .id(photo.id)
        .frame(width: availableWidth, height: availableHeight)
        .scaleEffect(selected ? zoom : 1)
        .offset(selected ? panOffset : .zero)
        .frame(width: canvasSize.width, height: canvasSize.height)
        }
    }

    private func updatePaging(_ translation: CGFloat, canvasWidth: CGFloat) {
        guard !pagingSettling, zoom <= 1.001 else { return }

        let bounded = min(canvasWidth, max(-canvasWidth, translation))
        let hasDestination = bounded < 0 ? store.canSelectNext : store.canSelectPrevious
        pagingOffset = hasDestination ? bounded : bounded * 0.18
    }

    private func finishPaging(canvasWidth: CGFloat) {
        guard !pagingSettling, zoom <= 1.001 else { return }

        let threshold = min(120, canvasWidth * 0.18)
        let movesNext = pagingOffset <= -threshold && store.canSelectNext
        let movesPrevious = pagingOffset >= threshold && store.canSelectPrevious
        guard movesNext || movesPrevious else {
            withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
                pagingOffset = 0
            }
            return
        }

        pagingSettling = true
        let target = movesNext ? -canvasWidth : canvasWidth
        let selectionOffset = movesNext ? 1 : -1
        withAnimation(
            .interactiveSpring(response: 0.28, dampingFraction: 0.90),
            completionCriteria: .logicallyComplete
        ) {
            pagingOffset = target
        } completion: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                store.moveSelection(by: selectionOffset)
                pagingOffset = 0
                pagingSettling = false
            }
        }
    }

    private func magnificationGesture(canvasSize: CGSize) -> some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.01)
            .onChanged { value in
                if magnificationBase == nil { magnificationBase = zoom }
                zoom = min(3, max(1, (magnificationBase ?? zoom) * value.magnification))
                panOffset = clamped(panOffset, canvasSize: canvasSize)
            }
            .onEnded { _ in
                magnificationBase = nil
                if zoom <= 1.001 { resetTransform() }
            }
    }

    private func panGesture(canvasSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard zoom > 1 else { return }
                if dragBase == nil { dragBase = panOffset }
                let base = dragBase ?? panOffset
                panOffset = clamped(
                    CGSize(width: base.width + value.translation.width,
                           height: base.height + value.translation.height),
                    canvasSize: canvasSize
                )
            }
            .onEnded { _ in dragBase = nil }
    }

    private func setZoom(_ value: CGFloat, canvasSize: CGSize) {
        zoom = min(3, max(1, value))
        panOffset = zoom == 1 ? .zero : clamped(panOffset, canvasSize: canvasSize)
    }

    private func resetTransform() {
        zoom = 1
        rotationQuarterTurns = 0
        magnificationBase = nil
        panOffset = .zero
        dragBase = nil
    }

    private func clamped(_ offset: CGSize, canvasSize: CGSize) -> CGSize {
        guard zoom > 1 else { return .zero }
        let horizontalLimit = max(0, canvasSize.width * (zoom - 1) / 2)
        let verticalLimit = max(0, canvasSize.height * (zoom - 1) / 2)
        return CGSize(
            width: min(horizontalLimit, max(-horizontalLimit, offset.width)),
            height: min(verticalLimit, max(-verticalLimit, offset.height))
        )
    }
}

struct ViewerBackButton: View {
    @Environment(ThemeStore.self) private var theme
    var tooltip = "Back to photos (Esc)"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
                .frame(width: Layout.toolbarControlHeight, height: Layout.toolbarControlHeight)
        }
        .buttonStyle(ToolbarButtonStyle())
        .accessibilityLabel(tooltip)
        .help(tooltip)
    }
}

struct ViewerToolbarButton: View {
    @Environment(ThemeStore.self) private var theme
    let systemImage: String
    let tooltip: String
    var isActive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isActive ? theme.accent : theme.textSecondary)
                .frame(width: Layout.toolbarControlHeight, height: Layout.toolbarControlHeight)
        }
        .buttonStyle(ToolbarButtonStyle(isSelected: isActive))
        .accessibilityLabel(String(localized: String.LocalizationValue(tooltip), bundle: .module))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .help(String(localized: String.LocalizationValue(tooltip), bundle: .module))
    }
}

private struct FlowTags: View {
    let tags: [String]
    var onSelectTag: ((String) -> Void)? = nil

    var body: some View {
        TagFlowLayout(spacing: 6) {
            ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in
                HoverTag(text: tag, onTap: onSelectTag.map { cb in { cb(tag) } })
            }
        }
    }
}

private struct HoverTag: View {
    @Environment(ThemeStore.self) private var theme
    let text: String
    var onTap: (() -> Void)? = nil

    @State private var hovering = false

    var body: some View {
        Group {
            if let onTap {
                Button(action: onTap) {
                    tagBody(interactive: true)
                }
                .buttonStyle(.plain)
                .help("Search for “\(text)”")
            } else {
                tagBody(interactive: false)
            }
        }
    }

    private func tagBody(interactive: Bool) -> some View {
        Text(text)
            .font(Typography.footnote)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                theme.accent.opacity(interactive && hovering ? 0.20 : 0.10),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        theme.accent.opacity(interactive && hovering ? 0.45 : 0.18),
                        lineWidth: Layout.hairline
                    )
            }
            .foregroundStyle(theme.textPrimary)
            .onHover { if interactive { hovering = $0 } }
    }
}

private struct TagFlowLayout: SwiftUI.Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize,
                     subviews: SwiftUI.LayoutSubviews,
                     cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? max(0, x - spacing), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect,
                       proposal: ProposedViewSize,
                       subviews: SwiftUI.LayoutSubviews,
                       cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Coverage note above the results: why a search may be missing
/// appearance-only matches, or that no sufficiently relevant match was found.
/// Replaces the popover that used to hang off the removed control row.
struct SearchCoverageNotice: View {
    @Environment(ThemeStore.self) private var theme

    let title: String?
    let details: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title)
                        .font(Typography.label)
                        .foregroundStyle(theme.textPrimary)
                }
                Text(details)
                    .font(Typography.caption)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.selectionFill.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.content))
        .themedBorder(Radius.content)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
    }
}
