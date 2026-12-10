import Darwin
import Dispatch
import Foundation
import GRDB
import os

enum PhotoSearchBridge {
    static let protocolVersion = 1

    static var defaultSocketPath: String {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/PhotoSearch/search.sock")
            .path
    }

    static func lockPath(forSocketPath socketPath: String) -> String {
        socketPath + ".lock"
    }

    static func sendSyncRequest(
        _ request: BridgeRequest,
        socketPath: String = defaultSocketPath,
        timeoutSeconds: Int = 2
    ) -> BridgeResponse? {
        let utf8 = Array(socketPath.utf8)
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxPathLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, byte) in utf8.enumerated() {
                raw[idx] = byte
            }
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )
        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = Darwin.setsockopt(
            fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )
        _ = Darwin.setsockopt(
            fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        guard var payload = try? JSONEncoder().encode(request) else { return nil }
        payload.append(0x0A)
        let wroteAll = payload.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard wroteAll else { return nil }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while responseData.count < 1024 * 1024 {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                if let nl = chunk[..<count].firstIndex(of: 0x0A) {
                    responseData.append(contentsOf: chunk[..<nl])
                    break
                }
                responseData.append(contentsOf: chunk[..<count])
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        guard !responseData.isEmpty else { return nil }
        return try? JSONDecoder().decode(BridgeResponse.self, from: responseData)
    }

    /// Asks a running headless bridge daemon to yield `search.sock` so the GUI
    /// app can take over without duplicating the 4 GB visual encoder in RAM.
    @discardableResult
    static func requestDaemonHandoff(
        socketPath: String = defaultSocketPath,
        waitTimeout: TimeInterval = 2.0
    ) -> Bool {
        guard PhotoSearchBridgeLock.isHeld(forSocketPath: socketPath) else { return true }
        guard let pong = sendSyncRequest(BridgeRequest(op: "ping"), socketPath: socketPath, timeoutSeconds: 1),
              pong.ok,
              pong.hostKind == "daemon" else {
            return !PhotoSearchBridgeLock.isHeld(forSocketPath: socketPath)
        }
        _ = sendSyncRequest(BridgeRequest(op: "shutdown"), socketPath: socketPath, timeoutSeconds: 2)
        let deadline = Date().addingTimeInterval(waitTimeout)
        while Date() < deadline {
            if !PhotoSearchBridgeLock.isHeld(forSocketPath: socketPath) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        return !PhotoSearchBridgeLock.isHeld(forSocketPath: socketPath)
    }
}

/// Exclusive non-blocking advisory lock (`flock`) protecting `search.sock`
/// ownership so concurrent bridge startups never clobber an active server.
final class PhotoSearchBridgeLock: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        release()
    }

    static func tryAcquire(forSocketPath socketPath: String) -> PhotoSearchBridgeLock? {
        let path = PhotoSearchBridge.lockPath(forSocketPath: socketPath)
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        _ = Darwin.ftruncate(fd, 0)
        let pidText = "\(getpid())\n"
        _ = pidText.withCString { ptr in
            Darwin.write(fd, ptr, strlen(ptr))
        }
        return PhotoSearchBridgeLock(fd: fd)
    }

    static func isHeld(forSocketPath socketPath: String) -> Bool {
        let path = PhotoSearchBridge.lockPath(forSocketPath: socketPath)
        let fd = Darwin.open(path, O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
        if fd >= 0 {
            Darwin.close(fd)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    func release() {
        let fdToClose: Int32 = lock.withLock {
            let current = fd
            fd = -1
            return current
        }
        guard fdToClose >= 0 else { return }
        Darwin.close(fdToClose)
    }
}

struct BridgeRequest: Codable, Sendable {
    var op: String
    var query: String? = nil
    var section: String? = nil
    var time: String? = nil
    var limit: Int? = nil
    var mode: String? = nil
    var loadEncoder: Bool? = nil
    var assetId: String? = nil
}

struct BridgeEncoderStatus: Codable, Sendable, Equatable {
    var available: Bool
    var state: String
    var residentBytes: Int
    var loadProgress: Double
    var loadStage: String
    var lastFailure: String?

    static func unavailable(message: String? = nil) -> Self {
        BridgeEncoderStatus(
            available: false,
            state: "unavailable",
            residentBytes: 0,
            loadProgress: 0,
            loadStage: "",
            lastFailure: message
        )
    }
}

struct BridgePhotoItem: Codable, Sendable, Equatable {
    var id: String
    var filename: String
    var thumbnailPath: String
    var filePath: String
    var capturedAt: String?
    var displayCapturedAt: String?
    var assetType: String
    var displayAssetType: String
    var isVideo: Bool
    var durationSeconds: Double?
    var displayDuration: String?
    var shortCaption: String
    var detailedDescription: String?
    var scene: String?
    var entities: [String]
    var topics: [String]
    var width: Int?
    var height: Int?
    var matchText: Bool
    var matchVisual: Bool
    var matchLabel: String
    var canOpenInPhotos: Bool
    var locationName: String? = nil

    init(photo: IndexedPhoto, canOpenInPhotos: Bool) {
        self.id = photo.id
        self.filename = photo.filename
        self.thumbnailPath = photo.thumbnailPath
        self.filePath = photo.filePath
        self.capturedAt = photo.capturedAt
        self.displayCapturedAt = photo.displayCapturedAt
        self.assetType = photo.assetType
        self.displayAssetType = photo.displayAssetType
        self.isVideo = photo.isVideo
        self.durationSeconds = photo.durationSeconds
        self.displayDuration = photo.displayDuration
        self.shortCaption = photo.shortCaption
        self.detailedDescription = photo.annotation?.detailedDescription
        self.scene = photo.annotation?.scene
        self.entities = photo.annotation?.entities ?? []
        self.topics = photo.annotation?.topics ?? []
        self.width = photo.width
        self.height = photo.height
        self.matchText = photo.matchEvidence?.textMatched ?? false
        self.matchVisual = photo.matchEvidence?.visualMatched ?? false
        self.matchLabel = photo.matchEvidence?.label ?? ""
        self.canOpenInPhotos = canOpenInPhotos
        self.locationName = photo.locationDisplayName
    }
}

struct BridgeIndexingStatus: Codable, Sendable, Equatable {
    var syncRole: String? = nil
    var override: String
    var workerRunning: Bool
    var status: String
    var stage: String
    var message: String
    var pending: Int
    var annotated: Int
    var total: Int
    var ratePerHour: Double?
    var providerId: String
    var providerName: String
    var providerModel: String
    var isLocalModel: Bool
    var modelLoaded: Bool
    var modelState: String? = nil
    var overnightOnly: Bool
    var windowLabel: String
    var scheduleAllowsNow: Bool
    var scheduleReason: String
    var updatedAt: String?
}

struct BridgeResponse: Codable, Sendable {
    var ok: Bool
    var protocolVersion: Int = PhotoSearchBridge.protocolVersion
    var appVersion: String? = AppInfo.versionString
    var hostKind: String? = nil
    var error: String? = nil
    var databaseAvailable: Bool? = nil
    var mode: String? = nil
    var visualSearchRan: Bool? = nil
    var matchedCount: Int? = nil
    var elapsedMs: Double? = nil
    var stats: PhotoLibraryStats? = nil
    var encoder: BridgeEncoderStatus? = nil
    var indexing: BridgeIndexingStatus? = nil
    var notice: String? = nil
    var noticeTitle: String? = nil
    var items: [BridgePhotoItem]? = nil
}

enum PhotoSearchBridgeHandler {
    private static let photosSourceKinds = [
        "apple-photos",
        "apple-photos-full",
        "apple-photos-benchmark",
    ]

    static func handle(
        _ request: BridgeRequest,
        databasePath: String = PhotoSearchDatabase.path,
        encoder: PhotoEncoderStore? = nil,
        indexingRunner: (@Sendable (String) async throws -> BridgeIndexingStatus)? = nil
    ) async -> BridgeResponse {
        let op = request.op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch op {
        case "load":
            guard let encoder else {
                return BridgeResponse(
                    ok: false,
                    error: "The visual search encoder is unavailable in this mode.",
                    encoder: .unavailable()
                )
            }
            let available = await MainActor.run { encoder.isAvailable }
            guard available else {
                let status = await encoderSnapshot(encoder)
                return BridgeResponse(
                    ok: false,
                    error: status.lastFailure ?? "The visual search encoder is not installed.",
                    encoder: status
                )
            }
            // Keep loading detached from request lifetime so an aborted client does
            // not tear down a 4 GB model warm-up mid-flight.
            let ready = await Task { @MainActor in
                await encoder.prepare()
            }.value
            let status = await encoderSnapshot(encoder)
            return BridgeResponse(
                ok: ready,
                error: ready ? nil : (status.lastFailure ?? "Failed to load the visual search encoder."),
                encoder: status
            )

        case "offload":
            guard let encoder else {
                return BridgeResponse(ok: true, encoder: .unavailable())
            }
            await Task { @MainActor in
                await encoder.offload()
            }.value
            let status = await encoderSnapshot(encoder)
            return BridgeResponse(ok: true, encoder: status)

        case "open-in-photos":
            let assetID = (request.assetId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !assetID.isEmpty, assetID.rangeOfCharacter(from: .controlCharacters) == nil else {
                return BridgeResponse(ok: false, error: "Missing or invalid assetId.")
            }
            do {
                try await MainActor.run {
                    try PhotoOriginal.openSynchronously(assetID: assetID, databasePath: databasePath)
                }
                return BridgeResponse(ok: true)
            } catch {
                return BridgeResponse(ok: false, error: error.localizedDescription)
            }

        case "indexing-status", "indexing-start", "indexing-stop", "indexing-resume":
            do {
                let indexing: BridgeIndexingStatus
                if let indexingRunner {
                    indexing = try await indexingRunner(op)
                } else {
                    indexing = try await runIndexingCLI(subcommand: op)
                }
                return BridgeResponse(ok: true, indexing: indexing)
            } catch {
                return BridgeResponse(ok: false, error: error.localizedDescription)
            }

        case "ping", "search":
            let trimmedQuery = (request.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedMode = (request.mode ?? "hybrid").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let resolvedVector: [Float]?
            if let encoder, op == "search", !trimmedQuery.isEmpty, requestedMode != "lexical" {
                let loadIfNeeded = request.loadEncoder ?? true
                resolvedVector = await obtainQueryVector(
                    for: trimmedQuery,
                    encoder: encoder,
                    loadIfNeeded: loadIfNeeded
                )
            } else {
                resolvedVector = nil
            }
            let encoderStatus = await resolveEncoderSnapshot(encoder)
            do {
                var response = try await photoSearchBackground {
                    executeSynchronously(
                        request,
                        databasePath: databasePath,
                        queryVector: resolvedVector,
                        encoderStatus: encoderStatus
                    )
                }
                if op == "search", var items = response.items {
                    let missingIDs = items.compactMap { item in
                        (!item.thumbnailPath.isEmpty && FileManager.default.fileExists(atPath: item.thumbnailPath))
                            ? nil
                            : item.id
                    }
                    if !missingIDs.isEmpty {
                        let fetched = await PhotoPreviewCache.ensurePreviews(
                            forAssetIDs: missingIDs,
                            databasePath: databasePath
                        )
                        if !fetched.isEmpty {
                            for idx in items.indices {
                                if let path = fetched[items[idx].id] {
                                    items[idx].thumbnailPath = path
                                    if items[idx].filePath.isEmpty || !FileManager.default.fileExists(atPath: items[idx].filePath) {
                                        items[idx].filePath = path
                                    }
                                }
                            }
                            response.items = items
                        }
                    }
                }
                return response
            } catch {
                return BridgeResponse(
                    ok: false,
                    error: error.localizedDescription,
                    encoder: encoderStatus
                )
            }

        default:
            let encoderStatus = await resolveEncoderSnapshot(encoder)
            return BridgeResponse(
                ok: false,
                error: "Unsupported bridge op: \(request.op)",
                encoder: encoderStatus
            )
        }
    }

    /// Synchronous path used both by `--search-json` CLI (without MainActor hops)
    /// and by `handle` after resolving any query vector on `@MainActor`.
    static func executeSynchronously(
        _ request: BridgeRequest,
        databasePath: String = PhotoSearchDatabase.path,
        queryVector: [Float]? = nil,
        encoderStatus: BridgeEncoderStatus = .unavailable()
    ) -> BridgeResponse {
        let started = DispatchTime.now().uptimeNanoseconds
        let op = request.op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dbAvailable = databaseExistsAndReady(at: databasePath)

        switch op {
        case "ping":
            guard dbAvailable else {
                return BridgeResponse(
                    ok: true,
                    databaseAvailable: false,
                    elapsedMs: elapsedMilliseconds(since: started),
                    encoder: encoderStatus
                )
            }
            let stats = try? PhotoSearchDatabase.read(at: databasePath) { db in
                try PhotoSearchEngine.loadStats(db)
            }
            return BridgeResponse(
                ok: true,
                databaseAvailable: true,
                elapsedMs: elapsedMilliseconds(since: started),
                stats: stats,
                encoder: encoderStatus
            )

        case "search":
            guard dbAvailable else {
                return BridgeResponse(
                    ok: false,
                    error: "Photo Search index database not found at \(databasePath).",
                    databaseAvailable: false,
                    elapsedMs: elapsedMilliseconds(since: started),
                    encoder: encoderStatus
                )
            }

            let section = PhotoSection.fromBridgeKey(request.section)
            let timeFilter = PhotoTimeFilter.fromBridgeKey(request.time)
            let interval = timeFilter.interval()
            let limit = min(max(request.limit ?? 40, 1), 200)
            let trimmedQuery = (request.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            do {
                let output: PhotoSearchDatabase.Output
                let mode: String
                let visualSearchRan: Bool

                if trimmedQuery.isEmpty {
                    output = try PhotoSearchDatabase.fetch(
                        section: section,
                        databasePath: databasePath,
                        limit: limit,
                        interval: interval
                    )
                    mode = "browse"
                    visualSearchRan = false
                } else {
                    let effectiveVector = (request.mode ?? "hybrid")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased() == "lexical" ? nil : queryVector
                    output = try PhotoSearchEngine.search(
                        query: trimmedQuery,
                        section: section,
                        limit: limit,
                        databasePath: databasePath,
                        queryVector: effectiveVector,
                        interval: interval
                    )
                    visualSearchRan = output.visualSearchRan
                    mode = visualSearchRan ? "hybrid" : "lexical"
                }

                let openableIDs = try photosOpenableIDs(
                    for: output.photos.map(\.id),
                    databasePath: databasePath
                )
                let items = output.photos.map { photo in
                    var item = BridgePhotoItem(
                        photo: photo,
                        canOpenInPhotos: openableIDs.contains(photo.id)
                    )
                    if let resolved = PhotoPreviewCache.resolvedPath(
                        assetID: item.id,
                        storedPath: item.thumbnailPath
                    ) {
                        item.thumbnailPath = resolved
                        if item.filePath.isEmpty || !FileManager.default.fileExists(atPath: item.filePath) {
                            item.filePath = resolved
                        }
                    }
                    return item
                }

                return BridgeResponse(
                    ok: true,
                    databaseAvailable: true,
                    mode: mode,
                    visualSearchRan: visualSearchRan,
                    matchedCount: output.matchedCount,
                    elapsedMs: elapsedMilliseconds(since: started),
                    stats: output.stats,
                    encoder: encoderStatus,
                    notice: output.notice,
                    noticeTitle: output.noticeTitle,
                    items: items
                )
            } catch {
                return BridgeResponse(
                    ok: false,
                    error: error.localizedDescription,
                    databaseAvailable: dbAvailable,
                    elapsedMs: elapsedMilliseconds(since: started),
                    encoder: encoderStatus
                )
            }

        default:
            return BridgeResponse(
                ok: false,
                error: "Unsupported synchronous op: \(request.op)",
                databaseAvailable: dbAvailable,
                elapsedMs: elapsedMilliseconds(since: started),
                encoder: encoderStatus
            )
        }
    }

    static func runCLI(args: [String]) -> Int32 {
        let dbPath = value(of: "--db", in: args) ?? PhotoSearchDatabase.path
        let op = hasFlag("--ping", in: args) ? "ping" : "search"
        let request = BridgeRequest(
            op: op,
            query: value(of: "--query", in: args),
            section: value(of: "--section", in: args),
            time: value(of: "--time", in: args),
            limit: value(of: "--limit", in: args).flatMap(Int.init),
            mode: "lexical"
        )
        let response = executeSynchronously(request, databasePath: dbPath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(response) else {
            FileHandle.standardOutput.write(Data("{\"ok\":false,\"error\":\"Failed to encode JSON\"}\n".utf8))
            return 1
        }
        FileHandle.standardOutput.write(data + Data([0x0A]))
        return response.ok ? 0 : 1
    }

    private final class PipeDataBox: @unchecked Sendable {
        var data = Data()
    }

    private static func runIndexingCLI(subcommand: String) async throws -> BridgeIndexingStatus {
        guard let command = PhotoEncoderCommand.cliCommand(subcommand) else {
            throw PhotoEncoderClient.Failure(
                message: "The Photo Search backend CLI could not be found."
            )
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try runIndexingCLISync(command: command))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runIndexingCLISync(command: [String]) throws -> BridgeIndexingStatus {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        try process.run()

        let stdoutBox = PipeDataBox()
        let stderrBox = PipeDataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()

        let stderrText = String(data: stderrBox.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            throw PhotoEncoderClient.Failure(
                message: stderrText.isEmpty ? "Indexing command failed." : stderrText
            )
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(BridgeIndexingStatus.self, from: stdoutBox.data)
        } catch {
            throw PhotoEncoderClient.Failure(
                message: stderrText.isEmpty
                    ? "Could not read indexing status: \(error.localizedDescription)"
                    : stderrText
            )
        }
    }

    // MARK: - Helpers

    private static let readyReaders = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    private static func databaseExistsAndReady(at path: String) -> Bool {
        guard let reader = try? PhotoSearchIndex.reader(at: path) else { return false }
        let key = reader.identity
        if readyReaders.withLock({ $0.contains(key) }) {
            return true
        }
        let exists = (try? reader.database.read { db in
            try db.tableExists("assets")
        }) ?? false
        if exists {
            readyReaders.withLock { cache in
                if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
                cache.insert(key)
            }
        }
        return exists
    }

    private static func photosOpenableIDs(
        for assetIDs: [String],
        databasePath: String
    ) throws -> Set<String> {
        guard !assetIDs.isEmpty else { return [] }
        return try PhotoSearchDatabase.read(at: databasePath) { db in
            let assetPlaceholders = Array(repeating: "?", count: assetIDs.count).joined(separator: ", ")
            let sourcePlaceholders = Array(repeating: "?", count: photosSourceKinds.count).joined(separator: ", ")
            let sql = """
                SELECT id FROM assets
                WHERE id IN (\(assetPlaceholders))
                  AND is_available = 1
                  AND source_kind IN (\(sourcePlaceholders))
                  AND source_identifier != ''
                """
            let args: [DatabaseValueConvertible?] = assetIDs.map { $0 } + photosSourceKinds.map { $0 }
            let rows = try String.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            return Set(rows)
        }
    }

    @MainActor
    private static func obtainQueryVector(
        for query: String,
        encoder: PhotoEncoderStore?,
        loadIfNeeded: Bool
    ) async -> [Float]? {
        guard let encoder, encoder.isAvailable else { return nil }
        let ready: Bool
        if encoder.isReady {
            ready = true
        } else if loadIfNeeded {
            ready = await Task { @MainActor in
                await encoder.prepare()
            }.value
        } else {
            ready = false
        }
        guard ready else { return nil }
        return await Task { @MainActor in
            await encoder.embed(query)
        }.value
    }

    private static func resolveEncoderSnapshot(_ encoder: PhotoEncoderStore?) async -> BridgeEncoderStatus {
        guard let encoder else { return .unavailable() }
        return await encoderSnapshot(encoder)
    }

    @MainActor
    private static func encoderSnapshot(_ encoder: PhotoEncoderStore?) -> BridgeEncoderStatus {
        guard let encoder else { return .unavailable() }
        switch encoder.state {
        case .unavailable(let message):
            return BridgeEncoderStatus(
                available: false,
                state: "unavailable",
                residentBytes: 0,
                loadProgress: 0,
                loadStage: "",
                lastFailure: encoder.lastFailure ?? message
            )
        case .offloaded:
            return BridgeEncoderStatus(
                available: true,
                state: "offloaded",
                residentBytes: 0,
                loadProgress: 0,
                loadStage: "",
                lastFailure: encoder.lastFailure
            )
        case .loading(let progress, let stage):
            return BridgeEncoderStatus(
                available: true,
                state: "loading",
                residentBytes: 0,
                loadProgress: progress,
                loadStage: stage,
                lastFailure: encoder.lastFailure
            )
        case .ready(let bytes):
            return BridgeEncoderStatus(
                available: true,
                state: "ready",
                residentBytes: bytes,
                loadProgress: 1.0,
                loadStage: "Visual search is ready",
                lastFailure: encoder.lastFailure
            )
        }
    }

    private static func elapsedMilliseconds(since startNs: UInt64) -> Double {
        let elapsed = DispatchTime.now().uptimeNanoseconds &- startNs
        return Double(Int((Double(elapsed) / 100_000.0).rounded())) / 10.0
    }

    static func cliValue(of flag: String, in args: [String]) -> String? {
        var index = 1
        while index < args.count {
            if args[index] == flag, index + 1 < args.count {
                return args[index + 1]
            }
            if args[index].hasPrefix("--"), index + 1 < args.count,
               args[index] != "--search-json", args[index] != "--ping",
               args[index] != "--background", args[index] != "--bridge-daemon" {
                index += 2
            } else {
                index += 1
            }
        }
        return nil
    }

    private static func value(of flag: String, in args: [String]) -> String? {
        cliValue(of: flag, in: args)
    }

    private static func hasFlag(_ flag: String, in args: [String]) -> Bool {
        var index = 1
        while index < args.count {
            if args[index] == flag { return true }
            if args[index].hasPrefix("--"), args[index] != "--search-json", args[index] != "--ping",
               args[index] != "--background", args[index] != "--bridge-daemon", index + 1 < args.count {
                index += 2
            } else {
                index += 1
            }
        }
        return false
    }
}

/// Local Unix-domain socket server exposing hybrid search and encoder lifecycle
/// controls to companion tools such as the Raycast extension without duplicating
/// the 4 GB embedding model in memory.
final class PhotoSearchBridgeServer: @unchecked Sendable {
    private static let maxRequestBytes = 64 * 1024

    let socketPath: String
    let hostKind: String
    private let databasePath: String
    private let encoder: PhotoEncoderStore?
    private let allowShutdown: Bool
    private let onShutdownRequested: (@Sendable () -> Void)?
    private let idleOffloadInterval: TimeInterval?
    private let shouldIdleOffload: (@Sendable () async -> Bool)?
    private let idleOffloadHandler: (@Sendable () async -> Void)?
    private let idleExitInterval: TimeInterval?
    private let shouldIdleExit: (@Sendable () async -> Bool)?
    private let idleExitHandler: (@Sendable () -> Void)?
    private let acceptQueue = DispatchQueue(label: "photo-search.bridge.accept")
    private let clientQueue = DispatchQueue(label: "photo-search.bridge.client", attributes: .concurrent)
    private let lock = NSLock()
    private var acceptSource: DispatchSourceRead?
    private var socketLock: PhotoSearchBridgeLock?
    private var idleWorkItem: DispatchWorkItem?
    private var idleGeneration: UInt64 = 0
    private var idleExitWorkItem: DispatchWorkItem?
    private var idleExitGeneration: UInt64 = 0
    private var inFlightRequests = 0
    private var started = false

    init(
        socketPath: String = PhotoSearchBridge.defaultSocketPath,
        databasePath: String = PhotoSearchDatabase.path,
        encoder: PhotoEncoderStore? = nil,
        hostKind: String = "app",
        allowShutdown: Bool = false,
        onShutdownRequested: (@Sendable () -> Void)? = nil,
        idleOffloadInterval: TimeInterval? = nil,
        shouldIdleOffload: (@Sendable () async -> Bool)? = nil,
        idleOffloadHandler: (@Sendable () async -> Void)? = nil,
        idleExitInterval: TimeInterval? = nil,
        shouldIdleExit: (@Sendable () async -> Bool)? = nil,
        idleExitHandler: (@Sendable () -> Void)? = nil
    ) {
        self.socketPath = socketPath
        self.databasePath = databasePath
        self.encoder = encoder
        self.hostKind = hostKind
        self.allowShutdown = allowShutdown
        self.onShutdownRequested = onShutdownRequested
        self.idleOffloadInterval = idleOffloadInterval
        self.shouldIdleOffload = shouldIdleOffload
        self.idleOffloadHandler = idleOffloadHandler
        self.idleExitInterval = idleExitInterval
        self.shouldIdleExit = shouldIdleExit
        self.idleExitHandler = idleExitHandler
    }

    deinit {
        stop()
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }

        let parent = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        guard let acquiredLock = PhotoSearchBridgeLock.tryAcquire(forSocketPath: socketPath) else {
            throw POSIXError(.EADDRINUSE)
        }
        var keepLock = false
        defer {
            if !keepLock { acquiredLock.release() }
        }

        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: address.sun_path)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < maxPathLen else {
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { rawBuffer in
            rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in utf8.enumerated() {
                rawBuffer[index] = byte
            }
        }

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closedByCancelHandler = false
        defer {
            if !closedByCancelHandler { Darwin.close(listenFD) }
        }

        _ = Darwin.fcntl(listenFD, F_SETFD, FD_CLOEXEC)
        let flags = Darwin.fcntl(listenFD, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(listenFD, F_SETFL, flags | O_NONBLOCK)
        }

        Darwin.unlink(socketPath)
        let bindResult = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.bind(listenFD, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE)
        }
        _ = Darwin.chmod(socketPath, 0o600)

        guard Darwin.listen(listenFD, 16) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            Darwin.unlink(socketPath)
            throw POSIXError(code)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: acceptQueue)
        closedByCancelHandler = true
        source.setEventHandler { [weak self] in
            guard let self else { return }
            while true {
                var clientAddr = sockaddr_un()
                var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                        Darwin.accept(listenFD, sockaddrPtr, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR { break }
                    break
                }
                self.configureAndHandleClient(clientFD)
            }
        }
        source.setCancelHandler {
            Darwin.close(listenFD)
        }
        acceptSource = source
        socketLock = acquiredLock
        keepLock = true
        started = true
        source.resume()
        scheduleIdleExitLocked()
    }

    func stop() {
        cancelIdleOffload()
        cancelIdleExit()
        let state: (DispatchSourceRead, PhotoSearchBridgeLock?)? = lock.withLock {
            guard started, let src = acceptSource else { return nil }
            started = false
            acceptSource = nil
            let heldLock = socketLock
            socketLock = nil
            return (src, heldLock)
        }
        guard let (sourceToCancel, heldLock) = state else { return }
        sourceToCancel.cancel()
        Darwin.unlink(socketPath)
        heldLock?.release()
    }

    func recordEncoderActivity() {
        scheduleIdleOffload()
    }

    private func scheduleIdleExit() {
        lock.withLock {
            scheduleIdleExitLocked()
        }
    }

    private func scheduleIdleExitLocked() {
        guard started, inFlightRequests == 0,
              let interval = idleExitInterval, interval > 0 else { return }
        idleExitWorkItem?.cancel()
        idleExitGeneration &+= 1
        let generation = idleExitGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let canProceed = self.lock.withLock { () -> Bool in
                guard self.started, self.idleExitGeneration == generation, self.inFlightRequests == 0 else {
                    return false
                }
                self.idleExitWorkItem = nil
                return true
            }
            guard canProceed else { return }
            let shouldExit = self.shouldIdleExit
            let exitHandler = self.idleExitHandler
            Task.detached(priority: .utility) { [weak self] in
                if let shouldExit, !(await shouldExit()) {
                    self?.scheduleIdleExit()
                    return
                }
                guard let self else { return }
                let stillCurrent = self.lock.withLock {
                    self.started && self.idleExitGeneration == generation && self.inFlightRequests == 0
                }
                guard stillCurrent else { return }
                if let exitHandler {
                    exitHandler()
                } else {
                    self.stop()
                }
            }
        }
        idleExitWorkItem = item
        acceptQueue.asyncAfter(deadline: .now() + interval, execute: item)
    }

    private func cancelIdleExit() {
        let workItem: DispatchWorkItem? = lock.withLock {
            idleExitGeneration &+= 1
            let work = idleExitWorkItem
            idleExitWorkItem = nil
            return work
        }
        workItem?.cancel()
    }

    private func scheduleIdleOffload() {
        guard let interval = idleOffloadInterval, interval > 0 else { return }
        let workItem: DispatchWorkItem = lock.withLock {
            idleWorkItem?.cancel()
            idleGeneration &+= 1
            let generation = idleGeneration
            var item: DispatchWorkItem!
            item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let isCurrent = self.lock.withLock { () -> Bool in
                    guard self.idleGeneration == generation else { return false }
                    self.idleWorkItem = nil
                    return true
                }
                guard isCurrent else { return }
                let shouldOffload = self.shouldIdleOffload
                let customHandler = self.idleOffloadHandler
                let encoder = self.encoder
                Task.detached(priority: .utility) { [weak self] in
                    if let shouldOffload, !(await shouldOffload()) { return }
                    guard let self else { return }
                    let stillCurrent = self.lock.withLock { self.idleGeneration == generation }
                    guard stillCurrent else { return }
                    if let customHandler {
                        await customHandler()
                    } else if let encoder {
                        let isReady = await MainActor.run { encoder.isReady }
                        if isReady {
                            await encoder.offload()
                            AppLog.app.notice("Auto-offloaded idle visual search encoder")
                        }
                    }
                }
            }
            idleWorkItem = item
            return item
        }
        acceptQueue.asyncAfter(deadline: .now() + interval, execute: workItem)
    }

    private func cancelIdleOffload() {
        let workItem: DispatchWorkItem? = lock.withLock {
            idleGeneration &+= 1
            let work = idleWorkItem
            idleWorkItem = nil
            return work
        }
        workItem?.cancel()
    }

    private func configureAndHandleClient(_ clientFD: Int32) {
        _ = Darwin.fcntl(clientFD, F_SETFD, FD_CLOEXEC)
        // Accepted sockets can inherit O_NONBLOCK from the listening socket on
        // macOS; switch back to blocking mode so large responses do not stop at
        // the 8 KB AF_UNIX send buffer boundary with EAGAIN.
        let clientFlags = Darwin.fcntl(clientFD, F_GETFL, 0)
        if clientFlags >= 0 && (clientFlags & O_NONBLOCK) != 0 {
            _ = Darwin.fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
        }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            clientFD,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(
            clientFD,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        )
        var sendTimeout = timeval(tv_sec: 15, tv_usec: 0)
        _ = Darwin.setsockopt(
            clientFD,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &sendTimeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        let databasePath = databasePath
        let encoder = encoder
        let hostKind = hostKind
        clientQueue.async { [weak self] in
            let requestResult = Self.readRequest(from: clientFD)
            switch requestResult {
            case .empty:
                Darwin.close(clientFD)
            case .failure(let message):
                Self.writeResponse(BridgeResponse(ok: false, hostKind: hostKind, error: message), to: clientFD)
                Darwin.close(clientFD)
            case .request(let request):
                let op = request.op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if op == "shutdown" {
                    if let self, self.allowShutdown {
                        Self.writeResponse(BridgeResponse(ok: true, hostKind: hostKind), to: clientFD)
                        Darwin.close(clientFD)
                        if let onShutdownRequested = self.onShutdownRequested {
                            onShutdownRequested()
                        } else {
                            self.stop()
                        }
                    } else {
                        Self.writeResponse(
                            BridgeResponse(
                                ok: false,
                                hostKind: hostKind,
                                error: "Shutdown is only supported by the headless bridge daemon."
                            ),
                            to: clientFD
                        )
                        Darwin.close(clientFD)
                    }
                    return
                }

                if let self {
                    let cancelWork: DispatchWorkItem? = self.lock.withLock {
                        self.inFlightRequests += 1
                        self.idleExitGeneration &+= 1
                        let work = self.idleExitWorkItem
                        self.idleExitWorkItem = nil
                        return work
                    }
                    cancelWork?.cancel()
                }

                Task.detached(priority: .userInitiated) { [weak self] in
                    var response = await PhotoSearchBridgeHandler.handle(
                        request,
                        databasePath: databasePath,
                        encoder: encoder
                    )
                    response.hostKind = hostKind
                    if let self {
                        let requestedHybrid = (request.mode ?? "hybrid")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased() != "lexical"
                        if op == "offload" {
                            self.cancelIdleOffload()
                        } else if (op == "load" && response.ok)
                            || (op == "search" && (response.visualSearchRan == true
                                || (requestedHybrid && response.encoder?.state == "ready"))) {
                            self.scheduleIdleOffload()
                        }
                        self.lock.withLock {
                            self.inFlightRequests = max(0, self.inFlightRequests - 1)
                            self.scheduleIdleExitLocked()
                        }
                    }
                    let finalResponse = response
                    let replyQueue = self?.clientQueue
                    let writeAndClose: @Sendable () -> Void = {
                        Self.writeResponse(finalResponse, to: clientFD)
                        Darwin.close(clientFD)
                    }
                    if let replyQueue {
                        replyQueue.async(execute: writeAndClose)
                    } else {
                        writeAndClose()
                    }
                }
            }
        }
    }

    private enum ReadResult {
        case empty
        case failure(String)
        case request(BridgeRequest)
    }

    private static func readRequest(from fd: Int32) -> ReadResult {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < maxRequestBytes {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                if let newline = chunk[..<count].firstIndex(of: 0x0A) {
                    buffer.append(contentsOf: chunk[..<newline])
                    break
                }
                buffer.append(contentsOf: chunk[..<count])
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return .failure("Failed to read request from socket.")
            }
        }
        if buffer.count >= maxRequestBytes {
            return .failure("Request exceeds maximum size.")
        }
        guard !buffer.isEmpty else { return .empty }
        do {
            let request = try JSONDecoder().decode(BridgeRequest.self, from: buffer)
            return .request(request)
        } catch {
            return .failure("Invalid JSON request: \(error.localizedDescription)")
        }
    }

    private static func writeResponse(_ response: BridgeResponse, to fd: Int32) {
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.withoutEscapingSlashes]
        guard var payload = try? jsonEncoder.encode(response) else { return }
        payload.append(0x0A)
        payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}

/// Headless process host for `search.sock` and the local visual-search encoder.
///
/// Invoked via `--bridge-daemon` before `LiquidGlassDemoApp.main()` so AppKit,
/// SwiftUI, the Dock icon, and the menu bar tray never initialize.
enum PhotoSearchBridgeDaemon {
    static let defaultIdleOffloadSeconds: TimeInterval = 600
    static let defaultIdleExitSeconds: TimeInterval = 1800

    private final class ShutdownCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var server: PhotoSearchBridgeServer?
        private let onStopMain: @Sendable () -> Void

        init(onStopMain: @escaping @Sendable () -> Void) {
            self.onStopMain = onStopMain
        }

        func attach(_ server: PhotoSearchBridgeServer) {
            lock.withLock {
                self.server = server
            }
        }

        func shutdown() {
            let serverToStop: PhotoSearchBridgeServer? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                let current = server
                server = nil
                return current
            }
            guard let serverToStop else { return }
            serverToStop.stop()
            DispatchQueue.main.async {
                self.onStopMain()
            }
        }
    }

    static func run(args: [String]) -> Int32 {
        let socketPath = PhotoSearchBridgeHandler.cliValue(of: "--socket", in: args)
            ?? PhotoSearchBridge.defaultSocketPath
        let databasePath = PhotoSearchBridgeHandler.cliValue(of: "--db", in: args)
            ?? PhotoSearchDatabase.path
        let idleOffload = PhotoSearchBridgeHandler.cliValue(of: "--idle-offload", in: args)
            .flatMap(TimeInterval.init) ?? defaultIdleOffloadSeconds
        let idleExit = PhotoSearchBridgeHandler.cliValue(of: "--idle-exit", in: args)
            .flatMap(TimeInterval.init) ?? defaultIdleExitSeconds

        let encoder = MainActor.assumeIsolated { PhotoEncoderStore() }
        let coordinator = ShutdownCoordinator {
            MainActor.assumeIsolated {
                encoder.shutdown()
            }
            CFRunLoopStop(CFRunLoopGetMain())
        }

        let server = PhotoSearchBridgeServer(
            socketPath: socketPath,
            databasePath: databasePath,
            encoder: encoder,
            hostKind: "daemon",
            allowShutdown: true,
            onShutdownRequested: {
                AppLog.app.notice("Headless search bridge received shutdown request")
                coordinator.shutdown()
            },
            idleOffloadInterval: idleOffload > 0 ? idleOffload : nil,
            shouldIdleOffload: { true },
            idleExitInterval: idleExit > 0 ? idleExit : nil,
            shouldIdleExit: {
                await MainActor.run { !encoder.isLoading }
            },
            idleExitHandler: {
                AppLog.app.notice("Headless search bridge exiting after idle timeout")
                coordinator.shutdown()
            }
        )
        coordinator.attach(server)

        do {
            try server.start()
        } catch let error as POSIXError where error.code == .EADDRINUSE {
            // Another bridge daemon or the GUI app already owns this socket.
            MainActor.assumeIsolated { encoder.shutdown() }
            return 0
        } catch {
            let message = "Failed to start headless search bridge: \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(message.utf8))
            MainActor.assumeIsolated { encoder.shutdown() }
            return 1
        }

        AppLog.app.notice("Started headless search bridge at \(socketPath, privacy: .public)")

        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                coordinator.shutdown()
            }
            source.resume()
            signalSources.append(source)
        }

        let keepAlivePort = Port()
        RunLoop.main.add(keepAlivePort, forMode: .default)
        CFRunLoopRun()
        RunLoop.main.remove(keepAlivePort, forMode: .default)

        for source in signalSources {
            source.cancel()
        }
        server.stop()
        return 0
    }
}
