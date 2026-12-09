import Foundation
import Dispatch

/// Owns the visual-search encoder: resident by default, offloadable on demand.
///
/// The encoder is a separate local process because it holds a 2B vision model
/// that cannot run inside the app. The app starts that process itself, so there
/// is no port, no LaunchAgent, and nothing to uninstall separately.
@Observable
@MainActor
final class PhotoEncoderStore {
    enum State: Equatable {
        case unavailable(String)
        case offloaded
        case loading(progress: Double, stage: String)
        case ready(bytes: Int)
    }

    private(set) var state: State
    private(set) var lastFailure: String?
    private(set) var backend: String?

    /// Release the model when macOS reports memory pressure.
    var offloadsWhenMemoryIsTight: Bool {
        didSet {
            UserDefaults.standard.set(offloadsWhenMemoryIsTight, forKey: Prefs.offloadEncoderWhenTight)
        }
    }

    /// Release the model after a period without search queries.
    var offloadsWhenIdle: Bool {
        didSet {
            UserDefaults.standard.set(offloadsWhenIdle, forKey: Prefs.offloadEncoderWhenIdle)
            if offloadsWhenIdle {
                scheduleIdleOffloadIfReady()
            } else {
                idleTask?.cancel()
                idleTask = nil
            }
        }
    }

    @ObservationIgnored private let client: PhotoEncoderClient
    @ObservationIgnored private let idleTimeout: Duration
    @ObservationIgnored private var pressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    @ObservationIgnored private var activeEmbeds = 0
    @ObservationIgnored private var inFlight: Task<Bool, Never>?
    @ObservationIgnored private var inFlightID: UUID?
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var vectorCache: [String: [Float]] = [:]
    @ObservationIgnored private var vectorCacheOrder: [String] = []
    private static let maxCachedVectors = 128

    init(
        client: PhotoEncoderClient = PhotoEncoderClient(),
        idleTimeout: Duration = .seconds(300)
    ) {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Prefs.offloadEncoderWhenTight) == nil {
            defaults.set(true, forKey: Prefs.offloadEncoderWhenTight)
        }
        if defaults.object(forKey: Prefs.offloadEncoderWhenIdle) == nil {
            defaults.set(true, forKey: Prefs.offloadEncoderWhenIdle)
        }
        offloadsWhenMemoryIsTight = defaults.bool(forKey: Prefs.offloadEncoderWhenTight)
        offloadsWhenIdle = defaults.bool(forKey: Prefs.offloadEncoderWhenIdle)
        self.client = client
        self.idleTimeout = idleTimeout
        state = client.isAvailable
            ? .offloaded
            : .unavailable("The visual search encoder is not installed for this app.")
        observeMemoryPressure()
    }

    var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    var isLoading: Bool {
        if case .loading = state { return true }
        return false
    }

    var isAvailable: Bool {
        if case .unavailable = state { return false }
        return true
    }

    var loadProgress: Double {
        if case .loading(let progress, _) = state { return progress }
        return 0
    }

    var loadStage: String {
        if case .loading(_, let stage) = state { return stage }
        return ""
    }

    var residentBytes: Int {
        if case .ready(let bytes) = state { return bytes }
        return 0
    }

    var residentDescription: String {
        switch state {
        case .ready(let bytes):
            bytes > 0 ? ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory) : "Resident"
        case .loading:
            "Loading"
        case .offloaded:
            "Offloaded"
        case .unavailable:
            "Unavailable"
        }
    }

    var modelDescription: String {
        if let backend, backend.hasPrefix("mlx-text-"), backend.hasSuffix("bit") {
            let bits = backend.dropFirst("mlx-text-".count).dropLast("bit".count)
            if !bits.isEmpty {
                return "Qwen3-VL-Embedding-2B · \(bits)-bit text (MLX) · 2048 dimensions"
            }
        }
        if backend == "mlx-text" {
            return "Qwen3-VL-Embedding-2B · quantized text (MLX) · 2048 dimensions"
        }
        return "Qwen3-VL-Embedding-2B · 2048 dimensions"
    }

    // MARK: - Lifecycle

    func refresh() async {
        guard client.isAvailable else {
            state = .unavailable("The visual search encoder is not installed for this app.")
            return
        }
        do {
            let response = try await client.send(.status) { _, _ in }
            if let reportedBackend = response.backend {
                backend = reportedBackend
            }
            if response.loaded == true {
                state = .ready(bytes: response.residentBytes ?? 0)
                scheduleIdleOffloadIfReady()
            } else {
                idleTask?.cancel()
                idleTask = nil
                state = .offloaded
            }
            lastFailure = nil
        } catch {
            state = .offloaded
            lastFailure = error.localizedDescription
        }
    }

    /// Makes sure the model is in memory, reporting progress while it loads.
    func prepare() async -> Bool {
        if case .ready = state { return true }
        if case .unavailable = state { return false }
        let task: Task<Bool, Never>
        let id: UUID
        if let existing = inFlight, !existing.isCancelled, let existingID = inFlightID {
            task = existing
            id = existingID
        } else {
            id = UUID()
            task = Task { await self.load() }
            inFlight = task
            inFlightID = id
        }
        let ready = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if inFlightID == id {
            inFlight = nil
            inFlightID = nil
        }
        return ready && !Task.isCancelled
    }

    func offload() async {
        idleTask?.cancel()
        idleTask = nil
        if let inFlight { _ = await inFlight.value }
        clearVectorCache()
        guard client.isAvailable else { return }
        do {
            let response = try await client.send(.offload) { _, _ in }
            if let reportedBackend = response.backend {
                backend = reportedBackend
            }
            state = .offloaded
            lastFailure = nil
        } catch {
            state = .offloaded
            lastFailure = error.localizedDescription
        }
    }

    func embed(_ text: String) async -> [Float]? {
        idleTask?.cancel()
        idleTask = nil
        if isReady, let cached = cachedVector(for: text) {
            scheduleIdleOffloadIfReady()
            return cached
        }
        activeEmbeds += 1
        defer {
            activeEmbeds -= 1
            if activeEmbeds == 0 {
                scheduleIdleOffloadIfReady()
            }
        }
        do {
            let response = try await client.send(.embed(text)) { _, _ in }
            lastFailure = nil
            if let vector = response.vector {
                storeCachedVector(vector, for: text)
            }
            return response.vector
        } catch {
            lastFailure = error.localizedDescription
            clearVectorCache()
            state = .offloaded
            return nil
        }
    }

    func shutdown() {
        idleTask?.cancel()
        idleTask = nil
        inFlight?.cancel()
        pressureSource?.cancel()
        pressureSource = nil
        clearVectorCache()
        client.shutdown()
    }

    private func cachedVector(for text: String) -> [Float]? {
        guard let vector = vectorCache[text] else { return nil }
        if vectorCacheOrder.last != text,
           let idx = vectorCacheOrder.firstIndex(of: text) {
            vectorCacheOrder.remove(at: idx)
            vectorCacheOrder.append(text)
        }
        return vector
    }

    private func storeCachedVector(_ vector: [Float], for text: String) {
        if vectorCache[text] == nil {
            if vectorCacheOrder.count >= Self.maxCachedVectors {
                let evicted = vectorCacheOrder.removeFirst()
                vectorCache.removeValue(forKey: evicted)
            }
            vectorCacheOrder.append(text)
        } else if vectorCacheOrder.last != text,
                  let idx = vectorCacheOrder.firstIndex(of: text) {
            vectorCacheOrder.remove(at: idx)
            vectorCacheOrder.append(text)
        }
        vectorCache[text] = vector
    }

    private func clearVectorCache() {
        vectorCache.removeAll(keepingCapacity: false)
        vectorCacheOrder.removeAll(keepingCapacity: false)
    }

    // MARK: - Internals

    private func load() async -> Bool {
        idleTask?.cancel()
        idleTask = nil
        loadGeneration += 1
        let generation = loadGeneration
        state = .loading(progress: 0, stage: "Starting the visual search encoder")
        do {
            let response = try await client.send(.load) { [weak self] progress, stage in
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation, case .loading = self.state else { return }
                    self.state = .loading(progress: progress, stage: stage)
                }
            }
            guard generation == loadGeneration, !Task.isCancelled else { return false }
            if let reportedBackend = response.backend {
                backend = reportedBackend
            }
            state = .ready(bytes: response.residentBytes ?? 0)
            lastFailure = nil
            scheduleIdleOffloadIfReady()
            return true
        } catch {
            guard generation == loadGeneration else { return false }
            state = .offloaded
            lastFailure = error is CancellationError ? nil : error.localizedDescription
            return false
        }
    }

    private func scheduleIdleOffloadIfReady() {
        idleTask?.cancel()
        idleTask = nil
        guard offloadsWhenIdle, activeEmbeds == 0, case .ready = state else { return }
        let timeout = idleTimeout
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self else { return }
            guard self.offloadsWhenIdle,
                  self.activeEmbeds == 0,
                  self.inFlight == nil,
                  case .ready = self.state else { return }
            await self.offload()
        }
    }

    private func observeMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .main
        )
        source.setEventHandler { [weak self] in
            PhotoSearchEngine.clearCache()
            guard let self, self.offloadsWhenMemoryIsTight else { return }
            guard case .ready = self.state else { return }
            Task { await self.offload() }
        }
        source.resume()
        pressureSource = source
    }
}
