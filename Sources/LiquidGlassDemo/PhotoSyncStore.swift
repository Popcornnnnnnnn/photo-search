import Darwin
import Foundation
import GRDB
import Observation
import Photos

enum PhotoSyncRole: String, Equatable, Sendable {
    case writer
    case reader
    case none
}

struct PhotoSyncRemoteManifest: Decodable, Equatable, Sendable {
    struct DeltaEntry: Decodable, Equatable, Sendable {
        let seq: Int
    }

    let writerId: String
    let latestSeq: Int
    let updatedAt: String?
    let deltas: [DeltaEntry]?
}

struct PhotoSyncLocalState: Equatable, Sendable {
    let role: PhotoSyncRole
    let writerID: String?
    let appliedSeq: Int?
    let publishedSeq: Int?
    let lastPulledAt: Date?
    let lastPushedAt: Date?
    let lastResolveError: String?
    let availablePhotos: Int
    let withCloudID: Int
    let withLocalID: Int
    let unresolvedPhotos: Int

    static let empty = PhotoSyncLocalState(
        role: .none,
        writerID: nil,
        appliedSeq: nil,
        publishedSeq: nil,
        lastPulledAt: nil,
        lastPushedAt: nil,
        lastResolveError: nil,
        availablePhotos: 0,
        withCloudID: 0,
        withLocalID: 0,
        unresolvedPhotos: 0
    )
}

struct PhotoSyncSnapshot: Equatable, Sendable {
    let syncDirectory: String
    let remoteManifest: PhotoSyncRemoteManifest?
    let remoteManifestPlaceholderExists: Bool
    let local: PhotoSyncLocalState

    var role: PhotoSyncRole { local.role }
    var isWriter: Bool { role == .writer }

    var hasPendingRemoteUpdate: Bool {
        guard !isWriter, let remote = remoteManifest else { return false }
        guard let appliedSeq = local.appliedSeq, let writerID = local.writerID else { return true }
        return writerID != remote.writerId || appliedSeq < remote.latestSeq
    }

    var needsPhotosAccess: Bool {
        local.lastResolveError?.contains("Photos access was not granted") == true
    }

    var shouldShowInSettings: Bool {
        role != .none || remoteManifest != nil || remoteManifestPlaceholderExists
    }

    static var defaultSyncDirectory: String {
        if let override = ProcessInfo.processInfo.environment["PHOTO_SEARCH_SYNC_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/PhotoSearchSync")
            .path
    }

    static func readRole(at databasePath: String = PhotoSearchDatabase.path) -> PhotoSyncRole {
        guard FileManager.default.fileExists(atPath: databasePath) else { return .none }
        let role: PhotoSyncRole? = try? PhotoSearchDatabase.read(at: databasePath) { db in
            guard try db.tableExists("sync_state"),
                  let raw = try String.fetchOne(
                      db,
                      sql: "SELECT value FROM sync_state WHERE key = ?",
                      arguments: ["sync_role"]
                  ) else { return PhotoSyncRole.none }
            return PhotoSyncRole(rawValue: raw) ?? PhotoSyncRole.none
        }
        return role ?? PhotoSyncRole.none
    }

    static func load(
        databasePath: String = PhotoSearchDatabase.path,
        syncDirectory: String = defaultSyncDirectory
    ) -> PhotoSyncSnapshot {
        let syncURL = URL(fileURLWithPath: syncDirectory)
        let manifestURL = syncURL.appendingPathComponent("manifest.json")
        let placeholderURL = syncURL.appendingPathComponent(".manifest.json.icloud")

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let remoteManifest: PhotoSyncRemoteManifest?
        if let data = try? Data(contentsOf: manifestURL) {
            remoteManifest = try? decoder.decode(PhotoSyncRemoteManifest.self, from: data)
        } else {
            remoteManifest = nil
        }
        let placeholderExists = FileManager.default.fileExists(atPath: placeholderURL.path)

        let localState = readLocalState(at: databasePath)
        return PhotoSyncSnapshot(
            syncDirectory: syncDirectory,
            remoteManifest: remoteManifest,
            remoteManifestPlaceholderExists: placeholderExists,
            local: localState
        )
    }

    private static func readLocalState(at databasePath: String) -> PhotoSyncLocalState {
        guard FileManager.default.fileExists(atPath: databasePath) else { return .empty }
        return (try? PhotoSearchDatabase.read(at: databasePath) { db in
            guard try db.tableExists("sync_state") else { return .empty }
            var state: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT key, value FROM sync_state") {
                if let key: String = row["key"], let value: String = row["value"] {
                    state[key] = value
                }
            }

            let role = PhotoSyncRole(rawValue: state["sync_role"] ?? "") ?? .none
            let writerID = nonEmpty(state["writer_id"])
            let appliedSeq = state["applied_seq"].flatMap(Int.init)
            let publishedSeq = state["published_seq"].flatMap(Int.init)
            let lastPulledAt = state["last_pulled_at"].flatMap(PhotoWorkerStatus.parseTimestamp)
            let lastPushedAt = state["last_pushed_at"].flatMap(PhotoWorkerStatus.parseTimestamp)
            let lastResolveError = nonEmpty(state["last_resolve_error"])

            var availablePhotos = 0
            var withCloudID = 0
            var withLocalID = 0
            var unresolvedPhotos = 0

            let hasCloudIDColumn = try db.columns(in: "assets").contains { $0.name == "cloud_identifier" }
            if hasCloudIDColumn {
                let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT
                        COUNT(*) AS total_photos,
                        COALESCE(SUM(CASE WHEN cloud_identifier != '' THEN 1 ELSE 0 END), 0) AS with_cloud_id,
                        COALESCE(SUM(CASE WHEN source_identifier != '' THEN 1 ELSE 0 END), 0) AS with_local_id,
                        COALESCE(SUM(CASE WHEN cloud_identifier != '' AND source_identifier = '' THEN 1 ELSE 0 END), 0) AS unresolved_photos
                    FROM assets
                    WHERE source_kind IN ('apple-photos', 'apple-photos-full', 'apple-photos-benchmark')
                      AND is_available = 1
                    """
                )
                if let row {
                    availablePhotos = row["total_photos"] ?? 0
                    withCloudID = row["with_cloud_id"] ?? 0
                    withLocalID = row["with_local_id"] ?? 0
                    unresolvedPhotos = row["unresolved_photos"] ?? 0
                }
            }

            return PhotoSyncLocalState(
                role: role,
                writerID: writerID,
                appliedSeq: appliedSeq,
                publishedSeq: publishedSeq,
                lastPulledAt: lastPulledAt,
                lastPushedAt: lastPushedAt,
                lastResolveError: lastResolveError,
                availablePhotos: availablePhotos,
                withCloudID: withCloudID,
                withLocalID: withLocalID,
                unresolvedPhotos: unresolvedPhotos
            )
        }) ?? .empty
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

struct PhotoSyncPullResult: Decodable, Equatable, Sendable {
    struct ResolvePhotos: Decodable, Equatable, Sendable {
        let requested: Int
        let resolved: Int
        let updated: Int
        let error: String?
    }

    let status: String
    let seq: Int?
    let upserts: Int?
    let tombstones: Int?
    let chunksApplied: Int?
    let resolvePhotos: ResolvePhotos?
    let missingOrIncomplete: [String]?

    var didMutateDatabase: Bool {
        status == "pulled" || (resolvePhotos?.updated ?? 0) > 0
    }
}

@Observable
@MainActor
final class PhotoSyncStore {
    private(set) var snapshot: PhotoSyncSnapshot
    private(set) var isSyncing = false
    private(set) var lastPullResult: PhotoSyncPullResult?
    private(set) var lastError: String?

    @ObservationIgnored var onDidApplyChanges: (@MainActor () -> Void)?

    @ObservationIgnored private let databasePath: String
    @ObservationIgnored private let syncDirectory: String
    @ObservationIgnored private let pullRunner: @Sendable () async throws -> PhotoSyncPullResult
    @ObservationIgnored private var isPreparingPull = false
    @ObservationIgnored private var hasAttemptedSessionResolve = false

    init(
        databasePath: String = PhotoSearchDatabase.path,
        syncDirectory: String = PhotoSyncSnapshot.defaultSyncDirectory,
        pullRunner: (@Sendable () async throws -> PhotoSyncPullResult)? = nil
    ) {
        self.databasePath = databasePath
        self.syncDirectory = syncDirectory
        self.pullRunner = pullRunner ?? {
            try await Self.runCLI(syncDirectory: syncDirectory)
        }
        self.snapshot = PhotoSyncSnapshot.load(databasePath: databasePath, syncDirectory: syncDirectory)
    }

    func refresh() async {
        let databasePath = databasePath
        let syncDirectory = syncDirectory
        let next = await Task.detached(priority: .utility) {
            PhotoSyncSnapshot.load(databasePath: databasePath, syncDirectory: syncDirectory)
        }.value
        snapshot = next
    }

    func pullIfNeeded() async {
        guard !isSyncing, !isPreparingPull else { return }
        isPreparingPull = true
        await refresh()
        isPreparingPull = false
        guard !isSyncing else { return }
        guard !snapshot.isWriter else { return }

        let needsUpdate = snapshot.hasPendingRemoteUpdate
        let needsResolve = snapshot.role == .reader
            && snapshot.local.unresolvedPhotos > 0
            && !hasAttemptedSessionResolve
            && !snapshot.needsPhotosAccess
        guard needsUpdate || needsResolve else { return }
        if needsResolve && !needsUpdate {
            hasAttemptedSessionResolve = true
        }
        await performPull(afterRefresh: true)
    }

    func pullNow() async {
        await performPull(afterRefresh: false)
    }

    func resetResolveRetry() {
        hasAttemptedSessionResolve = false
    }

    static func requestAppPhotosAccessIfNeeded() async {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
    }

    private func performPull(afterRefresh: Bool) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        if !afterRefresh {
            await refresh()
        }
        guard !snapshot.isWriter else { return }

        lastError = nil
        do {
            let result = try await pullRunner()
            lastPullResult = result
            if let resolveError = result.resolvePhotos?.error, !resolveError.isEmpty {
                hasAttemptedSessionResolve = true
            }
            await refresh()
            if result.didMutateDatabase {
                onDidApplyChanges?()
            }
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
        }
    }

    private final class PipeDataBox: @unchecked Sendable {
        var data = Data()
    }

    nonisolated private static func runCLI(syncDirectory: String) async throws -> PhotoSyncPullResult {
        guard let command = PhotoEncoderCommand.cliCommand("sync-pull", arguments: ["--sync-dir", syncDirectory]) else {
            throw PhotoEncoderClient.Failure(message: "The Photo Search backend could not be found.")
        }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try runCLISync(command: command))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    nonisolated private static func runCLISync(command: [String]) throws -> PhotoSyncPullResult {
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
                message: stderrText.isEmpty ? "iCloud sync pull failed." : stderrText
            )
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(PhotoSyncPullResult.self, from: stdoutBox.data)
        } catch {
            throw PhotoEncoderClient.Failure(
                message: stderrText.isEmpty
                    ? "Could not read sync pull output: \(error.localizedDescription)"
                    : stderrText
            )
        }
    }
}
