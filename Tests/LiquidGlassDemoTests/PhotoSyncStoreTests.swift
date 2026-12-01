import Foundation
import GRDB
import Testing
@testable import LiquidGlassDemo

@Suite struct PhotoSyncStoreTests {
    private actor PullController {
        var calls = 0
        var applyChangesOnCall: (@Sendable () throws -> PhotoSyncPullResult)?

        func setHandler(_ handler: @escaping @Sendable () throws -> PhotoSyncPullResult) {
            applyChangesOnCall = handler
        }

        func run() throws -> PhotoSyncPullResult {
            calls += 1
            if let handler = applyChangesOnCall {
                return try handler()
            }
            return PhotoSyncPullResult(
                status: "up_to_date",
                seq: nil,
                upserts: 0,
                tombstones: 0,
                chunksApplied: 0,
                resolvePhotos: nil,
                missingOrIncomplete: nil
            )
        }
    }

    private func makeV3Database(
        at path: String,
        role: String? = nil,
        writerID: String? = nil,
        appliedSeq: Int? = nil,
        publishedSeq: Int? = nil,
        lastResolveError: String? = nil,
        photos: [(id: String, cloudID: String, localID: String)] = []
    ) throws {
        let queue = try DatabaseQueue(path: path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS assets (
                    id TEXT PRIMARY KEY,
                    source_kind TEXT NOT NULL,
                    source_identifier TEXT NOT NULL,
                    file_path TEXT NOT NULL,
                    thumbnail_path TEXT NOT NULL,
                    sha256 TEXT NOT NULL,
                    filename TEXT NOT NULL,
                    captured_at TEXT,
                    width INTEGER,
                    height INTEGER,
                    metadata_json TEXT NOT NULL,
                    imported_at TEXT NOT NULL,
                    is_available INTEGER NOT NULL DEFAULT 1,
                    cloud_identifier TEXT NOT NULL DEFAULT ''
                );
                CREATE TABLE IF NOT EXISTS sync_state (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
                """)
            if let role {
                try db.execute(sql: "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('sync_role', ?)", arguments: [role])
            }
            if let writerID {
                try db.execute(sql: "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('writer_id', ?)", arguments: [writerID])
            }
            if let appliedSeq {
                try db.execute(sql: "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('applied_seq', ?)", arguments: [String(appliedSeq)])
            }
            if let publishedSeq {
                try db.execute(sql: "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('published_seq', ?)", arguments: [String(publishedSeq)])
            }
            if let lastResolveError {
                try db.execute(sql: "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('last_resolve_error', ?)", arguments: [lastResolveError])
            }
            for photo in photos {
                try db.execute(
                    sql: """
                    INSERT OR REPLACE INTO assets(
                        id, source_kind, source_identifier, file_path, thumbnail_path,
                        sha256, filename, captured_at, width, height, metadata_json,
                        imported_at, is_available, cloud_identifier
                    ) VALUES (?, 'apple-photos-full', ?, '', '', ?, ?, NULL, 100, 100, '{}', '2026-12-01T00:00:00Z', 1, ?)
                    """,
                    arguments: [photo.id, photo.localID, "sha-\(photo.id)", "\(photo.id).jpg", photo.cloudID]
                )
            }
        }
    }

    private func writeManifest(in syncDir: URL, writerID: String, latestSeq: Int) throws {
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "format": "photo-search-sync-v1",
            "writer_id": writerID,
            "latest_seq": latestSeq,
            "updated_at": "2026-12-01T00:00:00Z",
            "deltas": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try data.write(to: syncDir.appendingPathComponent("manifest.json"))
    }

    @Test func snapshotLoadHandlesMissingLegacyReaderWriterPendingAndPlaceholder() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-sync-snapshot-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dbPath = root.appendingPathComponent("index.sqlite3").path
        let syncDir = root.appendingPathComponent("PhotoSearchSync")

        // 1. Missing DB and missing sync dir
        let emptySnap = PhotoSyncSnapshot.load(databasePath: dbPath, syncDirectory: syncDir.path)
        #expect(emptySnap.role == .none)
        #expect(!emptySnap.hasPendingRemoteUpdate)
        #expect(!emptySnap.shouldShowInSettings)
        #expect(!emptySnap.remoteManifestPlaceholderExists)

        // 2. .manifest.json.icloud placeholder
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        let placeholderURL = syncDir.appendingPathComponent(".manifest.json.icloud")
        try Data("placeholder".utf8).write(to: placeholderURL)
        let placeholderSnap = PhotoSyncSnapshot.load(databasePath: dbPath, syncDirectory: syncDir.path)
        #expect(placeholderSnap.remoteManifestPlaceholderExists)
        #expect(placeholderSnap.shouldShowInSettings)
        #expect(!placeholderSnap.hasPendingRemoteUpdate)
        try FileManager.default.removeItem(at: placeholderURL)

        // 3. Legacy v2 DB (no sync_state or cloud_identifier) + remote manifest
        let legacyQueue = try DatabaseQueue(path: dbPath)
        try legacyQueue.write { db in
            try db.execute(sql: "CREATE TABLE assets (id TEXT PRIMARY KEY)")
        }
        try writeManifest(in: syncDir, writerID: "writer-A", latestSeq: 3)
        let legacySnap = PhotoSyncSnapshot.load(databasePath: dbPath, syncDirectory: syncDir.path)
        #expect(legacySnap.role == .none)
        #expect(legacySnap.hasPendingRemoteUpdate)
        #expect(legacySnap.shouldShowInSettings)
        try FileManager.default.removeItem(atPath: dbPath)

        // 4. Writer v3 DB
        try makeV3Database(
            at: dbPath,
            role: "writer",
            writerID: "writer-A",
            publishedSeq: 3,
            photos: [("p1", "C1", "L1")]
        )
        let writerSnap = PhotoSyncSnapshot.load(databasePath: dbPath, syncDirectory: syncDir.path)
        #expect(writerSnap.isWriter)
        #expect(!writerSnap.hasPendingRemoteUpdate)
        #expect(writerSnap.shouldShowInSettings)
        #expect(writerSnap.local.availablePhotos == 1)
        #expect(writerSnap.local.withCloudID == 1)
        try FileManager.default.removeItem(atPath: dbPath)

        // 5. Reader v3 DB behind remote, then caught up
        try makeV3Database(
            at: dbPath,
            role: "reader",
            writerID: "writer-A",
            appliedSeq: 2,
            photos: [("p1", "C1", "L1"), ("p2", "C2", "")]
        )
        let behindSnap = PhotoSyncSnapshot.load(databasePath: dbPath, syncDirectory: syncDir.path)
        #expect(behindSnap.role == .reader)
        #expect(behindSnap.hasPendingRemoteUpdate)
        #expect(behindSnap.local.availablePhotos == 2)
        #expect(behindSnap.local.withCloudID == 2)
        #expect(behindSnap.local.withLocalID == 1)
        #expect(behindSnap.local.unresolvedPhotos == 1)

        try makeV3Database(
            at: dbPath,
            role: "reader",
            writerID: "writer-A",
            appliedSeq: 3,
            photos: [("p1", "C1", "L1"), ("p2", "C2", "L2")]
        )
        let currentSnap = PhotoSyncSnapshot.load(databasePath: dbPath, syncDirectory: syncDir.path)
        #expect(!currentSnap.hasPendingRemoteUpdate)
        #expect(currentSnap.local.unresolvedPhotos == 0)
    }

    @MainActor
    @Test func storeSkipsWriterAndUpToDateReaderAndPullsPendingUpdates() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-sync-store-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dbPath = root.appendingPathComponent("index.sqlite3").path
        let syncDir = root.appendingPathComponent("PhotoSearchSync")
        try writeManifest(in: syncDir, writerID: "writer-A", latestSeq: 2)

        // 1. Writer DB is skipped
        try makeV3Database(at: dbPath, role: "writer", writerID: "writer-A", publishedSeq: 2)
        let writerController = PullController()
        let writerStore = PhotoSyncStore(databasePath: dbPath, syncDirectory: syncDir.path) {
            try await writerController.run()
        }
        await writerStore.pullIfNeeded()
        #expect(await writerController.calls == 0)

        // 2. Up-to-date reader DB with 0 unresolved photos is skipped
        try FileManager.default.removeItem(atPath: dbPath)
        try makeV3Database(
            at: dbPath,
            role: "reader",
            writerID: "writer-A",
            appliedSeq: 2,
            photos: [("p1", "C1", "L1")]
        )
        let caughtUpController = PullController()
        let caughtUpStore = PhotoSyncStore(databasePath: dbPath, syncDirectory: syncDir.path) {
            try await caughtUpController.run()
        }
        await caughtUpStore.pullIfNeeded()
        #expect(await caughtUpController.calls == 0)

        // 3. Behind reader DB pulls and triggers onDidApplyChanges
        try makeV3Database(
            at: dbPath,
            role: "reader",
            writerID: "writer-A",
            appliedSeq: 1,
            photos: [("p1", "C1", "L1")]
        )
        let pendingController = PullController()
        await pendingController.setHandler {
            let queue = try DatabaseQueue(path: dbPath)
            try queue.write { db in
                try db.execute(sql: "INSERT OR REPLACE INTO sync_state(key, value) VALUES ('applied_seq', '2')")
            }
            return PhotoSyncPullResult(
                status: "pulled",
                seq: 2,
                upserts: 1,
                tombstones: 0,
                chunksApplied: 1,
                resolvePhotos: nil,
                missingOrIncomplete: nil
            )
        }
        let pendingStore = PhotoSyncStore(databasePath: dbPath, syncDirectory: syncDir.path) {
            try await pendingController.run()
        }
        var appliedNotifications = 0
        pendingStore.onDidApplyChanges = { appliedNotifications += 1 }
        await pendingStore.pullIfNeeded()

        #expect(await pendingController.calls == 1)
        #expect(appliedNotifications == 1)
        #expect(pendingStore.lastPullResult?.status == "pulled")
        #expect(!pendingStore.snapshot.hasPendingRemoteUpdate)
        #expect(pendingStore.lastError == nil)
    }

    @MainActor
    @Test func storeHandlesAlreadyRunningPreventsOverlapAndCapsUnresolvedRetries() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-sync-concurrency-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dbPath = root.appendingPathComponent("index.sqlite3").path
        let syncDir = root.appendingPathComponent("PhotoSearchSync")
        try writeManifest(in: syncDir, writerID: "writer-A", latestSeq: 2)

        // Reader caught up to seq 2, with 1 unresolved photo
        try makeV3Database(
            at: dbPath,
            role: "reader",
            writerID: "writer-A",
            appliedSeq: 2,
            photos: [("p1", "C1", "")]
        )

        @MainActor
        final class PullGate {
            var calls = 0
            var continuation: CheckedContinuation<PhotoSyncPullResult, Error>?

            func waitForNextPull() async throws -> PhotoSyncPullResult {
                calls += 1
                return try await withCheckedThrowingContinuation { continuation = $0 }
            }
        }

        let gate = PullGate()
        let store = PhotoSyncStore(databasePath: dbPath, syncDirectory: syncDir.path) {
            try await gate.waitForNextPull()
        }
        var notifications = 0
        store.onDidApplyChanges = { notifications += 1 }

        let first = Task { await store.pullIfNeeded() }
        while gate.continuation == nil { await Task.yield() }
        #expect(store.isSyncing)

        // Concurrent pullIfNeeded and pullNow must not start a second runner
        await store.pullIfNeeded()
        await store.pullNow()
        #expect(gate.calls == 1)

        gate.continuation?.resume(returning: PhotoSyncPullResult(
            status: "already_running",
            seq: nil,
            upserts: 0,
            tombstones: 0,
            chunksApplied: 0,
            resolvePhotos: nil,
            missingOrIncomplete: nil
        ))
        gate.continuation = nil
        await first.value

        #expect(!store.isSyncing)
        #expect(store.lastError == nil)
        #expect(store.lastPullResult?.status == "already_running")
        #expect(notifications == 0)

        // Second pullIfNeeded in the same session skips unresolved retry automatically
        await store.pullIfNeeded()
        #expect(gate.calls == 1)

        // Resetting retry allowance lets pullIfNeeded attempt resolution once more
        store.resetResolveRetry()
        let third = Task { await store.pullIfNeeded() }
        while gate.continuation == nil { await Task.yield() }
        gate.continuation?.resume(returning: PhotoSyncPullResult(
            status: "up_to_date",
            seq: 2,
            upserts: 0,
            tombstones: 0,
            chunksApplied: 0,
            resolvePhotos: .init(requested: 1, resolved: 0, updated: 0, error: nil),
            missingOrIncomplete: nil
        ))
        gate.continuation = nil
        await third.value
        #expect(gate.calls == 2)
    }
}
