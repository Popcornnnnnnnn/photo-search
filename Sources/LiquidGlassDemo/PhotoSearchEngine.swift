import Foundation
import Accelerate
import Darwin
import GRDB
import os
import Synchronization

/// Native port of the backend's hybrid retrieval (`backend/photo_search/search.py`).
///
/// Scoring order, thresholds, and fallback behaviour are kept deliberately in step
/// with the Python implementation so the app ranks identically without a loopback
/// service. Queries without a vector fall back to text matches and say so in the notice.
enum PhotoSearchEngine {
    static let minTextCoverage = 0.50
    static let defaultLimit = 100

    // Thresholds, fusion order, and the embedding contract are kept in step with
    // backend/photo_search/search.py and backend/photo_search/embeddings.py.
    private static let minVisualSimilarity = 0.40
    private static let minUncorroboratedVisualSimilarity = 0.45
    private static let minVisualTextCoverage = 0.25
    // Text-encoded video summaries have a higher unrelated-query baseline than
    // image vectors. Keep their recall gate separate so they cannot crowd out
    // relevant photos merely by clearing the image threshold.
    private static let minVideoSimilarity = 0.55
    // Text-encoded structured photo summaries (`doc-retrieval-v1`) share the
    // text-to-text cosine scale. Calibrated independently against positive
    // benchmark queries and negative distractors on the live library.
    private static let minDocSimilarity = 0.56
    private static let minUncorroboratedDocSimilarity = 0.60
    private static let minStrongDocSimilarity = 0.65
    private static let lexicalConfidenceRatio = 1.5
    private static let fusionCandidates = 100
    private static let embeddingNamespace = "image-retrieval-v1"
    private static let embeddingModel = "Qwen/Qwen3-VL-Embedding-2B"
    private static let embeddingRevision = "9f2f7e710d6d81056aa5c0a4f04764fec6bb7bda"
    private static let embeddingPrompt = "official-wrapper-393e2978:document-default-v1"
    private static let videoEmbeddingNamespace = "video-retrieval-v1"
    private static let videoEmbeddingPrompt = "official-wrapper-393e2978:video-summary-v1"
    private static let docEmbeddingNamespace = "doc-retrieval-v1"
    private static let docEmbeddingPrompt = "official-wrapper-393e2978:doc-summary-v1"
    private static let embeddingDimensions = 2048
    private static let visualRefinementMargin: Float = 1e-4

    static func search(
        query: String,
        section: PhotoSection,
        limit: Int = defaultLimit,
        databasePath: String = PhotoSearchDatabase.path,
        queryVector: [Float]? = nil,
        interval: DateInterval? = nil
    ) throws -> PhotoSearchDatabase.Output {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try PhotoSearchDatabase.fetch(section: section, databasePath: databasePath, interval: interval)
        }

        let queryLower = trimmed.lowercased()
        let terms = queryTerms(trimmed)
        let identifiers = identifierPattern.flatMap { matches($0, in: queryLower) } ?? []
        let ftsQuery = ftsCandidateQuery(queryLower: queryLower, terms: terms, identifiers: identifiers)

        return try PhotoSearchDatabase.readVersioned(at: databasePath) { db, revision in
            try Task.checkCancellation()
            if queryVector == nil,
               let ftsQuery,
               cache.storage.object(forKey: databasePath as NSString)?.revision != revision,
               try databaseHasFTS(db) {
                let ftsLoaded: (documents: [Document], textArena: [UInt8])?
                do {
                    ftsLoaded = try loadDocumentsFTS(
                        db, ftsQuery: ftsQuery, section: section, interval: interval
                    )
                } catch is DatabaseError {
                    // Fall back cleanly to snapshot scan if FTS5 rejects a query.
                    ftsLoaded = nil
                }
                if let (documents, textArena) = ftsLoaded {
                    let stats = try loadStats(db)
                    let lexical = try lexicalMatches(
                        documents: documents,
                        textArena: textArena,
                        query: trimmed,
                        queryLower: queryLower,
                        terms: terms,
                        identifiers: identifiers
                    )
                    var documentsByID: [String: Document] = [:]
                    documentsByID.reserveCapacity(documents.count)
                    for doc in documents where documentsByID[doc.assetID] == nil {
                        documentsByID[doc.assetID] = doc
                    }
                    return try finalizeOutput(
                        db: db,
                        lexical: lexical,
                        ranked: [],
                        docRanked: [],
                        visualSearchRan: false,
                        documentsByID: documentsByID,
                        stats: stats,
                        limit: limit,
                        revision: revision,
                        snapshot: nil
                    )
                }
            }

            let snapshot = try cachedSnapshot(db, path: databasePath, revision: revision,
                                              needsVectors: queryVector != nil)
            let stats = snapshot.stats
            let needsFilter = section.assetType != nil || interval != nil

            let lexicalDocuments: [Document]
            if let ftsQuery, snapshot.hasFTS,
               let ftsIDs = try? String.fetchAll(
                   db,
                   sql: "SELECT DISTINCT asset_id FROM search_fts WHERE search_fts MATCH ?",
                   arguments: [ftsQuery]
               ) {
                var seenIDs = Set<String>()
                seenIDs.reserveCapacity(ftsIDs.count)
                lexicalDocuments = ftsIDs.compactMap { id in
                    guard seenIDs.insert(id).inserted,
                          let doc = snapshot.documentsByID[id],
                          !needsFilter || matchesFilter(doc, section: section, interval: interval) else { return nil }
                    return doc
                }
            } else if needsFilter {
                lexicalDocuments = snapshot.documents.filter { matchesFilter($0, section: section, interval: interval) }
            } else {
                lexicalDocuments = snapshot.documents
            }

            let lexical = try lexicalMatches(
                documents: lexicalDocuments,
                textArena: snapshot.textArena,
                query: trimmed,
                queryLower: queryLower,
                terms: terms,
                identifiers: identifiers
            )
            let supportedTextIDs = Set(
                lexical.filter { $0.textCoverage >= minVisualTextCoverage }.map(\.document.assetID)
            )

            var ranked: [VisualMatch] = []
            var docRanked: [VisualMatch] = []
            var visualSearchRan = false
            if let queryVector, !queryVector.isEmpty, let matrix = snapshot.embeddings {
                (ranked, docRanked, visualSearchRan) = try rankVisualMatches(
                    queryVector: queryVector,
                    matrix: matrix,
                    snapshot: snapshot,
                    needsFilter: needsFilter,
                    section: section,
                    interval: interval,
                    identifiers: identifiers,
                    supportedTextIDs: supportedTextIDs
                )
            }

            return try finalizeOutput(
                db: db,
                lexical: lexical,
                ranked: ranked,
                docRanked: docRanked,
                visualSearchRan: visualSearchRan,
                documentsByID: snapshot.documentsByID,
                stats: stats,
                limit: limit,
                revision: revision,
                snapshot: snapshot
            )
        }
    }

    private static func matchesFilter(_ document: Document, section: PhotoSection, interval: DateInterval?) -> Bool {
        guard section.assetType == nil || document.assetType == section.assetType else { return false }
        guard let interval else { return true }
        guard let value = document.capturedAt, let date = PhotoWorkerStatus.parseTimestamp(value) else { return false }
        return date >= interval.start && date < interval.end
    }

    private static func finalizeOutput(
        db: Database,
        lexical: [Match],
        ranked: [VisualMatch],
        docRanked: [VisualMatch],
        visualSearchRan: Bool,
        documentsByID: [String: Document],
        stats: PhotoLibraryStats,
        limit: Int,
        revision: String,
        snapshot: Snapshot?
    ) throws -> PhotoSearchDatabase.Output {
        let strongTextIDs = Set(
            lexical.filter { $0.textCoverage >= minTextCoverage }.map(\.document.assetID)
        )
        let ordered: [Ranked]
        if visualSearchRan {
            let eligible = strongTextIDs
                .union(ranked.map(\.assetID))
                .union(docRanked.map(\.assetID))
            ordered = mergeRankings(lexical: lexical, visual: ranked, doc: docRanked, limit: fusionCandidates)
                .filter { eligible.contains($0.assetID) }
        } else {
            ordered = lexical
                .filter { strongTextIDs.contains($0.document.assetID) }
                .map {
                    Ranked(assetID: $0.document.assetID, textCoverage: $0.textCoverage,
                           visualSimilarity: nil, docSimilarity: nil)
                }
        }

        let limited = Array(ordered.prefix(limit))
        let winnerIDs = limited.compactMap { documentsByID[$0.assetID] != nil ? $0.assetID : nil }
        var hydrated: [String: IndexedPhoto]
        let missingIDs: [String]
        if let snapshot {
            (hydrated, missingIDs) = snapshot.cachedHydrated(for: winnerIDs)
        } else {
            hydrated = [:]
            missingIDs = winnerIDs
        }
        if !missingIDs.isEmpty {
            let fetched = try loadHydratedPhotos(db, for: missingIDs)
            snapshot?.storeHydrated(fetched)
            for (id, photo) in fetched {
                hydrated[id] = photo
            }
        }
        let photos = limited.compactMap { result -> IndexedPhoto? in
            guard documentsByID[result.assetID] != nil, var photo = hydrated[result.assetID] else { return nil }
            photo.matchEvidence = PhotoMatchEvidence(
                textMatched: result.textCoverage > 0,
                visualMatched: result.visualSimilarity != nil || result.docSimilarity != nil,
                isVideo: photo.isVideo
            )
            return photo
        }
        let status: MatchStatus = limited.isEmpty
            ? .none
            : (
                limited[0].textCoverage >= 0.8
                || (limited[0].visualSimilarity ?? 0) >= 0.5
                || (limited[0].docSimilarity ?? 0) >= minStrongDocSimilarity
            )
                ? .matches : .possible

        return PhotoSearchDatabase.Output(
            photos: photos,
            matchedCount: photos.count,
            stats: stats,
            visualSearchRan: visualSearchRan,
            notice: notice(for: status, visualSearchRan: visualSearchRan),
            noticeTitle: noticeTitle(for: status, visualSearchRan: visualSearchRan),
            indexRevision: revision
        )
    }

    enum MatchStatus {
        case none
        case matches
        case possible
    }

    struct Match: Sendable {
        let document: Document
        let score: Double
        let matchedTerms: [String]
        let textCoverage: Double
    }

    struct Document: Sendable {
        let assetID: String
        let assetType: String
        let capturedAt: String?
        let textOffset: Int
        let textLength: Int
    }

    // MARK: - Copy

    /// Shown when a query ran without a query vector, so appearance-only matches
    /// could not be considered at all.
    private static let visualSearchUnavailableNotice =
        "Visual search is unavailable · showing text matches. Images that match only by appearance may be missing."

    static func noticeTitle(for status: MatchStatus, visualSearchRan: Bool = false) -> String {
        switch status {
        case .none: "No sufficiently relevant matches"
        case .possible: "Possible matches"
        case .matches: visualSearchRan ? "Matches" : "Visual search unavailable"
        }
    }

    static func notice(for status: MatchStatus, visualSearchRan: Bool = false) -> String? {
        if visualSearchRan {
            return status == .none
                ? "No sufficiently relevant matches were found in indexed photos."
                : nil
        }
        switch status {
        case .none:
            return "No sufficiently relevant matches were found in indexed photos. " + visualSearchUnavailableNotice
        case .possible, .matches:
            return visualSearchUnavailableNotice
        }
    }

    // MARK: - Lexical matching

    private final class CancellationFlag: Sendable {
        private let flag = Atomic<Bool>(false)

        func isSet() -> Bool {
            flag.load(ordering: .relaxed)
        }

        func cancel() {
            flag.store(true, ordering: .relaxed)
        }
    }

    private struct ByteAhoCorasick: Sendable {
        let stateCount: Int
        let trans: [Int32]
        let outStart: [Int32]
        let outEnd: [Int32]
        let outList: [Int32]

        init?(patterns: [[UInt8]], maxStates: Int = 512) {
            guard !patterns.isEmpty else { return nil }
            var children: [[Int32]] = [Array(repeating: -1, count: 256)]
            var outputs: [[Int32]] = [[]]

            for (pid, bytes) in patterns.enumerated() where !bytes.isEmpty {
                var state = 0
                for byte in bytes {
                    let b = Int(byte)
                    if children[state][b] < 0 {
                        if children.count >= maxStates { return nil }
                        let next = children.count
                        children.append(Array(repeating: -1, count: 256))
                        outputs.append([])
                        children[state][b] = Int32(next)
                    }
                    state = Int(children[state][b])
                }
                outputs[state].append(Int32(pid))
            }

            let count = children.count
            var fail = [Int32](repeating: 0, count: count)
            var dfa = [Int32](repeating: 0, count: count * 256)
            var queue: [Int] = []
            queue.reserveCapacity(count)

            for b in 0..<256 {
                let child = children[0][b]
                if child >= 0 {
                    let c = Int(child)
                    fail[c] = 0
                    dfa[b] = child
                    queue.append(c)
                }
            }

            var head = 0
            while head < queue.count {
                let state = queue[head]
                head += 1
                let f = Int(fail[state])
                let rowOffset = state * 256
                let failOffset = f * 256
                for b in 0..<256 {
                    let child = children[state][b]
                    if child >= 0 {
                        let c = Int(child)
                        let cf = Int(dfa[failOffset + b])
                        fail[c] = Int32(cf)
                        dfa[rowOffset + b] = child
                        if !outputs[cf].isEmpty {
                            outputs[c].append(contentsOf: outputs[cf])
                        }
                        queue.append(c)
                    } else {
                        dfa[rowOffset + b] = dfa[failOffset + b]
                    }
                }
            }

            var starts = [Int32](repeating: 0, count: count)
            var ends = [Int32](repeating: 0, count: count)
            var flat: [Int32] = []
            flat.reserveCapacity(patterns.count * 2)
            for s in 0..<count {
                starts[s] = Int32(flat.count)
                if !outputs[s].isEmpty {
                    flat.append(contentsOf: outputs[s])
                }
                ends[s] = Int32(flat.count)
            }

            self.stateCount = count
            self.trans = dfa
            self.outStart = starts
            self.outEnd = ends
            self.outList = flat
        }
    }

    private struct PackedPatterns: Sendable {
        let arena: [UInt8]
        let offsets: [Int]
        let lengths: [Int]

        init(patterns: [[UInt8]]) {
            var arena: [UInt8] = []
            var offsets: [Int] = []
            var lengths: [Int] = []
            let totalBytes = patterns.reduce(0) { $0 + $1.count }
            arena.reserveCapacity(totalBytes)
            offsets.reserveCapacity(patterns.count)
            lengths.reserveCapacity(patterns.count)
            for pattern in patterns {
                offsets.append(arena.count)
                lengths.append(pattern.count)
                arena.append(contentsOf: pattern)
            }
            self.arena = arena
            self.offsets = offsets
            self.lengths = lengths
        }
    }

    private struct LexicalPlan: Sendable {
        let query: String
        let terms: [String]
        let coverage: Coverage
        let patCount: Int
        let isIdentFlag: [Bool]
        let identPIDs: [Int]
        let queryPID: Int?
        let termPIDs: [Int?]
        let coverageSmallPIDs: [(Int, UInt64)]
        let ac: ByteAhoCorasick?
        let packed: PackedPatterns?
    }

    private static func lexicalMatches(
        documents: [Document],
        textArena: [UInt8],
        query: String,
        queryLower: String,
        terms: [String],
        identifiers: [String]
    ) throws -> [Match] {
        guard !documents.isEmpty else { return [] }
        try Task.checkCancellation()

        let coverage = Coverage(query: query)
        let queryBytes = Array(queryLower.utf8)
        let termByteArrays = terms.map { Array($0.utf8) }
        let identifierByteArrays = identifiers.map { Array($0.utf8) }

        var uniquePatterns: [[UInt8]] = []
        var patIndexByBytes: [[UInt8]: Int] = [:]
        var isIdentFlag: [Bool] = []
        var identPIDs: [Int] = []

        func intern(_ bytes: [UInt8], isIdent: Bool) -> Int {
            if let existing = patIndexByBytes[bytes] {
                if isIdent && !isIdentFlag[existing] {
                    isIdentFlag[existing] = true
                    identPIDs.append(existing)
                }
                return existing
            }
            let pid = uniquePatterns.count
            uniquePatterns.append(bytes)
            patIndexByBytes[bytes] = pid
            isIdentFlag.append(isIdent)
            if isIdent {
                identPIDs.append(pid)
            }
            return pid
        }

        for ident in identifierByteArrays where !ident.isEmpty {
            _ = intern(ident, isIdent: true)
        }
        let queryPID: Int? = queryBytes.isEmpty ? nil : intern(queryBytes, isIdent: false)
        let termPIDs: [Int?] = termByteArrays.map { $0.isEmpty ? nil : intern($0, isIdent: false) }

        // Intern small coverage terms into the same pattern table so matching documents
        // compute textCoverage directly from recorded hits without rescanning bytes.
        var coverageSmallPIDs: [(Int, UInt64)] = []
        if coverage.posCount > 0 && coverage.posMask != 0 {
            coverageSmallPIDs.reserveCapacity(coverage.smallTerms.count)
            for (_, bytes, spanMask) in coverage.smallTerms where !bytes.isEmpty {
                let pid = intern(bytes, isIdent: false)
                coverageSmallPIDs.append((pid, spanMask))
            }
        }

        // For <= 4 unique patterns, ARM64 SIMD memmem avoids L1-thrashing DFA tables.
        let useAhoCorasick = uniquePatterns.count > 4 && documents.count > 16
        let ac: ByteAhoCorasick? = useAhoCorasick ? ByteAhoCorasick(patterns: uniquePatterns) : nil
        let packed: PackedPatterns? = ac == nil ? PackedPatterns(patterns: uniquePatterns) : nil

        let plan = LexicalPlan(
            query: query,
            terms: terms,
            coverage: coverage,
            patCount: uniquePatterns.count,
            isIdentFlag: isIdentFlag,
            identPIDs: identPIDs,
            queryPID: queryPID,
            termPIDs: termPIDs,
            coverageSmallPIDs: coverageSmallPIDs,
            ac: ac,
            packed: packed
        )

        let cancellation = CancellationFlag()
        var matches: [Match] = []

        if documents.count >= 512 {
            let chunkCount = min(8, max(1, ProcessInfo.processInfo.activeProcessorCount))
            let resultsLock = OSAllocatedUnfairLock(initialState: [[Match]](repeating: [], count: chunkCount))
            DispatchQueue.concurrentPerform(iterations: chunkCount) { chunkIndex in
                let start = (chunkIndex * documents.count) / chunkCount
                let end = ((chunkIndex + 1) * documents.count) / chunkCount
                guard start < end else { return }
                let localMatches = scoreLexicalChunk(
                    documents: documents,
                    range: start..<end,
                    textArena: textArena,
                    plan: plan,
                    cancellation: cancellation
                )
                if !localMatches.isEmpty {
                    resultsLock.withLock { results in
                        results[chunkIndex] = localMatches
                    }
                }
            }
            try Task.checkCancellation()
            if cancellation.isSet() {
                throw CancellationError()
            }
            let chunkResults = resultsLock.withLock { $0 }
            let total = chunkResults.reduce(0) { $0 + $1.count }
            matches.reserveCapacity(total)
            for chunk in chunkResults {
                matches.append(contentsOf: chunk)
            }
        } else {
            matches = scoreLexicalChunk(
                documents: documents,
                range: 0..<documents.count,
                textArena: textArena,
                plan: plan,
                cancellation: cancellation
            )
            try Task.checkCancellation()
            if cancellation.isSet() {
                throw CancellationError()
            }
        }

        // Score first, then newest capture, then asset id: the composite order
        // Python gets from two stable sorts.
        matches.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let left = lhs.document.capturedAt ?? ""
            let right = rhs.document.capturedAt ?? ""
            if left != right { return left > right }
            return lhs.document.assetID > rhs.document.assetID
        }
        return matches
    }

    private static func scoreLexicalChunk(
        documents: [Document],
        range: Range<Int>,
        textArena: [UInt8],
        plan: LexicalPlan,
        cancellation: CancellationFlag
    ) -> [Match] {
        var matches: [Match] = []
        let patCount = plan.patCount
        let coverage = plan.coverage

        if let ac = plan.ac {
            let uniqueIdentCount = plan.identPIDs.count
            var seen = [UInt32](repeating: 0, count: patCount)
            var epoch: UInt32 = 0

            textArena.withUnsafeBufferPointer { arenaBuf in
                let arenaBase = arenaBuf.baseAddress
                ac.trans.withUnsafeBufferPointer { transBuf in
                    ac.outStart.withUnsafeBufferPointer { outStartBuf in
                        ac.outEnd.withUnsafeBufferPointer { outEndBuf in
                            ac.outList.withUnsafeBufferPointer { outListBuf in
                                plan.isIdentFlag.withUnsafeBufferPointer { identBuf in
                                    seen.withUnsafeMutableBufferPointer { seenBuf in
                                        let transBase = transBuf.baseAddress!
                                        let outStartBase = outStartBuf.baseAddress!
                                        let outEndBase = outEndBuf.baseAddress!
                                        let outListBase = outListBuf.baseAddress
                                        let identBase = identBuf.baseAddress!
                                        let seenBase = seenBuf.baseAddress!

                                        for docIndex in range {
                                            if (docIndex - range.lowerBound).isMultiple(of: 64) {
                                                if cancellation.isSet() { return }
                                                if Task.isCancelled {
                                                    cancellation.cancel()
                                                    return
                                                }
                                            }
                                            let document = documents[docIndex]
                                            epoch &+= 1
                                            if epoch == 0 {
                                                seenBuf.initialize(repeating: 0)
                                                epoch = 1
                                            }
                                            let curEpoch = epoch
                                            var hitCount = 0
                                            var identHits = 0
                                            let docLength = document.textLength
                                            let docBase = arenaBase.map { $0 + document.textOffset }

                                            if let docBase, docLength > 0 {
                                                var state = 0
                                                scan: for offset in 0..<docLength {
                                                    state = Int(transBase[state &* 256 &+ Int(docBase[offset])])
                                                    let s = Int(outStartBase[state])
                                                    let e = Int(outEndBase[state])
                                                    if s < e, let listPtr = outListBase {
                                                        for outIdx in s..<e {
                                                            let pid = Int(listPtr[outIdx])
                                                            if seenBase[pid] != curEpoch {
                                                                seenBase[pid] = curEpoch
                                                                hitCount += 1
                                                                if identBase[pid] {
                                                                    identHits += 1
                                                                }
                                                                if hitCount == patCount {
                                                                    break scan
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }

                                            guard identHits == uniqueIdentCount else { continue }
                                            var score = 0.0
                                            var matched: [String] = []
                                            if let qid = plan.queryPID, seenBase[qid] == curEpoch {
                                                score += 12.0
                                                matched.append(plan.query)
                                            }
                                            for (tIdx, term) in plan.terms.enumerated() {
                                                let hit = plan.termPIDs[tIdx].map { seenBase[$0] == curEpoch } ?? true
                                                if hit {
                                                    score += max(1.0, 5.0 - Double(tIdx) * 0.15)
                                                    matched.append(term)
                                                }
                                            }
                                            guard score > 0 else { continue }

                                            let textCoverage: Double
                                            let qHit = plan.queryPID.map { seenBase[$0] == curEpoch } ?? false
                                            if qHit {
                                                textCoverage = 1.0
                                            } else if coverage.posCount == 0 {
                                                textCoverage = 0.0
                                            } else if coverage.posMask != 0 {
                                                var hitMask: UInt64 = 0
                                                for (pid, spanMask) in plan.coverageSmallPIDs where seenBase[pid] == curEpoch {
                                                    hitMask |= spanMask
                                                    if hitMask == coverage.posMask { break }
                                                }
                                                textCoverage = hitMask == coverage.posMask
                                                    ? 1.0
                                                    : Double(hitMask.nonzeroBitCount) / Double(coverage.posCount)
                                            } else {
                                                textCoverage = coverage.value(inSlice: docBase, count: docLength)
                                            }

                                            matches.append(
                                                Match(
                                                    document: document,
                                                    // Python rounds to three decimals before sorting, so terms that
                                                    // sum to the same value stay tied and fall back to capture date.
                                                    score: (score * 1000).rounded(.toNearestOrEven) / 1000,
                                                    matchedTerms: deduped(matched),
                                                    textCoverage: textCoverage
                                                )
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } else if let packed = plan.packed {
            var checkedEpoch = [UInt32](repeating: 0, count: patCount)
            var hitEpoch = [UInt32](repeating: 0, count: patCount)
            var epoch: UInt32 = 0

            textArena.withUnsafeBufferPointer { arenaBuf in
                let arenaBase = arenaBuf.baseAddress
                packed.arena.withUnsafeBufferPointer { patArenaBuf in
                    let patArenaBase = patArenaBuf.baseAddress
                    packed.offsets.withUnsafeBufferPointer { patOffsetsBuf in
                        packed.lengths.withUnsafeBufferPointer { patLengthsBuf in
                            checkedEpoch.withUnsafeMutableBufferPointer { checkedBuf in
                                hitEpoch.withUnsafeMutableBufferPointer { hitBuf in
                                    let patOffsetsBase = patOffsetsBuf.baseAddress
                                    let patLengthsBase = patLengthsBuf.baseAddress
                                    let checkedBase = checkedBuf.baseAddress
                                    let hitBase = hitBuf.baseAddress

                                    docLoop: for docIndex in range {
                                        if (docIndex - range.lowerBound).isMultiple(of: 64) {
                                            if cancellation.isSet() { return }
                                            if Task.isCancelled {
                                                cancellation.cancel()
                                                return
                                            }
                                        }
                                        let document = documents[docIndex]
                                        let docLength = document.textLength
                                        let docBase = arenaBase.map { $0 + document.textOffset }

                                        epoch &+= 1
                                        if epoch == 0 {
                                            checkedBuf.initialize(repeating: 0)
                                            hitBuf.initialize(repeating: 0)
                                            epoch = 1
                                        }
                                        let curEpoch = epoch

                                        @inline(__always)
                                        func isHit(_ pid: Int) -> Bool {
                                            guard let checkedBase, let hitBase else { return false }
                                            if checkedBase[pid] == curEpoch {
                                                return hitBase[pid] == curEpoch
                                            }
                                            checkedBase[pid] = curEpoch
                                            guard let docBase,
                                                  let patArenaBase,
                                                  let patOffsetsBase,
                                                  let patLengthsBase else { return false }
                                            let patLen = patLengthsBase[pid]
                                            guard docLength >= patLen else { return false }
                                            let found = memmem(
                                                docBase, docLength,
                                                patArenaBase + patOffsetsBase[pid], patLen
                                            ) != nil
                                            if found {
                                                hitBase[pid] = curEpoch
                                            }
                                            return found
                                        }

                                        for pid in plan.identPIDs {
                                            guard isHit(pid) else { continue docLoop }
                                        }
                                        var score = 0.0
                                        var matched: [String] = []
                                        if let qid = plan.queryPID, isHit(qid) {
                                            score += 12.0
                                            matched.append(plan.query)
                                        }
                                        for (tIdx, term) in plan.terms.enumerated() {
                                            let hit = plan.termPIDs[tIdx].map(isHit) ?? true
                                            if hit {
                                                score += max(1.0, 5.0 - Double(tIdx) * 0.15)
                                                matched.append(term)
                                            }
                                        }
                                        guard score > 0 else { continue }

                                        let textCoverage: Double
                                        let qHit = plan.queryPID.map(isHit) ?? false
                                        if qHit {
                                            textCoverage = 1.0
                                        } else if coverage.posCount == 0 {
                                            textCoverage = 0.0
                                        } else if coverage.posMask != 0 {
                                            var hitMask: UInt64 = 0
                                            for (pid, spanMask) in plan.coverageSmallPIDs where isHit(pid) {
                                                hitMask |= spanMask
                                                if hitMask == coverage.posMask { break }
                                            }
                                            textCoverage = hitMask == coverage.posMask
                                                ? 1.0
                                                : Double(hitMask.nonzeroBitCount) / Double(coverage.posCount)
                                        } else {
                                            textCoverage = coverage.value(inSlice: docBase, count: docLength)
                                        }

                                        matches.append(
                                            Match(
                                                document: document,
                                                // Python rounds to three decimals before sorting, so terms that
                                                // sum to the same value stay tied and fall back to capture date.
                                                score: (score * 1000).rounded(.toNearestOrEven) / 1000,
                                                matchedTerms: deduped(matched),
                                                textCoverage: textCoverage
                                            )
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return matches
    }

    // MARK: - Visual recall

    struct VisualMatch {
        let assetID: String
        let similarity: Double
    }

    struct Ranked {
        let assetID: String
        let textCoverage: Double
        let visualSimilarity: Double?
        let docSimilarity: Double?
    }

    private enum VectorKind: UInt8 {
        case image
        case video
        case doc
    }

    private struct EmbeddingMatrix {
        let assetIDs: [String]
        let kinds: [VectorKind]
        let normalizedVectors: [Float]
        let count: Int
    }

    private struct Fused {
        let assetID: String
        var score: Double = 0
        var textCoverage: Double = 0
        var visualSimilarity: Double?
        var docSimilarity: Double?
    }

    private final class Snapshot: NSObject {
        private static let maxHydratedCacheEntries = 512

        let revision: String
        let documents: [Document]
        let textArena: [UInt8]
        let documentsByID: [String: Document]
        let hasFTS: Bool
        let stats: PhotoLibraryStats
        let embeddings: EmbeddingMatrix?
        private let hydratedCache: OSAllocatedUnfairLock<[String: IndexedPhoto]>

        init(
            revision: String,
            documents: [Document],
            textArena: [UInt8],
            documentsByID: [String: Document],
            hasFTS: Bool,
            stats: PhotoLibraryStats,
            embeddings: EmbeddingMatrix?,
            hydratedSeed: [String: IndexedPhoto] = [:]
        ) {
            self.revision = revision
            self.documents = documents
            self.textArena = textArena
            self.documentsByID = documentsByID
            self.hasFTS = hasFTS
            self.stats = stats
            self.embeddings = embeddings
            self.hydratedCache = OSAllocatedUnfairLock(initialState: hydratedSeed)
        }

        func snapshotHydratedEntries() -> [String: IndexedPhoto] {
            hydratedCache.withLock { $0 }
        }

        func cachedHydrated(for ids: [String]) -> (hits: [String: IndexedPhoto], misses: [String]) {
            hydratedCache.withLock { cache in
                var hits: [String: IndexedPhoto] = [:]
                hits.reserveCapacity(ids.count)
                var misses: [String] = []
                for id in ids {
                    if let photo = cache[id] {
                        hits[id] = photo
                    } else {
                        misses.append(id)
                    }
                }
                return (hits, misses)
            }
        }

        func storeHydrated(_ photos: [String: IndexedPhoto]) {
            guard !photos.isEmpty else { return }
            hydratedCache.withLock { cache in
                if cache.count + photos.count > Self.maxHydratedCacheEntries {
                    cache.removeAll(keepingCapacity: true)
                }
                for (id, photo) in photos {
                    cache[id] = photo
                }
            }
        }

        var cost: Int {
            let docsCost = textArena.count + (documents.count * 128)
            let embeddingsCost = embeddings.map { matrix in
                (matrix.normalizedVectors.count * MemoryLayout<Float>.size) + (matrix.count * 128)
            } ?? 0
            return docsCost + embeddingsCost
        }
    }
    private final class Cache: @unchecked Sendable {
        let storage = NSCache<NSString, Snapshot>()
        init() {
            storage.countLimit = 1
            storage.totalCostLimit = 512 * 1024 * 1024
        }
    }
    private static let cache = Cache()

    static func clearCache() { cache.storage.removeAllObjects() }

    /// A cached snapshot is reused only while the same read connection reports
    /// the same committed data_version. Categories and dates filter that snapshot
    /// before either ranking path runs.
    private static func cachedSnapshot(_ db: Database, path: String, revision: String,
                                       needsVectors: Bool) throws -> Snapshot {
        let existing = cache.storage.object(forKey: path as NSString)
        let current = existing?.revision == revision ? existing : nil
        if let current, !needsVectors || current.embeddings != nil { return current }
        let stats: PhotoLibraryStats
        let documents: [Document]
        let textArena: [UInt8]
        let documentsByID: [String: Document]
        let hydratedSeed: [String: IndexedPhoto]
        if let current {
            stats = current.stats
            documents = current.documents
            textArena = current.textArena
            documentsByID = current.documentsByID
            hydratedSeed = current.snapshotHydratedEntries()
        } else {
            let totalHint = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE is_available = 1") ?? 0
            let failed = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM processing_skips") ?? 0
            let loaded = try loadDocuments(db, expectedCount: totalHint)
            documents = loaded.documents
            textArena = loaded.textArena
            stats = PhotoLibraryStats(total: documents.count, indexed: loaded.indexedCount, failed: failed)
            var map: [String: Document] = [:]
            map.reserveCapacity(documents.count)
            for doc in documents where map[doc.assetID] == nil {
                map[doc.assetID] = doc
            }
            documentsByID = map
            hydratedSeed = [:]
        }
        let hasFTS = try current?.hasFTS ?? databaseHasFTS(db)
        let embeddings = try needsVectors ? loadEmbeddings(db, expectedCount: stats.total) : nil
        let snapshot = Snapshot(
            revision: revision,
            documents: documents,
            textArena: textArena,
            documentsByID: documentsByID,
            hasFTS: hasFTS,
            stats: stats,
            embeddings: embeddings,
            hydratedSeed: hydratedSeed
        )
        cache.storage.setObject(snapshot, forKey: path as NSString, cost: snapshot.cost)
        return snapshot
    }

    private static func loadEmbeddings(_ db: Database, expectedCount: Int) throws -> EmbeddingMatrix {
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT e.asset_id, e.vector, e.namespace
            FROM embeddings e JOIN assets a ON a.id = e.asset_id
            WHERE e.model = ? AND e.model_revision = ? AND e.dimensions = ?
              AND e.is_active = 1
              AND ((e.namespace = ? AND e.prompt_version = ?)
                OR (e.namespace = ? AND e.prompt_version = ?)
                OR (e.namespace = ? AND e.prompt_version = ?))
              AND e.input_sha256 = a.sha256 AND a.is_available = 1
            """, arguments: [
                embeddingModel,
                embeddingRevision,
                embeddingDimensions,
                embeddingNamespace,
                embeddingPrompt,
                videoEmbeddingNamespace,
                videoEmbeddingPrompt,
                docEmbeddingNamespace,
                docEmbeddingPrompt,
            ])

        let expectedByteCount = embeddingDimensions * MemoryLayout<Float>.size
        let reserveCount = max(expectedCount, 0)
        var assetIDs: [String] = []
        var kinds: [VectorKind] = []
        var normalizedVectors: [Float] = []
        if reserveCount > 0 {
            assetIDs.reserveCapacity(reserveCount)
            kinds.reserveCapacity(reserveCount)
            normalizedVectors.reserveCapacity(reserveCount * embeddingDimensions)
        }

        var scratch = [Float](repeating: 0, count: embeddingDimensions)
        var rowIndex = 0

        while let row = try cursor.next() {
            if rowIndex.isMultiple(of: 64) { try Task.checkCancellation() }
            rowIndex += 1

            let valid: Bool = try row.withUnsafeData(atIndex: 1) { data in
                guard let data, data.count == expectedByteCount else { return false }
                return data.withUnsafeBytes { raw in
                    guard let src = raw.baseAddress else { return false }
                    return scratch.withUnsafeMutableBufferPointer { dst in
                        let ptr = dst.baseAddress!
                        memcpy(ptr, src, expectedByteCount)
                        var normSq: Float = 0
                        vDSP_svesq(ptr, 1, &normSq, vDSP_Length(embeddingDimensions))
                        guard normSq > 0, normSq.isFinite else { return false }
                        var norm = normSq.squareRoot()
                        guard norm > 0, norm.isFinite else { return false }
                        if norm != 1.0 {
                            vDSP_vsdiv(ptr, 1, &norm, ptr, 1, vDSP_Length(embeddingDimensions))
                        }
                        return true
                    }
                }
            }
            guard valid else { continue }

            let assetID: String = row[0]
            let namespace: String = row[2]
            let kind: VectorKind = switch namespace {
            case videoEmbeddingNamespace: .video
            case docEmbeddingNamespace: .doc
            default: .image
            }
            assetIDs.append(assetID)
            kinds.append(kind)
            normalizedVectors.append(contentsOf: scratch)
        }

        if assetIDs.isEmpty {
            return EmbeddingMatrix(assetIDs: [], kinds: [], normalizedVectors: [], count: 0)
        }
        return EmbeddingMatrix(
            assetIDs: assetIDs,
            kinds: kinds,
            normalizedVectors: normalizedVectors,
            count: assetIDs.count
        )
    }

    private static func rankVisualMatches(
        queryVector: [Float],
        matrix: EmbeddingMatrix,
        snapshot: Snapshot,
        needsFilter: Bool,
        section: PhotoSection,
        interval: DateInterval?,
        identifiers: [String],
        supportedTextIDs: Set<String>
    ) throws -> (visual: [VisualMatch], doc: [VisualMatch], visualSearchRan: Bool) {
        guard matrix.count > 0 else { return ([], [], false) }
        let unfiltered = !needsFilter && identifiers.isEmpty
        var matchingIndices: [Int] = []
        if !unfiltered {
            let identifierBytes = identifiers.map { Array($0.utf8) }
            matchingIndices.reserveCapacity(min(matrix.count, 512))
            snapshot.textArena.withUnsafeBufferPointer { arenaBuf in
                let arenaBase = arenaBuf.baseAddress
                for i in 0..<matrix.count {
                    let assetID = matrix.assetIDs[i]
                    guard let doc = snapshot.documentsByID[assetID] else { continue }
                    if needsFilter, !matchesFilter(doc, section: section, interval: interval) {
                        continue
                    }
                    if !identifierBytes.isEmpty {
                        let docBase = arenaBase.map { $0 + doc.textOffset }
                        let allMatch = identifierBytes.allSatisfy { needle in
                            needle.isEmpty || containsBytes(haystack: docBase, haystackLen: doc.textLength, needle: needle)
                        }
                        guard allMatch else { continue }
                    }
                    matchingIndices.append(i)
                }
            }
            guard !matchingIndices.isEmpty else { return ([], [], false) }
        }

        guard queryVector.count == embeddingDimensions else {
            return ([], [], true)
        }

        let queryDouble = normalizedVector(queryVector.map(Double.init))
        let queryFloat = queryDouble.map(Float.init)
        let minImageF32 = Float(minVisualSimilarity)
        let minUncorroboratedImageF32 = Float(minUncorroboratedVisualSimilarity)
        let minVideoF32 = Float(minVideoSimilarity)
        let minDocF32 = Float(minDocSimilarity)
        let minUncorroboratedDocF32 = Float(minUncorroboratedDocSimilarity)

        var workspace = [Double](repeating: 0, count: embeddingDimensions)
        var visualBest: [String: Double] = [:]
        var videoBest: [String: Double] = [:]
        var docBest: [String: Double] = [:]

        try matrix.normalizedVectors.withUnsafeBufferPointer { matrixBuf in
            let matrixBase = matrixBuf.baseAddress!
            try queryFloat.withUnsafeBufferPointer { queryFloatBuf in
                let queryFloatBase = queryFloatBuf.baseAddress!
                try queryDouble.withUnsafeBufferPointer { queryDoubleBuf in
                    let queryDoubleBase = queryDoubleBuf.baseAddress!
                    try workspace.withUnsafeMutableBufferPointer { workspaceBuf in
                        let workspaceBase = workspaceBuf.baseAddress!

                        @inline(__always)
                        func refineAndAppend(index i: Int, simF32: Float) {
                            let assetID = matrix.assetIDs[i]
                            let kind = matrix.kinds[i]
                            let corroborated = supportedTextIDs.contains(assetID)
                            let minSimF32: Float
                            let minSimDouble: Double
                            switch kind {
                            case .video:
                                minSimF32 = minVideoF32
                                minSimDouble = minVideoSimilarity
                            case .doc:
                                minSimF32 = corroborated ? minDocF32 : minUncorroboratedDocF32
                                minSimDouble = corroborated ? minDocSimilarity : minUncorroboratedDocSimilarity
                            case .image:
                                minSimF32 = corroborated ? minImageF32 : minUncorroboratedImageF32
                                minSimDouble = corroborated ? minVisualSimilarity : minUncorroboratedVisualSimilarity
                            }
                            guard simF32.isFinite, simF32 >= minSimF32 - visualRefinementMargin else { return }

                            var dot = 0.0
                            let vecPtr = matrixBase + (i * embeddingDimensions)
                            vDSP_vspdp(vecPtr, 1, workspaceBase, 1, vDSP_Length(embeddingDimensions))
                            vDSP_dotprD(queryDoubleBase, 1, workspaceBase, 1, &dot, vDSP_Length(embeddingDimensions))
                            guard dot.isFinite, dot >= minSimDouble else { return }
                            switch kind {
                            case .doc:
                                if let existing = docBest[assetID], existing >= dot { return }
                                docBest[assetID] = dot
                            case .video:
                                if let existing = videoBest[assetID], existing >= dot { return }
                                videoBest[assetID] = dot
                            case .image:
                                if let existing = visualBest[assetID], existing >= dot { return }
                                visualBest[assetID] = dot
                            }
                        }

                        if unfiltered {
                            try Task.checkCancellation()
                            var scores = [Float](repeating: 0, count: matrix.count)
                            scores.withUnsafeMutableBufferPointer { scoresBuf in
                                // vDSP_mmul computes the single-call matrix-vector product on AMX
                                // without macOS 13.3+ CLAPACK deprecation warnings on cblas_sgemv.
                                vDSP_mmul(
                                    matrixBase, 1,
                                    queryFloatBase, 1,
                                    scoresBuf.baseAddress!, 1,
                                    vDSP_Length(matrix.count),
                                    1,
                                    vDSP_Length(embeddingDimensions)
                                )
                            }
                            for i in 0..<matrix.count {
                                if i.isMultiple(of: 256) { try Task.checkCancellation() }
                                refineAndAppend(index: i, simF32: scores[i])
                            }
                        } else {
                            for (step, i) in matchingIndices.enumerated() {
                                if step.isMultiple(of: 64) { try Task.checkCancellation() }
                                var simF32: Float = 0
                                vDSP_dotpr(
                                    matrixBase + (i * embeddingDimensions), 1,
                                    queryFloatBase, 1,
                                    &simF32,
                                    vDSP_Length(embeddingDimensions)
                                )
                                refineAndAppend(index: i, simF32: simF32)
                            }
                        }
                    }
                }
            }
        }

        // Both `video-retrieval-v1` and `doc-retrieval-v1` encode text summaries;
        // avoid double-counting a video across both semantic RRF lists when it has both.
        for (assetID, similarity) in videoBest {
            if let existingDoc = docBest[assetID] {
                if similarity > existingDoc {
                    docBest[assetID] = similarity
                }
            } else if visualBest[assetID].map({ similarity > $0 }) ?? true {
                visualBest[assetID] = similarity
            }
        }

        var visualRanked: [VisualMatch] = visualBest.map { key, value in
            VisualMatch(assetID: key, similarity: value)
        }
        visualRanked.sort { lhs, rhs in
            lhs.similarity == rhs.similarity
                ? lhs.assetID < rhs.assetID
                : lhs.similarity > rhs.similarity
        }
        var docRanked: [VisualMatch] = docBest.map { key, value in
            VisualMatch(assetID: key, similarity: value)
        }
        docRanked.sort { lhs, rhs in
            lhs.similarity == rhs.similarity
                ? lhs.assetID < rhs.assetID
                : lhs.similarity > rhs.similarity
        }
        return (visualRanked, docRanked, true)
    }

    private static func normalizedVector(_ vector: [Double]) -> [Double] {
        let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0, norm.isFinite else { return vector }
        return vector.map { $0 / norm }
    }

    /// Fuses ranks rather than adding incompatible lexical and cosine scores.
    private static func mergeRankings(
        lexical: [Match],
        visual: [VisualMatch],
        doc: [VisualMatch] = [],
        limit: Int
    ) -> [Ranked] {
        var combined: [String: Fused] = [:]
        for (rank, item) in lexical.prefix(limit).enumerated() {
            let id = item.document.assetID
            var entry = combined[id] ?? Fused(assetID: id)
            entry.score += 1.0 / Double(60 + rank + 1)
            entry.textCoverage = item.textCoverage
            combined[id] = entry
        }
        for (rank, item) in visual.prefix(limit).enumerated() {
            var entry = combined[item.assetID] ?? Fused(assetID: item.assetID)
            entry.score += 1.0 / Double(60 + rank + 1)
            entry.visualSimilarity = item.similarity
            combined[item.assetID] = entry
        }
        for (rank, item) in doc.prefix(limit).enumerated() {
            var entry = combined[item.assetID] ?? Fused(assetID: item.assetID)
            entry.score += 1.0 / Double(60 + rank + 1)
            entry.docSimilarity = item.similarity
            combined[item.assetID] = entry
        }
        var results = Array(combined.values)
        results.sort { lhs, rhs in
            lhs.score == rhs.score ? lhs.assetID < rhs.assetID : lhs.score > rhs.score
        }
        // Preserve the benchmark's strongly leading lexical match ahead of lookalikes.
        if let top = lexical.first,
           lexical.count == 1 || top.score >= lexicalConfidenceRatio * lexical[1].score,
           let index = results.firstIndex(where: { $0.assetID == top.document.assetID }) {
            results.insert(results.remove(at: index), at: 0)
        }
        return results.map {
            Ranked(
                assetID: $0.assetID,
                textCoverage: $0.textCoverage,
                visualSimilarity: $0.visualSimilarity,
                docSimilarity: $0.docSimilarity
            )
        }
    }

    // MARK: - Query terms

    private static func ftsQuote(_ term: String) -> String {
        "\"\(term.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    static func ftsCandidateQuery(queryLower: String, terms: [String], identifiers: [String]) -> String? {
        if !identifiers.isEmpty {
            guard identifiers.allSatisfy({ $0.count >= 3 && $0.unicodeScalars.count >= 3 && !$0.contains("\0") }) else {
                return nil
            }
            return deduped(identifiers).map(ftsQuote).joined(separator: " AND ")
        }
        let candidates = deduped((queryLower.isEmpty ? [] : [queryLower]) + terms)
        guard !candidates.isEmpty,
              candidates.allSatisfy({ $0.count >= 3 && $0.unicodeScalars.count >= 3 && !$0.contains("\0") }) else {
            return nil
        }
        return candidates.map(ftsQuote).joined(separator: " OR ")
    }

    static func fallbackTerms(_ query: String) -> [String] {
        let normalized = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let chunks = chunkPattern.flatMap { matches($0, in: normalized) } ?? []
        var ngrams: [String] = []
        for chunk in chunks {
            let scalars = Array(chunk.unicodeScalars)
            guard !scalars.isEmpty, scalars.allSatisfy(isCJK) else { continue }
            for size in [3, 2] where scalars.count > size {
                for index in 0...(scalars.count - size) {
                    ngrams.append(String(String.UnicodeScalarView(scalars[index..<index + size])))
                }
            }
        }
        return deduped([normalized] + chunks + ngrams)
    }

    private static let standaloneCJKStop = Set(
        "我你他她它这那有是去来上下中里前后内外年月日号个张只条块件把被给跟和与或也都还就才又再很太最不没对".unicodeScalars
    )

    static func standaloneCJKTerms(_ text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        var out: [String] = []
        for index in scalars.indices {
            let scalar = scalars[index]
            guard isCJK(scalar), !standaloneCJKStop.contains(scalar) else { continue }
            let prevCJK = index > 0 && isCJK(scalars[index - 1])
            let nextCJK = index + 1 < scalars.count && isCJK(scalars[index + 1])
            if !prevCJK && !nextCJK {
                out.append(String(scalar))
            }
        }
        return deduped(out)
    }

    static func queryTerms(_ query: String) -> [String] {
        let separated = fillerSeparated(query.lowercased())
        let cleaned = separated.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !cleaned.isEmpty {
            let terms = fallbackTerms(cleaned).filter { $0.count >= 2 }
            let combined = deduped(terms + standaloneCJKTerms(cleaned))
            if !combined.isEmpty {
                return combined
            }
        }
        return fallbackTerms(query).filter { $0.count >= 2 }
    }

    /// Fraction of the query's significant characters that the document covers.
    static func textCoverage(query: String, text: String) -> Double {
        Coverage(query: query).value(in: text)
    }

    @inline(__always)
    private static func containsBytes(
        haystack: UnsafePointer<UInt8>?,
        haystackLen: Int,
        needle: [UInt8]
    ) -> Bool {
        let needleLen = needle.count
        guard needleLen > 0 else { return true }
        guard let haystack, haystackLen >= needleLen else { return false }
        return needle.withUnsafeBufferPointer { needleBuf in
            guard let needleBase = needleBuf.baseAddress else { return false }
            return memmem(haystack, haystackLen, needleBase, needleLen) != nil
        }
    }

    /// Prepare query terms and covered-position bitmasks once, then reuse across the library.
    private struct Coverage: Sendable {
        let query: String
        let queryTrimmed: String
        let queryBytes: [UInt8]
        let queryTrimmedBytes: [UInt8]
        let posCount: Int
        let posMask: UInt64
        let smallTerms: [(String, [UInt8], UInt64)]
        let largeTerms: [(String, [UInt8], [Int])]

        init(query: String) {
            let lowered = query.lowercased()
            let trimmed = lowered.trimmingCharacters(in: .whitespacesAndNewlines)
            self.query = lowered
            self.queryTrimmed = trimmed
            queryBytes = Array(lowered.utf8)
            queryTrimmedBytes = Array(trimmed.utf8)
            let significant = fillerSeparated(lowered)
            let values = Array(significant.unicodeScalars)
            let positionIndices = values.indices.filter { isAlphanumeric(values[$0]) }
            posCount = positionIndices.count
            let fallback = deduped(
                fallbackTerms(significant).filter { $0.unicodeScalars.count >= 2 }
                + standaloneCJKTerms(significant)
            )

            if values.count <= 64 {
                var mask: UInt64 = 0
                for pos in positionIndices {
                    mask |= (UInt64(1) << pos)
                }
                posMask = mask
                var compiled: [(String, [UInt8], UInt64)] = []
                compiled.reserveCapacity(fallback.count)
                for term in fallback {
                    let termValues = Array(term.unicodeScalars)
                    guard !termValues.isEmpty && termValues.count <= values.count else { continue }
                    var spanMask: UInt64 = 0
                    var index = 0
                    while index <= values.count - termValues.count {
                        if values[index..<index + termValues.count].elementsEqual(termValues) {
                            for pos in index..<(index + termValues.count) {
                                spanMask |= (UInt64(1) << pos)
                            }
                            index += termValues.count
                        } else {
                            index += 1
                        }
                    }
                    spanMask &= mask
                    if spanMask != 0 {
                        compiled.append((term, Array(term.utf8), spanMask))
                    }
                }
                smallTerms = compiled
                largeTerms = []
            } else {
                posMask = 0
                smallTerms = []
                let positionSet = Set(positionIndices)
                var compiled: [(String, [UInt8], [Int])] = []
                compiled.reserveCapacity(fallback.count)
                for term in fallback {
                    let termValues = Array(term.unicodeScalars)
                    guard !termValues.isEmpty && termValues.count <= values.count else { continue }
                    var coveredPositions: Set<Int> = []
                    var index = 0
                    while index <= values.count - termValues.count {
                        if values[index..<index + termValues.count].elementsEqual(termValues) {
                            for pos in index..<(index + termValues.count) where positionSet.contains(pos) {
                                coveredPositions.insert(pos)
                            }
                            index += termValues.count
                        } else {
                            index += 1
                        }
                    }
                    if !coveredPositions.isEmpty {
                        compiled.append((term, Array(term.utf8), Array(coveredPositions)))
                    }
                }
                largeTerms = compiled
            }
        }

        func value(in text: String) -> Double {
            if !queryTrimmed.isEmpty && text.contains(queryTrimmed) {
                return 1.0
            }
            guard posCount > 0 else {
                return text.contains(query) ? 1 : 0
            }
            if !smallTerms.isEmpty || posMask != 0 {
                var hitMask: UInt64 = 0
                for (term, _, spanMask) in smallTerms {
                    guard text.contains(term) else { continue }
                    hitMask |= spanMask
                    if hitMask == posMask {
                        return 1.0
                    }
                }
                return Double(hitMask.nonzeroBitCount) / Double(posCount)
            }
            var covered: Set<Int> = []
            for (term, _, positions) in largeTerms {
                guard text.contains(term) else { continue }
                covered.formUnion(positions)
                if covered.count == posCount {
                    return 1.0
                }
            }
            return Double(covered.count) / Double(posCount)
        }

        func value(inSlice base: UnsafePointer<UInt8>?, count: Int) -> Double {
            if !queryTrimmedBytes.isEmpty && containsBytes(haystack: base, haystackLen: count, needle: queryTrimmedBytes) {
                return 1.0
            }
            guard posCount > 0 else {
                guard !queryBytes.isEmpty else { return 0 }
                return containsBytes(haystack: base, haystackLen: count, needle: queryBytes) ? 1 : 0
            }
            if !smallTerms.isEmpty || posMask != 0 {
                var hitMask: UInt64 = 0
                for (_, needle, spanMask) in smallTerms {
                    guard containsBytes(haystack: base, haystackLen: count, needle: needle) else { continue }
                    hitMask |= spanMask
                    if hitMask == posMask {
                        return 1.0
                    }
                }
                return Double(hitMask.nonzeroBitCount) / Double(posCount)
            }
            var covered: Set<Int> = []
            for (_, needle, positions) in largeTerms {
                guard containsBytes(haystack: base, haystackLen: count, needle: needle) else { continue }
                covered.formUnion(positions)
                if covered.count == posCount {
                    return 1.0
                }
            }
            return Double(covered.count) / Double(posCount)
        }
    }

    /// Sentence padding dropped before coverage and lexical term extraction.
    /// Kept in exact lockstep (including prefix ordering) with `backend/photo_search/search.py`.
    private static let fillers = [
        "帮我找", "找一下", "帮我查", "查一下", "搜一下", "有没有", "请问",
        "那一张", "哪一张", "哪两张", "哪张", "那张", "一张", "这张", "那个", "这个",
        "的时候", "时候", "之前", "对着", "拍的", "拍照", "拍摄", "拍到",
        "里面", "里边", "当中", "之中",
        "视频", "照片", "截图", "图片", "画面",
        "一下", "在", "的", "了",
    ]
    private static let fillerScalarSequences: [[Unicode.Scalar]] = fillers.map { Array($0.unicodeScalars) }
    private static let zaiScalar: Unicode.Scalar = "在"
    private static let zaiProtectedPrev = Set("现存所实自内外潜健不正仍犹重贵志好".unicodeScalars)
    private static let zaiProtectedNext = Set("线场校职乎意于世座售途读编逃案握".unicodeScalars)

    static func strippedFillers(_ text: String) -> String {
        replaceFillers(text, with: nil)
    }

    static func fillerSeparated(_ text: String) -> String {
        replaceFillers(text, with: " ")
    }

    private static func replaceFillers(_ text: String, with replacement: Unicode.Scalar?) -> String {
        let scalars = Array(text.unicodeScalars)
        var kept: [Unicode.Scalar] = []
        kept.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            var consumed = 0
            for fillerScalars in fillerScalarSequences {
                let count = fillerScalars.count
                guard index + count <= scalars.count,
                      scalars[index..<index + count].elementsEqual(fillerScalars) else { continue }
                if count == 1 && fillerScalars[0] == zaiScalar {
                    if index > 0 && zaiProtectedPrev.contains(scalars[index - 1]) { continue }
                    if index + 1 < scalars.count && zaiProtectedNext.contains(scalars[index + 1]) { continue }
                }
                consumed = count
                break
            }
            if consumed > 0 {
                if let replacement {
                    kept.append(replacement)
                }
                index += consumed
            } else {
                kept.append(scalars[index])
                index += 1
            }
        }
        return String(String.UnicodeScalarView(kept))
    }

    private static func deduped(_ values: [String]) -> [String] {
        if values.count <= 1 { return values }
        if values.count <= 8 {
            var out: [String] = []
            out.reserveCapacity(values.count)
            for value in values where !out.contains(value) {
                out.append(value)
            }
            return out
        }
        var seen: Set<String> = []
        seen.reserveCapacity(values.count)
        return values.filter { seen.insert($0).inserted }
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x9FFF).contains(scalar.value)
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar)
    }

    private static let cjkRange = "\u{3400}-\u{9FFF}"

    private static let chunkPattern = try? NSRegularExpression(
        pattern: "[A-Za-z0-9_./:+-]{2,}|[\(cjkRange)]{2,}"
    )

    /// Identifiers such as `ECONNREFUSED` or `ZXQ_UNSEEN` must appear verbatim; a
    /// lookalike image may not stand in for them.
    private static let identifierPattern = try? NSRegularExpression(
        pattern: "[a-z][a-z0-9]*(?:_[a-z0-9]+)+|\\b[a-z]{1,5}\\d{2,}[a-z0-9]*\\b"
    )

    private static func matches(_ pattern: NSRegularExpression, in text: String) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return pattern.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    // MARK: - Database

    /// Appends lowercased UTF-8 bytes from a SQLite TEXT column directly into `arena`,
    /// avoiding Swift String allocation for ASCII and UTF-8 scalar ranges that are
    /// exhaustively verified invariant across all 1,114,112 Unicode scalars under `.lowercased()`.
    private static func appendLowercasedUTF8(
        from row: Row,
        atIndex columnIndex: Int,
        into arena: inout [UInt8]
    ) throws -> (offset: Int, length: Int) {
        let start = arena.count
        try row.withUnsafeData(atIndex: columnIndex) { data in
            guard let data, !data.isEmpty else { return }
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                let count = raw.count
                var hasASCIIUpper = false
                var needsUnicode = false
                var index = 0
                while index < count {
                    let b = base[index]
                    if b < 0x80 {
                        // Fast 8-byte SWAR check over ASCII runs.
                        if index + 8 <= count {
                            var word: UInt64 = 0
                            memcpy(&word, base + index, 8)
                            if (word & 0x8080_8080_8080_8080) == 0 {
                                // Check if any byte in `word` is in 0x41...0x5A ('A'...'Z').
                                let geA = word &+ 0x3F3F_3F3F_3F3F_3F3F
                                let gtZ = word &+ 0x2525_2525_2525_2525
                                if ((geA & ~gtZ) & 0x8080_8080_8080_8080) != 0 {
                                    hasASCIIUpper = true
                                }
                                index += 8
                                continue
                            }
                        }
                        if b >= 0x41 && b <= 0x5A { hasASCIIUpper = true }
                        index += 1
                    } else if b == 0xC2, index + 1 < count, (base[index + 1] & 0xC0) == 0x80 {
                        index += 2
                    } else if b == 0xC3,
                              index + 1 < count,
                              (base[index + 1] == 0x97 || (base[index + 1] >= 0xA0 && base[index + 1] <= 0xBF)) {
                        index += 2
                    } else if b == 0xC4,
                              index + 1 < count,
                              ((base[index + 1] >= 0x81 && base[index + 1] <= 0xB7 && (base[index + 1] & 1) == 1)
                                || (base[index + 1] >= 0xB8 && base[index + 1] <= 0xBE && (base[index + 1] & 1) == 0)) {
                        index += 2
                    } else if b == 0xC5,
                              index + 1 < count,
                              ((base[index + 1] >= 0x80 && base[index + 1] <= 0x88 && (base[index + 1] & 1) == 0)
                                || (base[index + 1] >= 0x8B && base[index + 1] <= 0xB7 && (base[index + 1] & 1) == 1)
                                || (base[index + 1] >= 0xBA && base[index + 1] <= 0xBE && (base[index + 1] & 1) == 0)) {
                        index += 2
                    } else if b == 0xCE,
                              index + 1 < count,
                              base[index + 1] >= 0xB1 && base[index + 1] <= 0xBF {
                        index += 2
                    } else if b == 0xCF,
                              index + 1 < count,
                              base[index + 1] >= 0x80 && base[index + 1] <= 0x8B {
                        index += 2
                    } else if b == 0xD0,
                              index + 1 < count,
                              base[index + 1] >= 0xB0 && base[index + 1] <= 0xBF {
                        index += 2
                    } else if b == 0xD1,
                              index + 1 < count,
                              base[index + 1] >= 0x80 && base[index + 1] <= 0x9F {
                        index += 2
                    } else if b == 0xE0,
                              index + 2 < count,
                              base[index + 1] >= 0xA0 && base[index + 1] <= 0xBF,
                              (base[index + 2] & 0xC0) == 0x80 {
                        index += 3
                    } else if b == 0xE1,
                              index + 2 < count,
                              (base[index + 1] & 0xC0) == 0x80,
                              (base[index + 2] & 0xC0) == 0x80 {
                        let b1 = base[index + 1]
                        let b2 = base[index + 2]
                        if (b1 == 0x83 && b2 >= 0x90)
                            || (b1 >= 0x84 && b1 <= 0x8D)
                            || (b1 >= 0x90 && b1 <= 0x9F) {
                            index += 3
                        } else {
                            needsUnicode = true
                            break
                        }
                    } else if b == 0xE2,
                              index + 2 < count,
                              (base[index + 1] & 0xC0) == 0x80,
                              (base[index + 2] & 0xC0) == 0x80 {
                        let b1 = base[index + 1]
                        let b2 = base[index + 2]
                        if b1 <= 0x83
                            || (b1 == 0x84 && (b2 <= 0xA5 || (b2 >= 0xA7 && b2 <= 0xA9) || (b2 >= 0xAC && b2 <= 0xB1) || b2 >= 0xB3))
                            || (b1 == 0x86 && b2 >= 0x90)
                            || (b1 >= 0x87 && b1 <= 0x91)
                            || (b1 >= 0x94 && b1 <= 0xAF) {
                            index += 3
                        } else {
                            needsUnicode = true
                            break
                        }
                    } else if ((b >= 0xE3 && b <= 0xE9) || b == 0xEB || b == 0xEC),
                              index + 2 < count,
                              (base[index + 1] & 0xC0) == 0x80,
                              (base[index + 2] & 0xC0) == 0x80 {
                        index += 3
                    } else if b == 0xEA,
                              index + 2 < count,
                              base[index + 1] >= 0xB0 && base[index + 1] <= 0xBF,
                              (base[index + 2] & 0xC0) == 0x80 {
                        index += 3
                    } else if b == 0xED,
                              index + 2 < count,
                              base[index + 1] >= 0x80 && base[index + 1] <= 0x9E,
                              (base[index + 2] & 0xC0) == 0x80 {
                        index += 3
                    } else if b == 0xEF,
                              index + 2 < count,
                              (base[index + 2] & 0xC0) == 0x80 {
                        let b1 = base[index + 1]
                        let b2 = base[index + 2]
                        if (b1 >= 0xA4 && b1 <= 0xAB)
                            || (b1 == 0xBC && (b2 <= 0xA0 || b2 >= 0xBB))
                            || (b1 == 0xBD && b2 <= 0xAF)
                            || (b1 == 0xBF && b2 >= 0xA0 && b2 <= 0xAE) {
                            index += 3
                        } else {
                            needsUnicode = true
                            break
                        }
                    } else if b == 0xF0,
                              index + 3 < count,
                              (base[index + 1] == 0x9F || (base[index + 1] >= 0xA0 && base[index + 1] <= 0xAF)),
                              (base[index + 2] & 0xC0) == 0x80,
                              (base[index + 3] & 0xC0) == 0x80 {
                        index += 4
                    } else {
                        needsUnicode = true
                        break
                    }
                }
                if !needsUnicode {
                    if !hasASCIIUpper {
                        arena.append(contentsOf: UnsafeBufferPointer(start: base, count: count))
                    } else {
                        arena.reserveCapacity(arena.count + count)
                        for i in 0..<count {
                            let b = base[i]
                            arena.append((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b)
                        }
                    }
                } else {
                    let lower = String(decoding: UnsafeBufferPointer(start: base, count: count), as: UTF8.self).lowercased()
                    arena.append(contentsOf: lower.utf8)
                }
            }
        }
        return (start, arena.count - start)
    }

    private static func streamDocuments(
        from cursor: RowCursor,
        expectedCount: Int,
        interval: DateInterval? = nil,
        indexedFlagColumn: Int? = nil
    ) throws -> (documents: [Document], textArena: [UInt8], indexedCount: Int) {
        var documents: [Document] = []
        var textArena: [UInt8] = []
        if expectedCount > 0 {
            documents.reserveCapacity(expectedCount)
            textArena.reserveCapacity(min(expectedCount * 2600, 32 * 1024 * 1024))
        }

        var rowIndex = 0
        var indexedCount = 0
        while let row = try cursor.next() {
            if rowIndex.isMultiple(of: 64) { try Task.checkCancellation() }
            rowIndex += 1

            let capturedAt: String? = row[2]
            if let interval {
                guard let capturedAt,
                      let date = PhotoWorkerStatus.parseTimestamp(capturedAt),
                      date >= interval.start && date < interval.end else { continue }
            }

            if let indexedFlagColumn, (row[indexedFlagColumn] as Int?) == 1 {
                indexedCount += 1
            }

            let (offset, length) = try appendLowercasedUTF8(from: row, atIndex: 3, into: &textArena)
            documents.append(
                Document(
                    assetID: row[0],
                    assetType: row[1],
                    capturedAt: capturedAt,
                    textOffset: offset,
                    textLength: length
                )
            )
        }
        return (documents, textArena, indexedCount)
    }

    private static func loadHydratedPhotos(
        _ db: Database,
        for assetIDs: [String]
    ) throws -> [String: IndexedPhoto] {
        guard !assetIDs.isEmpty else { return [:] }
        let uniqueIDs = deduped(assetIDs)
        var result: [String: IndexedPhoto] = [:]
        result.reserveCapacity(uniqueIDs.count)
        let annotationDecoder = JSONDecoder()

        let batchSize = 500
        var start = 0
        while start < uniqueIDs.count {
            let end = min(start + batchSize, uniqueIDs.count)
            let batch = Array(uniqueIDs[start..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            let sql = """
                SELECT
                    a.id,
                    COALESCE(d.asset_type, CASE WHEN json_extract(a.metadata_json, '$.media_type')='video' THEN 'video' ELSE 'other' END) AS asset_type,
                    COALESCE(d.short_caption, '') AS short_caption,
                    a.thumbnail_path,
                    a.file_path,
                    a.filename,
                    a.captured_at,
                    a.width,
                    a.height,
                    a.metadata_json,
                    j.model,
                    j.data_json
                FROM assets AS a
                LEFT JOIN search_docs AS d ON d.asset_id = a.id
                LEFT JOIN artifacts AS j
                    ON j.asset_id = a.id
                    AND j.kind = 'annotation'
                    AND j.is_active = 1
                    AND j.input_sha256 = a.sha256
                WHERE a.id IN (\(placeholders))
                """
            let cursor = try Row.fetchCursor(db, sql: sql, arguments: StatementArguments(batch))
            while let row = try cursor.next() {
                let assetID: String = row[0]
                guard result[assetID] == nil else { continue }
                let assetType: String = row[1]
                let metadataJSON: String = row[9]
                let durationSeconds: Double? = assetType == "video"
                    ? IndexedPhoto.videoDuration(from: metadataJSON)
                    : nil
                let locationDisplayName = IndexedPhoto.locationDisplayName(from: metadataJSON)
                let annotation: PhotoAnnotation? = try row.withUnsafeData(atIndex: 11) { data in
                    guard let data else { return nil }
                    return PhotoAnnotation.decode(data: data, using: annotationDecoder)
                }
                result[assetID] = IndexedPhoto(
                    id: assetID,
                    thumbnailPath: row[3],
                    filePath: row[4],
                    filename: row[5],
                    capturedAt: row[6],
                    width: row[7],
                    height: row[8],
                    assetType: assetType,
                    shortCaption: row[2],
                    model: row[10],
                    annotation: annotation,
                    durationSeconds: durationSeconds,
                    locationDisplayName: locationDisplayName
                )
            }
            start = end
        }
        return result
    }

    private static func databaseHasFTS(_ db: Database) throws -> Bool {
        guard try Int.fetchOne(
            db,
            sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'search_fts'"
        ) != nil else { return false }
        let docsExist = try Int.fetchOne(db, sql: "SELECT 1 FROM search_docs LIMIT 1") != nil
        if !docsExist { return true }
        return try Int.fetchOne(db, sql: "SELECT 1 FROM search_fts LIMIT 1") != nil
    }

    private static func loadDocumentsFTS(
        _ db: Database,
        ftsQuery: String,
        section: PhotoSection,
        interval: DateInterval?
    ) throws -> (documents: [Document], textArena: [UInt8]) {
        var sql = """
            SELECT
                a.id AS asset_id,
                d.asset_type AS asset_type,
                a.captured_at,
                d.search_text AS search_text
            FROM (SELECT DISTINCT asset_id FROM search_fts WHERE search_fts MATCH ?) AS f
            JOIN assets AS a ON a.id = f.asset_id
            JOIN search_docs AS d ON d.asset_id = f.asset_id
            WHERE a.is_available = 1
            """
        var arguments: [DatabaseValueConvertible?] = [ftsQuery]
        if let assetType = section.assetType {
            sql += " AND d.asset_type = ?"
            arguments.append(assetType)
        }
        let cursor = try Row.fetchCursor(db, sql: sql, arguments: StatementArguments(arguments))
        let streamed = try streamDocuments(from: cursor, expectedCount: 0, interval: interval)
        return (streamed.documents, streamed.textArena)
    }

    private static func loadDocuments(
        _ db: Database,
        expectedCount: Int
    ) throws -> (documents: [Document], textArena: [UInt8], indexedCount: Int) {
        let sql = """
            SELECT
                a.id AS asset_id,
                COALESCE(d.asset_type, CASE WHEN json_extract(a.metadata_json, '$.media_type')='video' THEN 'video' ELSE 'other' END) AS asset_type,
                a.captured_at,
                COALESCE(d.search_text, '') AS search_text,
                CASE WHEN d.asset_id IS NOT NULL THEN 1 ELSE 0 END AS is_indexed
            FROM assets AS a
            LEFT JOIN search_docs AS d ON d.asset_id = a.id
            WHERE a.is_available = 1
            """
        let cursor = try Row.fetchCursor(db, sql: sql)
        return try streamDocuments(from: cursor, expectedCount: expectedCount, indexedFlagColumn: 4)
    }

    static func loadStats(_ db: Database) throws -> PhotoLibraryStats {
        let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE is_available = 1") ?? 0
        let indexed = try Int.fetchOne(
            db,
            sql: """
                SELECT COUNT(*) FROM search_docs AS d
                JOIN assets AS a ON a.id = d.asset_id
                WHERE a.is_available = 1
                """
        ) ?? 0
        let failed = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM processing_skips") ?? 0
        return PhotoLibraryStats(total: total, indexed: indexed, failed: failed)
    }
}
