import Foundation
import GRDB
import Testing
@testable import LiquidGlassDemo

@Suite struct PhotoSearchEngineTests {
    /// Temporary index shaped like the worker's schema, so search runs on the same
    /// tables and columns the Python backend writes.
    struct Fixture {
        let directory: URL
        let path: String
    }

    private func makeFixture() throws -> Fixture {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-search-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("photo-search.sqlite3").path
        let queue = try DatabaseQueue(path: path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE assets (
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
                    is_available INTEGER NOT NULL DEFAULT 1
                );
                CREATE TABLE artifacts (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    asset_id TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    producer TEXT NOT NULL,
                    model TEXT NOT NULL DEFAULT '',
                    prompt_version TEXT NOT NULL DEFAULT '',
                    schema_version TEXT NOT NULL DEFAULT '',
                    preprocess_version TEXT NOT NULL DEFAULT '',
                    input_sha256 TEXT NOT NULL,
                    data_json TEXT NOT NULL,
                    raw_text TEXT NOT NULL DEFAULT '',
                    created_at TEXT NOT NULL,
                    is_active INTEGER NOT NULL DEFAULT 1
                );
                CREATE TABLE search_docs (
                    asset_id TEXT PRIMARY KEY,
                    asset_type TEXT NOT NULL DEFAULT 'other',
                    short_caption TEXT NOT NULL DEFAULT '',
                    search_text TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE processing_skips (
                    asset_id TEXT NOT NULL,
                    stage TEXT NOT NULL,
                    reason TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    PRIMARY KEY(asset_id, stage)
                );
                CREATE TABLE embeddings (
                    asset_id TEXT NOT NULL,
                    namespace TEXT NOT NULL,
                    model TEXT NOT NULL,
                    model_revision TEXT NOT NULL DEFAULT '',
                    prompt_version TEXT NOT NULL DEFAULT '',
                    input_sha256 TEXT NOT NULL,
                    dimensions INTEGER NOT NULL,
                    vector BLOB NOT NULL,
                    created_at TEXT NOT NULL,
                    is_active INTEGER NOT NULL DEFAULT 1,
                    PRIMARY KEY(asset_id, namespace, model, model_revision, prompt_version, input_sha256)
                );
                """)
        }
        try queue.close()
        return Fixture(directory: directory, path: path)
    }

    private func addPhoto(
        _ path: String,
        id: String,
        caption: String,
        assetType: String = "photo",
        capturedAt: String? = nil
    ) throws {
        let queue = try DatabaseQueue(path: path)
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO assets(
                        id, source_kind, source_identifier, file_path, thumbnail_path, sha256,
                        filename, captured_at, width, height, metadata_json, imported_at, is_available
                    ) VALUES (?, 'file', ?, ?, ?, ?, ?, ?, 100, 100, '{}', ?, 1)
                    """,
                arguments: [id, id, "/unused-\(id).jpg", "/unused-\(id).jpg", id,
                            "\(id).jpg", capturedAt, "2026-01-01T00:00:00Z"]
            )
            try db.execute(
                sql: """
                    INSERT INTO artifacts(
                        asset_id, kind, producer, model, input_sha256, data_json, created_at, is_active
                    ) VALUES (?, 'annotation', 'test', 'test-model', ?, ?, ?, 1)
                    """,
                arguments: [id, id, #"{"asset_type":"\#(assetType)","short_caption":"\#(caption)"}"#,
                            "2026-01-01T00:00:00Z"]
            )
            try db.execute(
                sql: "INSERT INTO search_docs(asset_id, asset_type, short_caption, search_text, updated_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [id, assetType, caption, caption.lowercased(), "2026-01-01T00:00:00Z"]
            )
        }
        try queue.close()
    }

    private func cleanUp(_ fixture: Fixture) {
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    /// Stores one active vector under the pinned contract the engine accepts.
    private func addEmbedding(_ path: String, id: String, vector: [Float], video: Bool = false) throws {
        let queue = try DatabaseQueue(path: path)
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO embeddings(
                        asset_id, namespace, model, model_revision, prompt_version,
                        input_sha256, dimensions, vector, created_at, is_active
                    ) VALUES (?, ?, 'Qwen/Qwen3-VL-Embedding-2B',
                              '9f2f7e710d6d81056aa5c0a4f04764fec6bb7bda',
                              ?, ?, 2048, ?, ?, 1)
                    """,
                arguments: [id, video ? "video-retrieval-v1" : "image-retrieval-v1",
                            video ? "official-wrapper-393e2978:video-summary-v1"
                                : "official-wrapper-393e2978:document-default-v1",
                            id, vector.withUnsafeBufferPointer { Data(buffer: $0) },
                            "2026-01-01T00:00:00Z"]
            )
        }
        try queue.close()
    }

    /// A query vector close to one axis, matching the shape the encoder returns.
    private func axisVector(_ axis: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: 2048)
        vector[axis] = 1
        return vector
    }

    @Test func passwordSearchRejectsWeakVideoRecallButKeepsTextAndSemanticMatches() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        func vector(_ similarity: Float) -> [Float] {
            var result = axisVector(0)
            result[0] = similarity
            result[1] = sqrt(1 - similarity * similarity)
            return result
        }
        try addPhoto(fixture.path, id: "password-photo", caption: "密码输入框")
        try addEmbedding(fixture.path, id: "password-photo", vector: vector(0.47))
        // Reproduce the measured 0.46 false positive from a cycling video.
        try addPhoto(fixture.path, id: "cycling", caption: "夜间公路自行车骑行", assetType: "video")
        try addEmbedding(fixture.path, id: "cycling", vector: vector(0.46), video: true)
        try addPhoto(fixture.path, id: "weak-video", caption: "户外运动", assetType: "video")
        try addEmbedding(fixture.path, id: "weak-video", vector: vector(0.54), video: true)
        // Preserve video recall without shared words above the separate gate.
        try addPhoto(fixture.path, id: "semantic-video", caption: "登录认证界面", assetType: "video")
        try addEmbedding(fixture.path, id: "semantic-video", vector: vector(0.56), video: true)
        // An exact transcript/OCR hit must survive even with a weak vector.
        try addPhoto(fixture.path, id: "spoken-password", caption: "讲解密码设置步骤", assetType: "video")
        try addEmbedding(fixture.path, id: "spoken-password", vector: vector(0.20), video: true)
        // Image-vector recall has a lower gate than video summaries.
        try addPhoto(fixture.path, id: "semantic-photo", caption: "账号安全窗口")
        try addEmbedding(fixture.path, id: "semantic-photo", vector: vector(0.47))
        try addPhoto(fixture.path, id: "weak-photo", caption: "工伤保险咨询聊天")
        try addEmbedding(fixture.path, id: "weak-photo", vector: vector(0.41))

        let output = try PhotoSearchEngine.search(query: "密码", section: .all,
                                                  databasePath: fixture.path, queryVector: axisVector(0))
        #expect(Set(output.photos.map(\.id)) ==
                Set(["password-photo", "semantic-video", "spoken-password", "semantic-photo"]))
        let videos = try PhotoSearchEngine.search(query: "密码", section: .video,
                                                  databasePath: fixture.path, queryVector: axisVector(0))
        #expect(Set(videos.photos.map(\.id)) == Set(["semantic-video", "spoken-password"]))
    }

    @Test func partialTextEvidencePreservesLowerConfidenceImageRecall() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        let query = "从副驾驶看别人开宝马走在林荫路上"
        let caption = "宝马林荫路"
        let coverage = PhotoSearchEngine.textCoverage(query: query, text: caption)
        #expect(coverage >= 0.25 && coverage < 0.50)
        try addPhoto(fixture.path, id: "car", caption: caption)
        var vector = axisVector(0)
        vector[0] = 0.42
        vector[1] = sqrt(1 - 0.42 * 0.42)
        try addEmbedding(fixture.path, id: "car", vector: vector)
        let output = try PhotoSearchEngine.search(query: query, section: .all,
                                                  databasePath: fixture.path, queryVector: axisVector(0))
        #expect(output.photos.map(\.id) == ["car"])
    }

    @Test func wholeVideoVectorAndTranscriptReturnOneVideoWithDuration() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "video", caption: "海边骑行", assetType: "video")
        try addPhoto(fixture.path, id: "photo", caption: "海边骑行")
        try addEmbedding(fixture.path, id: "video", vector: axisVector(0))
        let queue = try DatabaseQueue(path: fixture.path)
        try queue.write { db in
            try db.execute(sql: "UPDATE assets SET metadata_json = ? WHERE id='video'",
                           arguments: ["{\"media_type\":\"video\",\"duration_seconds\":65}"])
            try db.execute(sql: "UPDATE search_docs SET search_text = search_text || ' 明天去蓝色灯塔' WHERE asset_id='video'")
            try db.execute(sql: "UPDATE embeddings SET namespace='video-retrieval-v1', prompt_version='official-wrapper-393e2978:video-summary-v1' WHERE asset_id='video'")
        }
        try queue.close()
        let semantic = try PhotoSearchEngine.search(query: "沙滩自行车", section: .video,
                                                    databasePath: fixture.path, queryVector: axisVector(0))
        #expect(semantic.photos.map(\.id) == ["video"])
        #expect(semantic.photos.first?.isVideo == true)
        #expect(semantic.photos.first?.displayDuration == "1:05")
        let spoken = try PhotoSearchEngine.search(query: "蓝色灯塔", section: .all, databasePath: fixture.path)
        #expect(spoken.photos.map(\.id) == ["video"])
        let photos = try PhotoSearchDatabase.fetch(section: .photo, databasePath: fixture.path)
        #expect(photos.photos.map(\.id) == ["photo"])
        let videos = try PhotoSearchDatabase.fetch(section: .video, databasePath: fixture.path)
        #expect(videos.photos.map(\.id) == ["video"])
        #expect(videos.photos.first?.displayDuration == "1:05")
    }

    @Test func queryVectorFindsPhotosWithoutSharedWords() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "lookalike", caption: "高架水泥柱旁的骑行者")
        try addPhoto(fixture.path, id: "other", caption: "室内桌面")
        try addEmbedding(fixture.path, id: "lookalike", vector: axisVector(0))
        try addEmbedding(fixture.path, id: "other", vector: axisVector(1))

        let output = try PhotoSearchEngine.search(
            query: "桥下休息", section: .all, databasePath: fixture.path,
            queryVector: axisVector(0)
        )

        #expect(output.photos.map(\.id) == ["lookalike"])
        #expect(output.notice == nil)
    }

    @Test func lexicalSearchStillRunsWithoutAQueryVector() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "lookalike", caption: "高架水泥柱旁的骑行者")
        try addEmbedding(fixture.path, id: "lookalike", vector: axisVector(0))

        let output = try PhotoSearchEngine.search(query: "桥下休息", section: .all,
                                                  databasePath: fixture.path)

        #expect(output.photos.isEmpty)
        #expect(output.notice?.contains("Visual search is unavailable") == true)
    }

    @Test func exactErrorCodeOutranksIncidentalWords() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "lookalike", caption: "OpenCode editor")
        try addPhoto(fixture.path, id: "correct", caption: "OpenCode ECONNREFUSED")

        let output = try PhotoSearchEngine.search(query: "ECONNREFUSED", section: .all,
                                                  databasePath: fixture.path)

        #expect(output.photos.first?.id == "correct")
    }

    @Test func unknownIdentifierCannotBeSatisfiedByAnIncidentalWord() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "scene", caption: "An ERROR in an editor")

        let output = try PhotoSearchEngine.search(query: "ZXQ_UNSEEN_942761_ERROR", section: .all,
                                                  databasePath: fixture.path)

        #expect(output.photos.isEmpty)
        #expect(output.noticeTitle == "No sufficiently relevant matches")
    }

    @Test func categoryFilterAppliesBeforeRankingAndLimit() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "scene", caption: "headphones", assetType: "photo")
        try addPhoto(fixture.path, id: "chat", caption: "headphones discussion",
                     assetType: "chat_screenshot")

        let output = try PhotoSearchEngine.search(query: "headphones", section: .chatScreenshot,
                                                  limit: 1, databasePath: fixture.path)

        #expect(output.photos.map(\.id) == ["chat"])
        #expect(output.photos.first?.annotation != nil)
    }

    @Test func unrelatedQueryReturnsNothingAndSaysSo() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "scene", caption: "一张普通的照片，骑车的男子")

        let output = try PhotoSearchEngine.search(query: "月球表面弹钢琴的章鱼照片", section: .all,
                                                  databasePath: fixture.path)

        #expect(output.photos.isEmpty)
        #expect(output.noticeTitle == "No sufficiently relevant matches")
        #expect(output.notice?.contains("Visual search is unavailable") == true)
    }

    @Test func rankingPrefersTheNewestCaptureOnTiedScores() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "older", caption: "桥下骑行",
                     capturedAt: "2020-01-01T00:00:00Z")
        try addPhoto(fixture.path, id: "newer", caption: "桥下骑行",
                     capturedAt: "2026-01-01T00:00:00Z")

        let output = try PhotoSearchEngine.search(query: "桥下骑行", section: .all,
                                                  databasePath: fixture.path)

        #expect(output.photos.map(\.id) == ["newer", "older"])
        #expect(output.stats.indexed == 2)
    }

    @Test func coverageIgnoresSentencePadding() {
        #expect(PhotoSearchEngine.strippedFillers("帮我找那张照片") == "")
        #expect(PhotoSearchEngine.strippedFillers("桥下骑车") == "桥下骑车")
        #expect(PhotoSearchEngine.textCoverage(query: "帮我找那张桥下骑车的照片", text: "桥下骑车") == 1.0)
    }

    @Test func queryTermsKeepWholeChunksAndChineseNgrams() {
        let terms = PhotoSearchEngine.fallbackTerms("桥下骑车")
        #expect(terms.first == "桥下骑车")
        #expect(terms.contains("桥下"))
        #expect(terms.contains("骑车"))
        #expect(Set(terms).count == terms.count)
    }
    private struct RankingFixture: Decodable {
        struct Asset: Decodable {
            let id: String
            let caption: String
            var type: String?
            var capturedAt: String?
            var similarity: Float?
        }
        struct Case: Decodable {
            let id: String
            let query: String
            var hybrid: Bool?
            var section: PhotoSection?
            let assets: [Asset]
            let expected: [String]
        }
        let cases: [Case]
    }

    @Test func sharedRankingCasesMatchTheBackendContract() throws {
        let url = try #require(Bundle.module.url(forResource: "search-ranking", withExtension: "json",
                                                 subdirectory: "Fixtures"))
        let cases = try JSONDecoder().decode(RankingFixture.self, from: Data(contentsOf: url)).cases
        for sample in cases {
            let fixture = try makeFixture()
            defer { cleanUp(fixture) }
            for asset in sample.assets {
                try addPhoto(fixture.path, id: asset.id, caption: asset.caption, assetType: asset.type ?? "photo",
                             capturedAt: asset.capturedAt ?? "2025-01-01T00:00:00Z")
                if let similarity = asset.similarity {
                    var vector = [Float](repeating: 0, count: 2048)
                    vector[0] = similarity
                    vector[1] = sqrt(1 - similarity * similarity)
                    let video = asset.type == "video"
                    try addEmbedding(fixture.path, id: asset.id, vector: vector, video: video)
                }
            }
            let output = try PhotoSearchEngine.search(query: sample.query, section: sample.section ?? .all,
                                                      databasePath: fixture.path,
                                                      queryVector: sample.hybrid == true ? axisVector(0) : nil)
            #expect(output.photos.map(\.id) == sample.expected, "Ranking case: \(sample.id)")
        }
    }

    @Test func yearFiltersUseLocalCalendarBoundaries() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = try #require(PhotoWorkerStatus.parseTimestamp("2026-10-08T00:00:00Z"))
        let lastYear = try #require(PhotoTimeFilter.lastYear.interval(now: now, calendar: calendar))
        #expect(lastYear.start == PhotoWorkerStatus.parseTimestamp("2024-12-31T16:00:00Z"))
        #expect(lastYear.end == PhotoWorkerStatus.parseTimestamp("2025-12-31T16:00:00Z"))
        #expect(PhotoTimeFilter.all.interval(now: now, calendar: calendar) == nil)
    }

    @Test func dateFilteringPrecedesRankingAndPagination() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "older", caption: "headphones", capturedAt: "2024-12-31T23:00:00Z")
        try addPhoto(fixture.path, id: "selected", caption: "headphones", capturedAt: "2025-03-01T00:00:00Z")
        try addPhoto(fixture.path, id: "newer", caption: "headphones", capturedAt: "2026-01-01T00:00:00Z")
        let interval = DateInterval(start: try #require(PhotoWorkerStatus.parseTimestamp("2025-01-01T00:00:00Z")),
                                    end: try #require(PhotoWorkerStatus.parseTimestamp("2026-01-01T00:00:00Z")))
        let result = try PhotoSearchEngine.search(query: "headphones", section: .all, limit: 1,
                                                  databasePath: fixture.path, interval: interval)
        #expect(result.photos.map(\.id) == ["selected"])
        let browse = try PhotoSearchDatabase.fetch(section: .all, databasePath: fixture.path, limit: 1, interval: interval)
        #expect(browse.photos.map(\.id) == ["selected"])
        #expect(browse.matchedCount == 1)
    }

    @Test func customDatesIncludeBothEntireDaysInSearchAndBrowse() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let start = try #require(PhotoWorkerStatus.parseTimestamp("2025-10-07T12:00:00Z"))
        let end = try #require(PhotoWorkerStatus.parseTimestamp("2025-10-08T12:00:00Z"))
        let interval = try #require(PhotoTimeFilter.custom(start: start, end: end).interval(calendar: calendar))
        #expect(interval == PhotoTimeFilter.custom(start: end, end: start).interval(calendar: calendar))
        for (id, date) in [("first", "2025-10-07T00:00:00Z"), ("last", "2025-10-08T23:59:59Z"),
                           ("before", "2025-10-06T23:59:59Z"), ("after", "2025-10-09T00:00:00Z")] {
            try addPhoto(fixture.path, id: id, caption: "calendar", capturedAt: date)
        }
        let result = try PhotoSearchEngine.search(query: "calendar", section: .all, databasePath: fixture.path, interval: interval)
        let browse = try PhotoSearchDatabase.fetch(section: .all, databasePath: fixture.path, interval: interval)
        #expect(Set(result.photos.map(\.id)) == ["first", "last"])
        #expect(Set(browse.photos.map(\.id)) == ["first", "last"])
        #expect(browse.matchedCount == 2)
    }

    @Test func customSingleDayRespectsDaylightSavingChanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        for (stamp, hours) in [("2025-03-09T16:00:00Z", 23.0), ("2025-11-02T17:00:00Z", 25.0)] {
            let day = try #require(PhotoWorkerStatus.parseTimestamp(stamp))
            let interval = try #require(PhotoTimeFilter.custom(start: day, end: day).interval(calendar: calendar))
            #expect(interval.duration == hours * 3600)
            #expect(calendar.component(.hour, from: interval.start) == 0)
            #expect(calendar.component(.hour, from: interval.end) == 0)
        }
    }

    @Test func invalidVectorsDoNotBlockCompatibleCandidates() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "invalid", caption: "desk")
        try addPhoto(fixture.path, id: "valid", caption: "高架水泥柱旁的骑行者")
        try addEmbedding(fixture.path, id: "invalid", vector: [Float](repeating: .nan, count: 2048))
        try addEmbedding(fixture.path, id: "valid", vector: axisVector(0))
        let result = try PhotoSearchEngine.search(query: "桥下休息", section: .all,
                                                  databasePath: fixture.path, queryVector: axisVector(0))
        #expect(result.photos.map(\.id) == ["valid"])
    }

    @Test func pagesAreStableAndReportTheFullFilteredCount() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        for id in ["a", "b", "c", "d", "e"] { try addPhoto(fixture.path, id: id, caption: "headphones") }
        let first = try PhotoSearchDatabase.fetch(section: .all, databasePath: fixture.path, limit: 3)
        let second = try PhotoSearchDatabase.fetch(section: .all, databasePath: fixture.path, limit: 3, offset: 3)
        #expect(first.matchedCount == 5)
        #expect(first.photos.map(\.id) + second.photos.map(\.id) == ["e", "d", "c", "b", "a"])
    }

    @Test func aWriterCommitInvalidatesCachedTextAndVectors() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "old", caption: "desk")
        try addEmbedding(fixture.path, id: "old", vector: axisVector(1))
        let first = try PhotoSearchEngine.search(query: "headphones", section: .all,
                                                databasePath: fixture.path, queryVector: axisVector(0))
        #expect(first.photos.isEmpty)
        try addPhoto(fixture.path, id: "new", caption: "headphones")
        try addEmbedding(fixture.path, id: "new", vector: axisVector(0))
        let second = try PhotoSearchEngine.search(query: "headphones", section: .all,
                                                 databasePath: fixture.path, queryVector: axisVector(0))
        #expect(second.photos.map(\.id) == ["new"])
        #expect(second.indexRevision != first.indexRevision)
        #expect(second.photos[0].matchEvidence?.textMatched == true)
        #expect(second.photos[0].matchEvidence?.visualMatched == true)
    }

    @MainActor @Test func editingADraftDoesNotChangeTheSubmittedSearch() async throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "headphones", caption: "headphones", assetType: "photo")
        try addPhoto(fixture.path, id: "desk", caption: "desk", assetType: "photo")
        let store = PhotoSearchStore(databasePath: fixture.path)
        store.query = "headphones"
        store.submit()
        try await waitForSearch(store)
        store.query = "desk"
        store.section = .photo
        store.reload()
        try await waitForSearch(store)
        #expect(store.submittedQuery == "headphones")
        #expect(store.photos.map(\.id) == ["headphones"])
        store.submit()
        try await waitForSearch(store)
        #expect(store.photos.map(\.id) == ["desk"])
    }

    @MainActor @Test func loadingMorePreservesSelectionAndRefreshKeepsLoadedPages() async throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        for index in 0..<205 { try addPhoto(fixture.path, id: "id-\(index)", caption: "headphones") }
        let store = PhotoSearchStore(databasePath: fixture.path)
        store.reload()
        try await waitForSearch(store)
        #expect(store.photos.count == 200)
        #expect(store.resultCount == 205)
        let selected = store.selectedID
        await store.loadMore()
        #expect(store.photos.count == 205)
        #expect(store.selectedID == selected)
        #expect(!store.hasMore)
        try addPhoto(fixture.path, id: "new", caption: "headphones", capturedAt: "2026-10-08T00:00:00Z")
        await store.refreshIfChanged()
        // Background refresh does not show a blocking loading state.
        for _ in 0..<200 where store.photos.first?.id != "new" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.photos.first?.id == "new")
        #expect(store.photos.count == 205)
        #expect(store.resultCount == 206)
        #expect(store.selectedID == selected)
    }

    @MainActor private func waitForSearch(_ store: PhotoSearchStore) async throws {
        for _ in 0..<300 {
            if !store.isLoading { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Search did not finish")
    }

    @Test func ftsCandidateQueryRules() {
        #expect(
            PhotoSearchEngine.ftsCandidateQuery(
                queryLower: "opencode econnrefused",
                terms: ["opencode econnrefused", "opencode", "econnrefused"],
                identifiers: []
            ) == "\"opencode econnrefused\" OR \"opencode\" OR \"econnrefused\""
        )
        #expect(
            PhotoSearchEngine.ftsCandidateQuery(
                queryLower: "foo_bar 密码",
                terms: ["foo_bar 密码", "foo_bar", "密码"],
                identifiers: ["foo_bar"]
            ) == "\"foo_bar\""
        )
        #expect(
            PhotoSearchEngine.ftsCandidateQuery(
                queryLower: "密码",
                terms: ["密码"],
                identifiers: []
            ) == nil
        )
        #expect(
            PhotoSearchEngine.ftsCandidateQuery(
                queryLower: "a\"b",
                terms: ["a\"b"],
                identifiers: []
            ) == "\"a\"\"b\""
        )
    }

    @Test func ftsMatchesFullScanForLexicalAndHybrid() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }

        let queue = try DatabaseQueue(path: fixture.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE search_fts USING fts5(
                    asset_id UNINDEXED,
                    search_text,
                    tokenize='trigram'
                );
                """)
        }
        try queue.close()

        func addWithFTS(id: String, caption: String, assetType: String = "photo", capturedAt: String? = nil) throws {
            try addPhoto(fixture.path, id: id, caption: caption, assetType: assetType, capturedAt: capturedAt)
            let q = try DatabaseQueue(path: fixture.path)
            try q.write { db in
                try db.execute(
                    sql: "INSERT INTO search_fts(asset_id, search_text) VALUES (?, ?)",
                    arguments: [id, caption.lowercased()]
                )
            }
            try q.close()
        }

        try addWithFTS(id: "alpha", caption: "OpenCode ECONNREFUSED terminal error", assetType: "chat_screenshot", capturedAt: "2026-01-02T00:00:00Z")
        try addEmbedding(fixture.path, id: "alpha", vector: axisVector(1))
        try addWithFTS(id: "beta", caption: "ZXQ_9942_ERR port-tools panel", assetType: "photo", capturedAt: "2026-01-03T00:00:00Z")
        try addEmbedding(fixture.path, id: "beta", vector: axisVector(0))
        try addWithFTS(id: "gamma", caption: "高架水泥柱旁边的骑行照片", assetType: "photo", capturedAt: "2026-01-04T00:00:00Z")
        try addEmbedding(fixture.path, id: "gamma", vector: axisVector(0))

        // Unannotated visual-only asset (present in assets + embeddings, absent from search_docs & search_fts)
        let qUnann = try DatabaseQueue(path: fixture.path)
        try qUnann.write { db in
            try db.execute(
                sql: """
                    INSERT INTO assets(
                        id, source_kind, source_identifier, file_path, thumbnail_path, sha256,
                        filename, captured_at, width, height, metadata_json, imported_at, is_available
                    ) VALUES ('unannotated-visual', 'file', 'unannotated-visual', '/unused-uv.jpg', '/unused-uv.jpg', 'uv',
                                'uv.jpg', '2026-01-05T00:00:00Z', 100, 100, '{}', '2026-01-05T00:00:00Z', 1)
                    """
            )
        }
        try qUnann.close()
        try addEmbedding(fixture.path, id: "unannotated-visual", vector: axisVector(0))

        // Create a twin database WITHOUT search_fts to force full scan as ground truth.
        let noFTSFixture = try makeFixture()
        defer { cleanUp(noFTSFixture) }
        try addPhoto(noFTSFixture.path, id: "alpha", caption: "OpenCode ECONNREFUSED terminal error", assetType: "chat_screenshot", capturedAt: "2026-01-02T00:00:00Z")
        try addEmbedding(noFTSFixture.path, id: "alpha", vector: axisVector(1))
        try addPhoto(noFTSFixture.path, id: "beta", caption: "ZXQ_9942_ERR port-tools panel", assetType: "photo", capturedAt: "2026-01-03T00:00:00Z")
        try addEmbedding(noFTSFixture.path, id: "beta", vector: axisVector(0))
        try addPhoto(noFTSFixture.path, id: "gamma", caption: "高架水泥柱旁边的骑行照片", assetType: "photo", capturedAt: "2026-01-04T00:00:00Z")
        try addEmbedding(noFTSFixture.path, id: "gamma", vector: axisVector(0))
        let qUnann2 = try DatabaseQueue(path: noFTSFixture.path)
        try qUnann2.write { db in
            try db.execute(
                sql: """
                    INSERT INTO assets(
                        id, source_kind, source_identifier, file_path, thumbnail_path, sha256,
                        filename, captured_at, width, height, metadata_json, imported_at, is_available
                    ) VALUES ('unannotated-visual', 'file', 'unannotated-visual', '/unused-uv.jpg', '/unused-uv.jpg', 'uv',
                                'uv.jpg', '2026-01-05T00:00:00Z', 100, 100, '{}', '2026-01-05T00:00:00Z', 1)
                    """
            )
        }
        try qUnann2.close()
        try addEmbedding(noFTSFixture.path, id: "unannotated-visual", vector: axisVector(0))

        let cases: [(String, PhotoSection)] = [
            ("OpenCode ECONNREFUSED", .all),
            ("port-tools", .photo),
            ("ZXQ_9942_ERR", .all),
            ("高架水泥柱", .all),
        ]
        for (query, section) in cases {
            for vector in [nil, axisVector(0)] as [[Float]?] {
                PhotoSearchEngine.clearCache()
                let coldFTS = try PhotoSearchEngine.search(
                    query: query, section: section, databasePath: fixture.path, queryVector: vector
                )
                let warmFTS = try PhotoSearchEngine.search(
                    query: query, section: section, databasePath: fixture.path, queryVector: vector
                )
                PhotoSearchEngine.clearCache()
                let groundTruth = try PhotoSearchEngine.search(
                    query: query, section: section, databasePath: noFTSFixture.path, queryVector: vector
                )
                for result in [coldFTS, warmFTS] {
                    #expect(result.photos.map(\.id) == groundTruth.photos.map(\.id))
                    #expect(result.matchedCount == groundTruth.matchedCount)
                    #expect(result.stats.total == groundTruth.stats.total)
                    #expect(result.stats.indexed == groundTruth.stats.indexed)
                    #expect(result.stats.failed == groundTruth.stats.failed)
                    #expect(result.photos.map(\.matchEvidence) == groundTruth.photos.map(\.matchEvidence))
                }
            }
        }
    }

    @Test func ahoCorasickMatchesOverlappingChineseNgramsAndIdentifiers() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        for index in 0..<24 {
            try addPhoto(fixture.path, id: "filler-\(index)", caption: "Unrelated Studio Note \(index)",
                         capturedAt: "2026-01-01T00:00:00Z")
        }
        try addPhoto(fixture.path, id: "partial", caption: "MIXED CASE 水泥柱旁 OpenCode err404_test",
                     capturedAt: "2026-01-02T00:00:00Z")
        try addPhoto(fixture.path, id: "exact", caption: "高架水泥柱旁边的骑行者",
                     capturedAt: "2026-01-03T00:00:00Z")

        PhotoSearchEngine.clearCache()
        let chineseOut = try PhotoSearchEngine.search(
            query: "高架水泥", section: .all, databasePath: fixture.path
        )
        #expect(chineseOut.photos.map(\.id) == ["exact", "partial"])

        let identOut = try PhotoSearchEngine.search(
            query: "err404_test opencode", section: .all, databasePath: fixture.path
        )
        #expect(identOut.photos.map(\.id) == ["partial"])
    }

    @Test func unpopulatedFTSTableFallsBackToFullScan() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "legacy-1", caption: "Espresso machine on wooden counter",
                     capturedAt: "2026-01-02T00:00:00Z")
        // Simulate an unmigrated DB where search_fts exists but was not backfilled yet.
        let queue = try DatabaseQueue(path: fixture.path)
        try queue.write { db in
            try db.execute(sql: "CREATE VIRTUAL TABLE search_fts USING fts5(asset_id UNINDEXED, search_text, tokenize='trigram')")
        }
        try queue.close()

        PhotoSearchEngine.clearCache()
        let out = try PhotoSearchEngine.search(
            query: "espresso", section: .all, databasePath: fixture.path
        )
        #expect(out.photos.map(\.id) == ["legacy-1"])
    }

    @Test func multicoreLexicalScanPreservesOrderCoverageAndAnnotations() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }

        // Insert > 512 documents in one transaction to exercise the concurrent chunked scan.
        let queue = try DatabaseQueue(path: fixture.path)
        try queue.write { db in
            for i in 0..<540 {
                let id = String(format: "bulk-%04d", i)
                let caption = "Unrelated studio archive entry \(i)"
                try db.execute(
                    sql: """
                        INSERT INTO assets(
                            id, source_kind, source_identifier, file_path, thumbnail_path, sha256,
                            filename, captured_at, width, height, metadata_json, imported_at, is_available
                        ) VALUES (?, 'file', ?, ?, ?, ?, ?, ?, 100, 100, '{}', ?, 1)
                        """,
                    arguments: [id, id, "/unused-\(id).jpg", "/unused-\(id).jpg", id,
                                "\(id).jpg", "2025-01-01T00:00:00Z", "2026-01-01T00:00:00Z"]
                )
                try db.execute(
                    sql: "INSERT INTO search_docs(asset_id, asset_type, short_caption, search_text, updated_at) VALUES (?, 'photo', ?, ?, ?)",
                    arguments: [id, caption, caption.lowercased(), "2026-01-01T00:00:00Z"]
                )
            }
        }
        try queue.close()

        try addPhoto(fixture.path, id: "hit-old", caption: "密码输入框", capturedAt: "2024-01-01T00:00:00Z")
        try addPhoto(fixture.path, id: "hit-new", caption: "密码输入框", capturedAt: "2026-02-01T00:00:00Z")
        try addPhoto(fixture.path, id: "hit-cjk-full", caption: "高架水泥柱，夜间骑行！", capturedAt: "2026-03-01T00:00:00Z")
        try addPhoto(fixture.path, id: "hit-cjk-part", caption: "水泥柱旁的灯光", capturedAt: "2026-04-01T00:00:00Z")
        try addPhoto(fixture.path, id: "hit-ident", caption: "OpenCode err503_retry panel", capturedAt: "2026-05-01T00:00:00Z")
        let longQuery = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november"
        try addPhoto(fixture.path, id: "hit-long", caption: longQuery, capturedAt: "2026-06-01T00:00:00Z")

        PhotoSearchEngine.clearCache()
        // 1-pattern memmem path over >= 512 docs
        let shortCJK = try PhotoSearchEngine.search(query: "密码", section: .all, databasePath: fixture.path)
        #expect(shortCJK.photos.map(\.id) == ["hit-new", "hit-old"])
        #expect(shortCJK.photos.first?.annotation?.shortCaption == "密码输入框")
        #expect(shortCJK.photos.first?.model == "test-model")

        // > 4 pattern Aho-Corasick + zero-rescan filler coverage over >= 512 docs
        let fillerCJK = try PhotoSearchEngine.search(query: "帮我找那张高架水泥柱的照片", section: .all, databasePath: fixture.path)
        #expect(fillerCJK.photos.map(\.id) == ["hit-cjk-full", "hit-cjk-part"])

        // <= 4 pattern memmem + identifier gate over >= 512 docs
        let ident = try PhotoSearchEngine.search(query: "err503_retry opencode", section: .all, databasePath: fixture.path)
        #expect(ident.photos.map(\.id) == ["hit-ident"])

        // > 64 scalar query exercising largeTerms coverage fallback
        let longOut = try PhotoSearchEngine.search(query: longQuery, section: .all, databasePath: fixture.path)
        #expect(longOut.photos.map(\.id) == ["hit-long"])
    }

    @Test func visualRefinementHonorsDoubleThresholdBoundariesAndEdgeVectors() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }

        func unitVector(similarity: Double) -> [Float] {
            var v = [Float](repeating: 0, count: 2048)
            v[0] = Float(similarity)
            v[1] = Float((1.0 - similarity * similarity).squareRoot())
            return v
        }

        // Just below and just above 0.45 within the 1e-4 Float32 refinement margin
        try addPhoto(fixture.path, id: "just-below", caption: "unrelated desk")
        try addEmbedding(fixture.path, id: "just-below", vector: unitVector(similarity: 0.44995))
        try addPhoto(fixture.path, id: "just-above", caption: "unrelated chair")
        try addEmbedding(fixture.path, id: "just-above", vector: unitVector(similarity: 0.45005))

        // Unnormalized vector scaled by 5.0 (should normalize to similarity 1.0)
        try addPhoto(fixture.path, id: "unnormalized", caption: "unrelated lamp")
        var scaled = [Float](repeating: 0, count: 2048)
        scaled[0] = 5.0
        try addEmbedding(fixture.path, id: "unnormalized", vector: scaled)

        // Partial-NaN vector (only 1 NaN out of 2048 floats) and zero vector must be skipped
        try addPhoto(fixture.path, id: "one-nan", caption: "unrelated mug")
        var oneNaN = axisVector(0)
        oneNaN[1024] = .nan
        try addEmbedding(fixture.path, id: "one-nan", vector: oneNaN)
        try addPhoto(fixture.path, id: "zero-vec", caption: "unrelated pen")
        try addEmbedding(fixture.path, id: "zero-vec", vector: [Float](repeating: 0, count: 2048))

        // Video boundary around 0.55
        try addPhoto(fixture.path, id: "vid-below", caption: "unrelated clip", assetType: "video")
        try addEmbedding(fixture.path, id: "vid-below", vector: unitVector(similarity: 0.54995), video: true)
        try addPhoto(fixture.path, id: "vid-above", caption: "unrelated clip 2", assetType: "video")
        try addEmbedding(fixture.path, id: "vid-above", vector: unitVector(similarity: 0.55005), video: true)

        PhotoSearchEngine.clearCache()
        let out = try PhotoSearchEngine.search(
            query: "桥下休息", section: .all, databasePath: fixture.path, queryVector: axisVector(0)
        )
        #expect(out.visualSearchRan == true)
        #expect(out.photos.map(\.id) == ["unnormalized", "vid-above", "just-above"])

        // Filtered video search exercises vDSP_dotpr slice scoring + refinement
        let vidOnly = try PhotoSearchEngine.search(
            query: "桥下休息", section: .video, databasePath: fixture.path, queryVector: axisVector(0)
        )
        #expect(vidOnly.visualSearchRan == true)
        #expect(vidOnly.photos.map(\.id) == ["vid-above"])

        // Wrong-dimension query vector keeps visualSearchRan true and returns no visual matches
        let wrongDim = try PhotoSearchEngine.search(
            query: "桥下休息", section: .all, databasePath: fixture.path, queryVector: [1, 0, 0]
        )
        #expect(wrongDim.visualSearchRan == true)
        #expect(wrongDim.photos.isEmpty)
    }

    @Test func arenaLowercasingMatchesMixedASCIIFullwidthAndAccentedUnicode() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }

        let queue = try DatabaseQueue(path: fixture.path)
        try queue.write { db in
            let rows: [(String, String)] = [
                ("ascii-upper", "OpenCode ECONNREFUSED Panel"),
                ("cjk-fullwidth-punct", "高架水泥柱，夜间骑行！"),
                ("fullwidth-latin", "ＡＢＣＤ 测试"),
                ("accented", "CAFÉ NAÏVE Menu"),
            ]
            for (id, rawText) in rows {
                try db.execute(
                    sql: """
                        INSERT INTO assets(
                            id, source_kind, source_identifier, file_path, thumbnail_path, sha256,
                            filename, captured_at, width, height, metadata_json, imported_at, is_available
                        ) VALUES (?, 'file', ?, ?, ?, ?, ?, '2026-01-01T00:00:00Z', 100, 100, '{}', '2026-01-01T00:00:00Z', 1)
                        """,
                    arguments: [id, id, "/unused-\(id).jpg", "/unused-\(id).jpg", id, "\(id).jpg"]
                )
                try db.execute(
                    sql: "INSERT INTO search_docs(asset_id, asset_type, short_caption, search_text, updated_at) VALUES (?, 'photo', ?, ?, '2026-01-01T00:00:00Z')",
                    arguments: [id, rawText, rawText]
                )
            }
        }
        try queue.close()

        PhotoSearchEngine.clearCache()
        #expect(try PhotoSearchEngine.search(query: "econnrefused", section: .all, databasePath: fixture.path).photos.map(\.id) == ["ascii-upper"])
        #expect(try PhotoSearchEngine.search(query: "高架水泥柱", section: .all, databasePath: fixture.path).photos.map(\.id) == ["cjk-fullwidth-punct"])
        #expect(try PhotoSearchEngine.search(query: "ａｂｃｄ", section: .all, databasePath: fixture.path).photos.map(\.id) == ["fullwidth-latin"])
        #expect(try PhotoSearchEngine.search(query: "café", section: .all, databasePath: fixture.path).photos.map(\.id) == ["accented"])
    }

    @Test func fastTimestampParserMatchesISO8601DateFormatter() throws {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()

        let validSamples = [
            "2026-01-01T00:00:00Z",
            "2025-11-18T14:23:45+08:00",
            "2024-02-29T23:59:59-05:30",
            "2026-03-04T09:12:33.123Z",
            "2026-03-04T09:12:33.5+08:00",
        ]
        for sample in validSamples {
            let expected = withFrac.date(from: sample) ?? plain.date(from: sample)
            let actual = PhotoWorkerStatus.parseTimestamp(sample)
            let exp = try #require(expected)
            let act = try #require(actual)
            #expect(abs(act.timeIntervalSince1970 - exp.timeIntervalSince1970) < 1e-6)
        }
        // Microsecond precision is preserved accurately (within 1 ms of ISO8601DateFormatter's ms truncation).
        let micro = try #require(PhotoWorkerStatus.parseTimestamp("2026-03-04T09:12:33.123456Z"))
        let microBase = try #require(withFrac.date(from: "2026-03-04T09:12:33.123Z"))
        #expect(abs(micro.timeIntervalSince1970 - (microBase.timeIntervalSince1970 + 0.000456)) < 1e-6)
        #expect(PhotoWorkerStatus.parseTimestamp("2025-02-29T12:00:00Z") == plain.date(from: "2025-02-29T12:00:00Z"))
        #expect(PhotoWorkerStatus.parseTimestamp("not-a-timestamp") == nil)
    }

    @Test func photoAnnotationExplicitCodingKeysAndHydratedCacheInvalidation() throws {
        let json = """
        {
          "asset_type": "photo",
          "short_caption": "Coffee receipt",
          "detailed_description": "Printed paper receipt on wooden desk",
          "entities": ["latte", "cafe"],
          "actions": ["ordering"],
          "scene": "coffee shop",
          "topics": ["food"],
          "time_clues": ["morning"],
          "location_clues": ["Shanghai"],
          "observed_facts": ["price 32 RMB"],
          "inferences": ["breakfast"],
          "uncertainties": ["exact branch"],
          "search_terms": ["receipt", "coffee"]
        }
        """
        let decoded = try #require(PhotoAnnotation.decode(json))
        #expect(decoded.assetType == "photo")
        #expect(decoded.shortCaption == "Coffee receipt")
        #expect(decoded.detailedDescription == "Printed paper receipt on wooden desk")
        #expect(decoded.entities == ["latte", "cafe"])
        #expect(decoded.actions == ["ordering"])
        #expect(decoded.scene == "coffee shop")
        #expect(decoded.topics == ["food"])
        #expect(decoded.timeClues == ["morning"])
        #expect(decoded.locationClues == ["Shanghai"])
        #expect(decoded.observedFacts == ["price 32 RMB"])
        #expect(decoded.inferences == ["breakfast"])
        #expect(decoded.uncertainties == ["exact branch"])
        #expect(decoded.searchTerms == ["receipt", "coffee"])

        // Verify hydrated cache on Snapshot invalidates when underlying annotation changes
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "p1", caption: "猫咪窗台")
        PhotoSearchEngine.clearCache()
        let first = try PhotoSearchEngine.search(query: "猫咪", section: .all, databasePath: fixture.path)
        #expect(first.photos.first?.shortCaption == "猫咪窗台")

        let writer = try DatabaseQueue(path: fixture.path)
        try writer.write { db in
            try db.execute(
                sql: "UPDATE search_docs SET short_caption = '猫咪新标题' WHERE asset_id = 'p1'"
            )
        }
        try writer.close()

        let second = try PhotoSearchEngine.search(query: "猫咪", section: .all, databasePath: fixture.path)
        #expect(second.photos.first?.shortCaption == "猫咪新标题")
    }

    @Test func locationDisplayNameParsesFromMetadataAndHydratesInSearchAndBrowse() throws {
        #expect(IndexedPhoto.locationDisplayName(from: "{}") == nil)
        #expect(IndexedPhoto.locationDisplayName(from: #"{"location":{"display_name":"上海市 · 静安区 · 静安府"}}"#) == "上海市 · 静安区 · 静安府")
        #expect(IndexedPhoto.locationDisplayName(from: #"{"location":{"city":"京都市","district":"东山区"}}"#) == "京都市 · 东山区")

        let fixture = try makeFixture()
        defer { cleanUp(fixture) }
        try addPhoto(fixture.path, id: "loc-1", caption: "手冲咖啡")
        let queue = try DatabaseQueue(path: fixture.path)
        try queue.write { db in
            let meta = #"{"latitude":31.2304,"longitude":121.4737,"location":{"display_name":"上海市 · 静安区 · 静安府","city":"上海市"}}"#
            try db.execute(
                sql: "UPDATE assets SET metadata_json = ? WHERE id = 'loc-1'",
                arguments: [meta]
            )
            try db.execute(
                sql: "UPDATE search_docs SET search_text = search_text || '\n上海市\n静安区\n静安府\n上海\nshanghai' WHERE asset_id = 'loc-1'"
            )
        }
        try queue.close()

        PhotoSearchEngine.clearCache()
        let searched = try PhotoSearchEngine.search(query: "上海 咖啡", section: .all, databasePath: fixture.path)
        #expect(searched.photos.map(\.id) == ["loc-1"])
        #expect(searched.photos.first?.locationDisplayName == "上海市 · 静安区 · 静安府")

        let browsed = try PhotoSearchDatabase.fetch(section: .all, databasePath: fixture.path)
        #expect(browsed.photos.first(where: { $0.id == "loc-1" })?.locationDisplayName == "上海市 · 静安区 · 静安府")
    }

    private func addDocEmbedding(_ path: String, id: String, vector: [Float]) throws {
        let queue = try DatabaseQueue(path: path)
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO embeddings(
                        asset_id, namespace, model, model_revision, prompt_version,
                        input_sha256, dimensions, vector, created_at, is_active
                    ) VALUES (?, 'doc-retrieval-v1', 'Qwen/Qwen3-VL-Embedding-2B',
                              '9f2f7e710d6d81056aa5c0a4f04764fec6bb7bda',
                              'official-wrapper-393e2978:doc-summary-v1', ?, 2048, ?, ?, 1)
                    """,
                arguments: [id, id, vector.withUnsafeBufferPointer { Data(buffer: $0) },
                            "2026-01-01T00:00:00Z"]
            )
        }
        try queue.close()
    }

    @Test func docRetrievalEmbeddingsHonorThresholdsCorroborationAndThreeWayRRF() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }

        func unitVector(similarity: Double) -> [Float] {
            var v = [Float](repeating: 0, count: 2048)
            v[0] = Float(similarity)
            v[1] = Float((1.0 - similarity * similarity).squareRoot())
            return v
        }

        // Uncorroborated doc-retrieval-v1 gate is 0.60 (strong status >= 0.65).
        try addPhoto(fixture.path, id: "doc-below", caption: "厨房台灯")
        try addDocEmbedding(fixture.path, id: "doc-below", vector: unitVector(similarity: 0.5999))
        try addPhoto(fixture.path, id: "doc-possible", caption: "便利店货架")
        try addDocEmbedding(fixture.path, id: "doc-possible", vector: unitVector(similarity: 0.62))
        try addPhoto(fixture.path, id: "doc-strong", caption: "新疆夜间买矿泉水")
        try addDocEmbedding(fixture.path, id: "doc-strong", vector: unitVector(similarity: 0.68))

        // Corroborated doc-retrieval-v1 gate is 0.56 when text_coverage >= 0.25.
        try addPhoto(fixture.path, id: "doc-corr-below", caption: "新疆 晚上 路口")
        try addDocEmbedding(fixture.path, id: "doc-corr-below", vector: unitVector(similarity: 0.5599))
        try addPhoto(fixture.path, id: "doc-corr-above", caption: "新疆 晚上 商店")
        try addDocEmbedding(fixture.path, id: "doc-corr-above", vector: unitVector(similarity: 0.565))

        // Asset with both image-retrieval-v1 and doc-retrieval-v1 must not duplicate
        // and ranks first via 3-way RRF agreement.
        try addPhoto(fixture.path, id: "dual-hit", caption: "新疆 晚上 便利店")
        try addEmbedding(fixture.path, id: "dual-hit", vector: axisVector(0))
        try addDocEmbedding(fixture.path, id: "dual-hit", vector: unitVector(similarity: 0.66))

        PhotoSearchEngine.clearCache()
        let query = "在新疆将一矿里面晚上卖水对着水拍照的一张照片"
        let out = try PhotoSearchEngine.search(
            query: query, section: .all, databasePath: fixture.path, queryVector: axisVector(0)
        )
        let ids = out.photos.map(\.id)
        #expect(ids.count == Set(ids).count)
        #expect(Set(ids) == Set(["dual-hit", "doc-strong", "doc-possible", "doc-corr-above"]))
        #expect(ids.first == "dual-hit")
        #expect(out.noticeTitle == "Matches")
        #expect(out.photos.first(where: { $0.id == "doc-strong" })?.matchEvidence?.visualMatched == true)

        // Unknown identifier must still reject doc-retrieval-v1 even at similarity 1.0.
        let ident = try PhotoSearchEngine.search(
            query: "ZXQ_UNSEEN_942761_ERROR", section: .all, databasePath: fixture.path, queryVector: axisVector(0)
        )
        #expect(ident.photos.isEmpty)
    }

    @Test func conversationalFillersAndQueryTermsImproveLongQueries() throws {
        #expect(PhotoSearchEngine.queryTerms("照片") == ["照片"])
        #expect(PhotoSearchEngine.queryTerms("拍照") == ["拍照"])
        let runTerms = PhotoSearchEngine.queryTerms("在上海跑了五公里的 Apple Watch 记录")
        #expect(runTerms.contains("五公里"))
        #expect(runTerms.contains("上海"))
        #expect(!runTerms.contains("在上海"))

        let cov = PhotoSearchEngine.textCoverage(
            query: "在新疆晚上对着矿泉水拍照的一张照片",
            text: "新疆维吾尔自治区 晚上 手持两瓶红盖矿泉水"
        )
        #expect(cov == 1.0)

        // Bound compounds containing '在' are preserved and exact matches always get 1.0 coverage.
        #expect(PhotoSearchEngine.queryTerms("现在") == ["现在"])
        #expect(PhotoSearchEngine.queryTerms("在线") == ["在线"])
        #expect(PhotoSearchEngine.queryTerms("在线支付").contains("在线"))
        #expect(PhotoSearchEngine.textCoverage(query: "现在", text: "现在时间") == 1.0)
        #expect(PhotoSearchEngine.textCoverage(query: "了解", text: "了解更多") == 1.0)
        #expect(PhotoSearchEngine.textCoverage(query: "目的", text: "旅行目的地") == 1.0)

        // Standalone 1-char CJK content tokens survive filler stripping while function chars do not.
        #expect(PhotoSearchEngine.queryTerms("对着猫拍照") == ["猫"])
        #expect(PhotoSearchEngine.queryTerms("我的猫").contains("猫"))
        #expect(!PhotoSearchEngine.queryTerms("我的猫").contains("我"))
        #expect(PhotoSearchEngine.textCoverage(query: "对着猫拍照", text: "一只长毛虎斑猫") == 1.0)
        #expect(PhotoSearchEngine.textCoverage(query: "我的猫", text: "我的订单截图") == 0.0)
        #expect(PhotoSearchEngine.textCoverage(query: "我的猫", text: "一只橘猫") == 0.5)
    }

    @Test func videoDualTextEmbeddingsDoNotDoubleVoteAgainstCrossModalPhoto() throws {
        let fixture = try makeFixture()
        defer { cleanUp(fixture) }

        func unitVector(similarity: Double) -> [Float] {
            var v = [Float](repeating: 0, count: 2048)
            v[0] = Float(similarity)
            v[1] = Float((1.0 - similarity * similarity).squareRoot())
            return v
        }

        // Photo has independent pixel + doc-summary modalities.
        try addPhoto(fixture.path, id: "photo-cross", caption: "户外风景")
        try addEmbedding(fixture.path, id: "photo-cross", vector: axisVector(0))
        try addDocEmbedding(fixture.path, id: "photo-cross", vector: unitVector(similarity: 0.68))

        // Video has both video-retrieval-v1 and doc-retrieval-v1 (both text summaries).
        try addPhoto(fixture.path, id: "vid-dual", caption: "户外风景", assetType: "video")
        try addEmbedding(fixture.path, id: "vid-dual", vector: unitVector(similarity: 0.95), video: true)
        try addDocEmbedding(fixture.path, id: "vid-dual", vector: unitVector(similarity: 0.92))

        PhotoSearchEngine.clearCache()
        let out = try PhotoSearchEngine.search(
            query: "雪山日出", section: .all, databasePath: fixture.path, queryVector: axisVector(0)
        )
        #expect(out.photos.map(\.id) == ["photo-cross", "vid-dual"])
    }
}
