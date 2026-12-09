import SwiftUI

/// The sections shown in the settings modal's left nav. Add a case (plus its
/// localized title/subtitle) to add a settings page.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General"
    case history = "Search History"
    case models = "Models"
    case indexing = "Indexing"
    case visualSearch = "Visual Search"
    case appearance = "Appearance"
    case accessibility = "Accessibility"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .history: "clock.arrow.circlepath"
        case .models: "cpu"
        case .indexing: "photo.stack"
        case .visualSearch: "eye"
        case .appearance: "paintpalette"
        case .accessibility: "accessibility"
        }
    }

    var title: String {
        switch self {
        case .general: L10n.general
        case .history: "Search History"
        case .models: L10n.models
        case .indexing: "Indexing"
        case .visualSearch: "Visual Search"
        case .appearance: L10n.appearance
        case .accessibility: L10n.accessibility
        }
    }

    var subtitle: String {
        switch self {
        case .general: L10n.generalHelp
        case .history: "Review and repeat your previous searches."
        case .models: L10n.modelsHelp
        case .indexing: "How far along the background index is, and how fast it is moving."
        case .visualSearch: "The local encoder that finds photos by appearance. It stays in memory until you offload it."
        case .appearance: L10n.appearanceHelp
        case .accessibility: L10n.accessibilityHelp
        }
    }
}

/// Modal settings panel: dim backdrop + centered panel with a left section nav
/// and a scrollable content area (label+help rows with right-aligned controls).
struct SettingsModal: View {
    @Bindable var model: TransparencyModel
    @Bindable var ui: UIState
    @Bindable var a11y: AccessibilitySettings
    let history: SearchHistoryStore
    let encoder: PhotoEncoderStore
    let indexActivity: PhotoIndexActivityStore
    let sync: PhotoSyncStore
    let onSearch: (SearchHistoryEntry) -> Void

    @Environment(ThemeStore.self) private var theme
    @Environment(ErrorStore.self) private var errors
    // Owned here (recreated on each open) so the toggle always reflects the
    // real SMAppService status, including changes made in System Settings.
    @State private var launchAtLogin = LaunchAtLogin()
    @State private var providers = ModelProviderSettings()
    @State private var chatGPT = ChatGPTPlanSettings()
    @State private var hoveredSection: SettingsSection?

    var body: some View {
        ZStack {
            Color.black.opacity(0.58)
                .ignoresSafeArea()
                .onTapGesture { close() }

            HStack(spacing: 0) {
                sidebar
                Rectangle().fill(theme.divider).frame(width: Layout.hairline)
                content
            }
            .frame(maxWidth: 900, maxHeight: 720)
            .modifier(SettingsGlassSurface())
            .clipShape(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
            .themedBorder(Radius.panel)
            .shadow(color: .black.opacity(0.30), radius: 30, y: 14)
            .accessibilityAddTraits(.isModal)
            .overlay(alignment: .topTrailing) {
                IconButton(systemName: "xmark", tooltip: "Close") { close() }
                    .padding(12)
            }
            // Esc / ⌘. closes the modal (hidden button carrying the shortcut).
            .background {
                Button("Close") { close() }
                    .keyboardShortcut(.cancelAction)
                    .hidden()
            }
            .padding(24)
        }
        // Reset the pointer for the modal's area (the cog's `.link` cursor would
        // otherwise stay "stuck" while occluded). Inner controls override this.
        .pointerStyle(.default)
        .sheet(isPresented: Binding(
            get: { providers.draftProvider != nil },
            set: { if !$0 { providers.cancelEditing() } }
        )) {
            providerEditorSheet
        }
    }

    private func close() { ui.showSettings = false }

    // MARK: Nav

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsSection.allCases) { item in
                navRow(item)
            }
            Spacer()
        }
        .padding(10)
        .frame(width: 200)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func navRow(_ item: SettingsSection) -> some View {
        let selected = ui.settingsSection == item
        let hovering = hoveredSection == item
        return Button {
            ui.settingsSection = item
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.icon)
                    .font(Typography.icon)
                    .foregroundStyle(selected ? theme.accent : theme.textSecondary)
                    .frame(width: 18)
                Text(item.title)
                    .font(selected ? Typography.body.weight(.medium) : Typography.body)
                    .foregroundStyle(selected || hovering ? theme.textPrimary : theme.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background {
                // `liquid-glass.md › Where the material belongs`: nav rows inside
                // an opaque settings panel use semantic fills, never `.clear` glass.
                RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                    .fill(selected ? theme.selectionFill : (hovering ? theme.hoverFill : .clear))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering in hoveredSection = isHovering ? item : nil }
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Content

    private var content: some View {
        Group {
            if ui.settingsSection == .history {
                VStack(alignment: .leading, spacing: 0) {
                    sectionHeading
                    SearchHistorySettingsView(history: history, onSearch: onSearch)
                }
                .padding(.top, 22)
                .padding(.leading, 28)
                .padding(.trailing, 42)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                scrollingSettingsContent
            }
        }
    }

    private var sectionHeading: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ui.settingsSection.title).font(Typography.title).foregroundStyle(theme.textPrimary)
            Text(ui.settingsSection.subtitle)
                .font(Typography.caption)
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 16)
    }

    private var scrollingSettingsContent: some View {
        ScrollableContent {
            VStack(alignment: .leading, spacing: 0) {
                sectionHeading

                switch ui.settingsSection {
                case .general: generalSection
                case .history: EmptyView()
                case .models: modelsSection
                case .indexing: indexingSection
                case .visualSearch: visualSearchSection
                case .appearance: appearanceSection
                case .accessibility: accessibilitySection
                }
            }
            // Extra top/right padding reserves space for the close icon
            // (top-right) and the scrollbar (right edge).
            .padding(.top, 22)
            .padding(.leading, 28)
            .padding(.trailing, 42)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var generalSection: some View {
        settingRow(L10n.launchAtLogin,
                   launchAtLogin.available
                       ? L10n.launchAtLoginHelp
                       : L10n.launchAtLoginUnavailable) {
            Toggle(L10n.launchAtLogin, isOn: Binding(
                get: { launchAtLogin.enabled },
                set: { launchAtLogin.setEnabled($0, reporting: errors) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(theme.accent)
            .disabled(!launchAtLogin.available)
        }
    }

    /// Background indexing and iCloud sync status, with user-initiated Photos authorization when needed.
    private var indexingSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if sync.snapshot.shouldShowInSettings {
                iCloudSyncCard
            }

            if let snapshot = indexActivity.snapshot {
                let payload = snapshot.payload

                if payload.needsPhotosAccess {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(localized: "Allow Photo Search to read photos and videos from Apple Photos.", bundle: .module))
                            .font(Typography.footnote)
                        Button(String(localized: "Allow Photos Access", bundle: .module)) {
                            Task {
                                do { try await indexActivity.requestPhotosAccess() }
                                catch { errors.present(title: String(localized: "Photos Access", bundle: .module),
                                                       message: error.localizedDescription) }
                            }
                        }
                        .buttonStyle(HoverButtonStyle())
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Image(systemName: snapshot.activity.statusIcon)
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(statusTint(for: snapshot.activity))
                            .frame(width: 36, height: 36)
                            .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: Radius.field))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snapshot.activity.headline)
                                .font(Typography.label)
                                .foregroundStyle(theme.textPrimary)
                            Text(snapshot.statusDetail)
                                .font(Typography.footnote)
                                .foregroundStyle(theme.textSecondary)
                        }
                        Spacer()
                    }

                    if let indexed = payload.annotated, let total = payload.libraryImages {
                        ProgressView(value: Double(indexed), total: Double(max(1, total)))
                            .progressViewStyle(.linear)
                            .tint(theme.accent)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) {
                            indexMetric(coverage(payload.annotated, total: payload.libraryImages),
                                        caption: String(localized: "Text index", bundle: .module))
                            indexMetric(coverage(payload.embedded, total: payload.libraryImages),
                                        caption: String(localized: "Visual index", bundle: .module))
                            indexMetric(coverage(payload.videosAnnotated, total: payload.libraryVideos),
                                        caption: String(localized: "Videos indexed", bundle: .module))
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            indexDetailRow(String(localized: "Text index", bundle: .module), coverage(payload.annotated, total: payload.libraryImages), monospaced: false)
                            indexDetailRow(String(localized: "Visual index", bundle: .module), coverage(payload.embedded, total: payload.libraryImages), monospaced: false)
                            indexDetailRow(String(localized: "Videos indexed", bundle: .module), coverage(payload.videosAnnotated, total: payload.libraryVideos), monospaced: false)
                        }
                    }
                    HStack(spacing: 0) {
                        indexMetric(snapshot.activity == .indexing ? (payload.ratePerHour.map { "\(Int($0.rounded()).formatted())/hour" } ?? "—") : "—",
                                    caption: "Indexing speed")
                        indexMetric(payload.pending.map { $0.formatted() } ?? "—",
                                    caption: "Still to process")
                    }
                }
                .padding(14)
                .background(theme.background.opacity(0.55), in: RoundedRectangle(cornerRadius: Radius.content))
                .themedBorder(Radius.content)

                VStack(alignment: .leading, spacing: 10) {
                    indexDetailRow("Currently", snapshot.activity == .indexing ? (payload.message ?? snapshot.statusDetail) : snapshot.statusDetail,
                                   monospaced: false)
                    indexDetailRow("Estimated finish", snapshot.activity == .indexing ? (payload.etaText ?? "—") : "—", monospaced: false)
                    if let error = payload.lastError ?? payload.embeddingError {
                        Text(verbatim: error)
                            .font(Typography.footnote)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                    indexDetailRow("Last update", snapshot.updated.formatted(date: .omitted, time: .shortened),
                                   monospaced: false)
                }
                .padding(14)
                .background(theme.background.opacity(0.55), in: RoundedRectangle(cornerRadius: Radius.content))
                .themedBorder(Radius.content)
            } else if !sync.snapshot.shouldShowInSettings {
                Text("No indexing has run yet. Once the background worker starts, its progress appears here.")
                    .font(Typography.footnote)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task {
            await indexActivity.refresh()
            await sync.refresh()
        }
    }

    private var iCloudSyncCard: some View {
        let snapshot = sync.snapshot
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: syncCardIcon(for: snapshot))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(syncCardTint(for: snapshot))
                    .frame(width: 36, height: 36)
                    .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: Radius.field))
                VStack(alignment: .leading, spacing: 2) {
                    Text(syncCardHeadline(for: snapshot))
                        .font(Typography.label)
                        .foregroundStyle(theme.textPrimary)
                    Text(syncCardSubtitle(for: snapshot))
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !snapshot.isWriter {
                    Button {
                        Task { await sync.pullNow() }
                    } label: {
                        Text(sync.isSyncing ? "Syncing…" : "Sync Now")
                            .font(Typography.control)
                            .foregroundStyle(sync.isSyncing ? theme.textSecondary : theme.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(theme.selectionFill, in: Capsule())
                    }
                    .buttonStyle(HoverButtonStyle(horizontalPadding: 0, verticalPadding: 0, cornerRadius: 100))
                    .disabled(sync.isSyncing)
                    .help("Pull the latest synced index from iCloud Drive")
                    .accessibilityLabel("Sync now from iCloud Drive")
                }
            }

            if !snapshot.isWriter, snapshot.local.unresolvedPhotos > 0 {
                Text("Waiting to match \(snapshot.local.unresolvedPhotos.formatted()) Apple Photos items on this Mac.")
                    .font(Typography.footnote)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !snapshot.isWriter, snapshot.needsPhotosAccess {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Allow Photo Search to read Apple Photos on this Mac so synced search results can open directly in Photos.")
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Allow Photos Access") {
                        Task {
                            do {
                                await PhotoSyncStore.requestAppPhotosAccessIfNeeded()
                                try await indexActivity.requestPhotosAccess()
                                sync.resetResolveRetry()
                                await sync.pullNow()
                            } catch {
                                errors.present(
                                    title: String(localized: "Photos Access", bundle: .module),
                                    message: error.localizedDescription
                                )
                            }
                        }
                    }
                    .buttonStyle(HoverButtonStyle())
                }
            }

            if let error = sync.lastError {
                Text(verbatim: error)
                    .font(Typography.footnote)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            } else if !snapshot.needsPhotosAccess, let resolveError = snapshot.local.lastResolveError {
                Text(verbatim: resolveError)
                    .font(Typography.footnote)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .background(theme.background.opacity(0.55), in: RoundedRectangle(cornerRadius: Radius.content))
        .themedBorder(Radius.content)
    }

    private func syncCardIcon(for snapshot: PhotoSyncSnapshot) -> String {
        if snapshot.isWriter { return "icloud.and.arrow.up" }
        if sync.isSyncing || snapshot.hasPendingRemoteUpdate
            || snapshot.remoteManifestPlaceholderExists
            || sync.lastPullResult?.status == "waiting_for_icloud_download" {
            return "icloud.and.arrow.down"
        }
        return snapshot.role == .reader ? "checkmark.icloud" : "icloud"
    }

    private func syncCardTint(for snapshot: PhotoSyncSnapshot) -> Color {
        if snapshot.isWriter || sync.isSyncing || snapshot.hasPendingRemoteUpdate { return theme.accent }
        if snapshot.role == .reader && snapshot.local.unresolvedPhotos == 0 && sync.lastError == nil {
            return .green
        }
        return theme.textSecondary
    }

    private func syncCardHeadline(for snapshot: PhotoSyncSnapshot) -> String {
        if snapshot.isWriter { return "Publishing to iCloud Drive" }
        if sync.isSyncing { return "Syncing from iCloud Drive…" }
        if sync.lastPullResult?.status == "waiting_for_icloud_download"
            || (snapshot.remoteManifest == nil && snapshot.remoteManifestPlaceholderExists) {
            return "Waiting for iCloud Drive"
        }
        if snapshot.hasPendingRemoteUpdate { return "iCloud Sync update available" }
        return snapshot.role == .reader ? "iCloud Sync up to date" : "iCloud Sync"
    }

    private func syncCardSubtitle(for snapshot: PhotoSyncSnapshot) -> String {
        var parts: [String] = []
        if snapshot.isWriter {
            if let seq = snapshot.local.publishedSeq {
                parts.append("Revision #\(seq)")
            }
            parts.append("\(snapshot.local.withCloudID.formatted()) / \(snapshot.local.availablePhotos.formatted()) photos mapped")
            if let pushed = snapshot.local.lastPushedAt {
                parts.append("Last pushed \(pushed.formatted(date: .abbreviated, time: .shortened))")
            }
            return parts.joined(separator: " · ")
        }
        if let seq = snapshot.local.appliedSeq ?? snapshot.remoteManifest?.latestSeq {
            parts.append("Revision #\(seq)")
        }
        if snapshot.local.availablePhotos > 0 {
            parts.append("\(snapshot.local.availablePhotos.formatted()) photos")
        }
        if let pulled = snapshot.local.lastPulledAt {
            parts.append("Last synced \(pulled.formatted(date: .abbreviated, time: .shortened))")
        }
        return parts.isEmpty ? "Ready to download your synced library index" : parts.joined(separator: " · ")
    }

    private func coverage(_ count: Int?, total: Int?) -> String {
        guard let count, let total else { return "—" }
        return "\(count.formatted()) / \(total.formatted())"
    }

    private func indexMetric(_ value: String, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(Typography.label)
                .foregroundStyle(theme.textPrimary)
                .monospacedDigit()
            Text(caption)
                .font(Typography.footnote)
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statusTint(for activity: PhotoIndexActivity) -> Color {
        switch activity {
        case .indexing: theme.accent
        case .paused, .completeWithErrors: .orange
        case .complete: .green
        case .idle, .waiting, .stale: theme.textSecondary
        }
    }

    private func indexDetailRow(_ label: String, _ value: String, monospaced: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(Typography.footnote)
                .foregroundStyle(theme.textSecondary)
                .frame(width: 108, alignment: .leading)
            Text(value)
                .font(monospaced ? Typography.footnote.monospaced() : Typography.footnote)
                .foregroundStyle(theme.textPrimary)
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var visualSearchSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "eye")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(theme.accent)
                    .frame(width: 36, height: 36)
                    .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: Radius.field))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local encoder")
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                    Text(encoder.residentDescription)
                        .font(Typography.label)
                        .foregroundStyle(theme.textPrimary)
                    Text(encoder.modelDescription)
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer()
                Button {
                    Task { await encoder.offload() }
                } label: {
                    Text("Offload")
                        .font(Typography.control)
                        .foregroundStyle(encoder.isReady ? theme.accent : theme.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(theme.selectionFill, in: Capsule())
                }
                .buttonStyle(HoverButtonStyle(horizontalPadding: 0, verticalPadding: 0, cornerRadius: 100))
                .disabled(!encoder.isReady)
                .help("Release the encoder's memory now")
                .accessibilityLabel("Offload visual search encoder")
            }
            .padding(14)
            .background(theme.background.opacity(0.55), in: RoundedRectangle(cornerRadius: Radius.content))
            .themedBorder(Radius.content)

            EncoderLoadNotice(store: encoder)

            if let failure = encoder.lastFailure {
                Text(failure)
                    .font(Typography.footnote)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            toggleRow(
                "Offload when memory is tight",
                "Release the model automatically when macOS reports memory pressure. The next search loads it again.",
                isOn: Binding(
                    get: { encoder.offloadsWhenMemoryIsTight },
                    set: { encoder.offloadsWhenMemoryIsTight = $0 }
                )
            )
            toggleRow(
                "Offload after 5 minutes idle",
                "Release the local query model automatically after 5 minutes without a search. The next search reloads it quickly.",
                isOn: Binding(
                    get: { encoder.offloadsWhenIdle },
                    set: { encoder.offloadsWhenIdle = $0 }
                )
            )
        }
        .task { await encoder.refresh() }
    }

    private var appearanceSection: some View {
        // Removed dead template controls (`Card Opacity` / `Card Blur` sliders from
        // the original `HeroCard` demo) per `settings.md › Best practices`:
        // "Minimize the number of settings you offer."
        ThemePicker(ui: ui)
    }

    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let active = providers.configuration.effectiveProvider(worker: indexActivity.snapshot) {
                HStack(spacing: 12) {
                    Image(systemName: active.kind == .local ? "desktopcomputer" : "cloud")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(theme.accent)
                        .frame(width: 36, height: 36)
                        .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: Radius.field))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Active Provider")
                            .font(Typography.footnote)
                            .foregroundStyle(theme.textSecondary)
                        Text(active.name)
                            .font(Typography.label)
                            .foregroundStyle(theme.textPrimary)
                        Text(active.model)
                            .font(Typography.footnote)
                            .foregroundStyle(theme.textSecondary)
                    }
                    Spacer()
                    Text(active.kind.title)
                        .font(Typography.control)
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(theme.selectionFill, in: Capsule())
                }
                .padding(14)
                .background(theme.background.opacity(0.55), in: RoundedRectangle(cornerRadius: Radius.content))
                .themedBorder(Radius.content)
            }

            Text("Providers")
                .font(Typography.label)
                .foregroundStyle(theme.textPrimary)
                .padding(.top, 4)

            VStack(spacing: 8) {
                ForEach(providers.configuration.providers) { provider in
                    providerListRow(provider)
                }
            }

            HStack {
                if !providers.configuration.providers.contains(where: { $0.id == ModelProviderProfile.localQwen27B.id }) {
                    Button("Add Local Qwen 27B") {
                        providers.beginAddingProvider(.localQwen27B)
                    }
                }
                Button {
                    providers.beginAddingProvider()
                } label: {
                    Label("Add Provider", systemImage: "plus")
                }
                Spacer()
                if !providers.savedMessage.isEmpty {
                    Text(providers.savedMessage)
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            chatGPTSection
                .task { await chatGPT.load(profile: providers.configuration.providers.first { $0.kind == .chatgpt }) }
            overnightIndexingSection
        }
    }

    private var overnightIndexingSection: some View {
        let schedule = providers.configuration.resolvedIndexingSchedule
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "moon.stars")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(theme.accent)
                    .frame(width: 30, height: 30)
                    .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: Radius.field))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Overnight Idle Indexing")
                        .font(Typography.label)
                        .foregroundStyle(theme.textPrimary)
                    Text("Keeps the local 27B model unloaded during daytime work and unloads it automatically when done or when you return.")
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { schedule.overnightOnly },
                    set: { enabled in updateSchedule { $0.overnightOnly = enabled } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(theme.accent)
                .controlSize(.small)
            }

            if schedule.overnightOnly {
                Divider().overlay(theme.divider)

                HStack(spacing: 12) {
                    Text("Active window")
                        .font(Typography.body)
                        .foregroundStyle(theme.textPrimary)
                    Spacer()
                    Picker("Start", selection: Binding(
                        get: { schedule.startHour },
                        set: { hour in updateSchedule { $0.startHour = hour } }
                    )) {
                        ForEach(0..<24, id: \.self) { hour in
                            Text(String(format: "%02d:00", hour)).tag(hour)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 84)
                    Text("to")
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                    Picker("End", selection: Binding(
                        get: { schedule.endHour },
                        set: { hour in updateSchedule { $0.endHour = hour } }
                    )) {
                        ForEach(0..<24, id: \.self) { hour in
                            Text(String(format: "%02d:00", hour)).tag(hour)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 84)
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Require AC power")
                            .font(Typography.body)
                            .foregroundStyle(theme.textPrimary)
                        Text("Wait until your Mac is plugged in and idle for at least \(schedule.minIdleSeconds / 60) minutes.")
                            .font(Typography.footnote)
                            .foregroundStyle(theme.textSecondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { schedule.requireACPower },
                        set: { required in updateSchedule { $0.requireACPower = required } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .background(theme.background.opacity(0.32), in: RoundedRectangle(cornerRadius: Radius.content))
        .themedBorder(Radius.content)
    }

    private func updateSchedule(_ mutate: (inout IndexingSchedule) -> Void) {
        do {
            try providers.updateIndexingSchedule(mutate)
        } catch {
            errors.present(title: "Overnight Indexing", message: error.localizedDescription)
        }
    }

    private var chatGPTSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ChatGPT Plan", bundle: L10n.bundle).font(Typography.label)
                Spacer()
                if chatGPT.busy {
                    ProgressView().controlSize(.small)
                    Button(String(localized: "Cancel", bundle: L10n.bundle)) { chatGPT.cancel() }
                } else {
                    Button(String(localized: "Continue with ChatGPT", bundle: L10n.bundle)) { Task { await chatGPT.signIn() } }
                    if !chatGPT.accounts.isEmpty {
                        Button(String(localized: "Add Account", bundle: L10n.bundle)) { Task { await chatGPT.signIn(newAccount: true) } }
                    }
                    if chatGPT.account?.signedIn == true {
                        Button(String(localized: "Sign Out", bundle: L10n.bundle)) { Task { await chatGPT.signOut() } }
                    }
                }
            }
            if !chatGPT.accounts.isEmpty {
                Picker(String(localized: "Account", bundle: L10n.bundle), selection: $chatGPT.selectedAccountID) {
                    ForEach(chatGPT.accounts) { account in
                        Text("\(account.label) · \(account.id.suffix(6))").tag(account.id)
                    }
                }
                .onChange(of: chatGPT.selectedAccountID) { _, _ in
                    if !chatGPT.busy { Task { await chatGPT.changeAccount() } }
                }
                .disabled(chatGPT.busy)
                if chatGPT.account?.planEnabled == true {
                    Picker(String(localized: "Model", bundle: L10n.bundle), selection: $chatGPT.selectedModelID) {
                        ForEach(chatGPT.models) { model in Text(model.name).tag(model.id) }
                    }
                    .disabled(chatGPT.busy)
                    .onChange(of: chatGPT.selectedModelID) { _, _ in chatGPT.imageTestPassed = false }
                    HStack {
                        Button(String(localized: "Test Image", bundle: L10n.bundle)) { Task { await chatGPT.testImage() } }
                            .disabled(chatGPT.busy || !chatGPT.canUsePlan)
                        Button(String(localized: "Save Model", bundle: L10n.bundle)) {
                            do { try providers.saveChatGPT(accountID: chatGPT.selectedAccountID, model: chatGPT.selectedModelID) }
                            catch { chatGPT.message = error.localizedDescription }
                        }
                        .disabled(chatGPT.busy || !chatGPT.canUsePlan || !chatGPT.imageTestPassed)
                        Spacer()
                    }
                } else {
                    Text("Sign in and grant ChatGPT plan usage to enable image understanding.", bundle: L10n.bundle)
                        .font(Typography.footnote)
                }
            }
            if !chatGPT.message.isEmpty {
                Text(chatGPT.message).font(Typography.footnote).textSelection(.enabled)
            }
            if providers.configuration.activeProviderID == ModelProviderProfile.qwen4090.id {
                Picker(String(localized: "Fallback", bundle: L10n.bundle), selection: Binding(
                    get: { providers.configuration.fallbackProviderID ?? "" },
                    set: { value in
                        do { try providers.selectFallback(value.isEmpty ? nil : value) }
                        catch { chatGPT.message = error.localizedDescription }
                    }
                )) {
                    Text("None", bundle: L10n.bundle).tag("")
                    ForEach(providers.configuration.providers.filter {
                        $0.id == ModelProviderProfile.localQwen27B.id || $0.kind == .chatgpt
                    }) { profile in Text(profile.name).tag(profile.id) }
                }
            }
            Text("Test Image sends one synthetic image. Selecting ChatGPT as fallback sends new photos to OpenAI when the 4090 is unavailable and uses your ChatGPT plan allowance.", bundle: L10n.bundle)
                .font(Typography.footnote)
                .foregroundStyle(theme.textSecondary)
            Link(String(localized: "Manage ChatGPT Usage", bundle: L10n.bundle), destination: URL(string: "https://chatgpt.com/#settings/Usage")!)
                .font(Typography.footnote)
        }
        .buttonStyle(HoverButtonStyle())
        .padding(12)
        .background(theme.background.opacity(0.32), in: RoundedRectangle(cornerRadius: Radius.field))
        .themedBorder(Radius.field)
    }

    private func providerListRow(_ provider: ModelProviderProfile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: provider.kind == .local ? "desktopcomputer" : "cloud")
                .font(Typography.iconLarge)
                .foregroundStyle(theme.textSecondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.name)
                    .font(Typography.body)
                    .foregroundStyle(theme.textPrimary)
                Text(provider.model)
                    .font(Typography.footnote)
                    .foregroundStyle(theme.textSecondary)
            }
            Spacer()
            if provider.id == providers.configuration.activeProviderID {
                Label(providers.configuration.fallbackProviderID == nil ? "Active" : "Preferred",
                      systemImage: "checkmark.circle.fill")
                    .font(Typography.control)
                    .foregroundStyle(theme.success)
            } else {
                if provider.id == providers.configuration.fallbackProviderID {
                    Text("Fallback")
                        .font(Typography.footnote)
                        .foregroundStyle(theme.textSecondary)
                }
                Button("Use") { activateProvider(provider) }
            }
            if provider.kind != .chatgpt {
                Button {
                    providers.beginEditingProvider(provider)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("Edit \(provider.name)")
                .accessibilityLabel("Edit \(provider.name)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(theme.background.opacity(0.32), in: RoundedRectangle(cornerRadius: Radius.field))
        .themedBorder(Radius.field)
    }

    private var providerEditorSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(providers.isAddingProvider ? "Add Provider" : "Edit Provider")
                        .font(Typography.title)
                        .foregroundStyle(theme.textPrimary)
                    Text(providers.isAddingProvider
                         ? "Create a new channel without changing the active provider."
                         : "Changes are saved only when you confirm below.")
                        .font(Typography.caption)
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer()
                IconButton(systemName: "xmark", tooltip: "Cancel") { providers.cancelEditing() }
            }

            HStack(alignment: .top, spacing: 14) {
                editorField("Name", placeholder: "My model", keyPath: \.name)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Type").font(Typography.label).foregroundStyle(theme.textPrimary)
                    Picker("Type", selection: draftBinding(\.kind)) {
                        ForEach(ModelProviderKind.allCases.filter { $0 != .chatgpt }) { kind in Text(kind.title).tag(kind) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                }
            }
            editorField("API Base URL", placeholder: "https://example.com/v1", keyPath: \.baseURL)
            editorField("Model", placeholder: "vision-model", keyPath: \.model)

            if providers.draftProvider?.id == ModelProviderProfile.localQwen27B.id {
                Text("Runs locally on this Mac on port 1234 via LM Studio or headless llama-server, with no Tailscale or remote tunnel required.")
                    .font(Typography.footnote)
                    .foregroundStyle(theme.textSecondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("API Key").font(Typography.label).foregroundStyle(theme.textPrimary)
                SecureField(
                    providers.draftHasStoredAPIKey ? "Stored in macOS Keychain" : "Optional for local endpoints",
                    text: $providers.draftAPIKey
                )
                .textFieldStyle(.roundedBorder)
                Text(providers.draftHasStoredAPIKey
                     ? "Leave blank to keep the saved key."
                     : "Keys are stored in macOS Keychain, not the configuration file.")
                    .font(Typography.footnote)
                    .foregroundStyle(theme.textSecondary)
            }

            DisclosureGroup("Advanced") {
                VStack(spacing: 10) {
                    editorToggle("Tailscale / SSH Bridge", isOn: draftBinding(\.requiresTailscale))
                    editorToggle("JSON Response Mode", isOn: draftBinding(\.jsonMode))
                    editorToggle("Qwen Thinking Control", isOn: draftBinding(\.qwenThinkingControl))
                    editorToggle("Reprocess Existing Photos", isOn: $providers.draftReprocessExisting)
                }
                .padding(.top, 10)
            }
            .font(Typography.body)
            .foregroundStyle(theme.textPrimary)

            HStack {
                if !providers.isAddingProvider,
                   providers.draftProvider?.id != providers.configuration.activeProviderID {
                    Button("Remove", role: .destructive) { deleteDraftProvider() }
                }
                Spacer()
                Text(providers.connectionState.message)
                    .font(Typography.footnote)
                    .foregroundStyle(providerStatusColor)
                Button("Test Connection") { Task { await providers.testDraftConnection() } }
                    .disabled(providers.connectionState == .testing)
                Button("Cancel") { providers.cancelEditing() }
                Button(providers.isAddingProvider ? "Add Provider" : "Save") { saveDraftProvider() }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.accentFill)
            }
        }
        .padding(24)
        .frame(width: 590)
        .background(theme.panel)
    }

    private func editorField(
        _ title: String,
        placeholder: String,
        keyPath: WritableKeyPath<ModelProviderProfile, String>
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(Typography.label).foregroundStyle(theme.textPrimary)
            TextField(placeholder, text: draftBinding(keyPath))
                .textFieldStyle(.roundedBorder)
        }
        .frame(maxWidth: .infinity)
    }

    private func editorToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(Typography.body).foregroundStyle(theme.textPrimary)
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(theme.accent)
        }
    }

    private func draftBinding<Value>(_ keyPath: WritableKeyPath<ModelProviderProfile, Value>) -> Binding<Value> {
        Binding(
            get: { providers.draftProvider![keyPath: keyPath] },
            set: {
                guard var provider = providers.draftProvider else { return }
                provider[keyPath: keyPath] = $0
                providers.draftProvider = provider
                providers.connectionState = .idle
            }
        )
    }

    private var providerStatusColor: Color {
        switch providers.connectionState {
        case .failure: theme.danger
        case .success: theme.success
        default: theme.textSecondary
        }
    }

    private func saveDraftProvider() {
        do {
            try providers.saveDraft()
        } catch {
            errors.present(title: "Model Provider", message: error.localizedDescription)
        }
    }

    private func activateProvider(_ provider: ModelProviderProfile) {
        do {
            try providers.activateProvider(provider)
        } catch {
            errors.present(title: "Model Provider", message: error.localizedDescription)
        }
    }

    private func deleteDraftProvider() {
        do {
            try providers.deleteDraftProvider()
        } catch {
            errors.present(title: "Model Provider", message: error.localizedDescription)
        }
    }

    private var accessibilitySection: some View {
        Group {
            toggleRow(L10n.reduceMotion, L10n.reduceMotionHelp, isOn: $a11y.reduceMotion)
            rowDivider
            toggleRow(L10n.reduceTransparency, L10n.reduceTransparencyHelp,
                      isOn: $a11y.reduceTransparency)
            rowDivider
            toggleRow(L10n.increaseContrast, L10n.increaseContrastHelp, isOn: $a11y.increaseContrast)
        }
    }

    private var rowDivider: some View {
        Rectangle().fill(theme.border).frame(height: 1).padding(.vertical, 14)
    }

    /// One settings row: title + help on the left, control on the right.
    private func settingRow<Control: View>(_ title: String,
                                           _ help: String,
                                           @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Typography.label).foregroundStyle(theme.textPrimary)
                Text(help).font(Typography.footnote).foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 20)
            control()
        }
    }

    /// A settings row whose control is a right-aligned switch (the Launch at
    /// Login pattern): title + help on the left, tinted switch on the right.
    private func toggleRow(_ title: String, _ help: String, isOn: Binding<Bool>) -> some View {
        settingRow(title, help) {
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(theme.accent)
        }
    }
}

private struct SettingsGlassSurface: ViewModifier {
    @Environment(ThemeStore.self) private var theme

    func body(content: Content) -> some View {
        content
            // Settings contains dense controls and help text, so its reading
            // surface must not transmit the photo grid underneath it.
            .background(
                theme.panel,
                in: RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
            )
            // Keep a restrained glass-like highlight without making the panel
            // itself translucent again.
            .overlay {
                RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(0.07), .clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                    .allowsHitTesting(false)
            }
    }
}

/// Inline slider + trailing live percentage (right-aligned control). Nudges its
/// width 1pt after appear so `NSSlider` draws its knob without needing a first
/// hover. Callers pass the already-computed `percent` for the trailing readout.
struct SliderControl: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let percent: Int
    /// VoiceOver label (the row's visible title); the percent is the spoken value.
    let label: String

    @Environment(ThemeStore.self) private var theme
    @State private var width: CGFloat = 179

    var body: some View {
        HStack(spacing: 12) {
            Slider(value: $value, in: range) { Text(label) }
                .labelsHidden()
                .accessibilityValue("\(percent)%")
                .frame(width: width)
                .tint(theme.accent)
            Text("\(percent)%")
                .font(Typography.control)
                .monospacedDigit()
                .foregroundStyle(theme.textSecondary)
                .frame(width: 42, alignment: .trailing)
        }
        .task { width = 180 }
    }
}

#Preview {
    SettingsModal(model: TransparencyModel(), ui: UIState(), a11y: AccessibilitySettings(),
                  history: SearchHistoryStore(defaults: UserDefaults(suiteName: "PhotoSearchHistoryPreview")!),
                  encoder: PhotoEncoderStore(), indexActivity: PhotoIndexActivityStore(),
                  sync: PhotoSyncStore()) { _ in }
        .frame(width: 1000, height: 760)
        .environment(ThemeStore())
        .environment(ErrorStore())
}
