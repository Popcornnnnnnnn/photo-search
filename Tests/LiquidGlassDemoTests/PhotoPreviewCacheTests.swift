import Foundation
import Testing
@testable import LiquidGlassDemo

@Suite struct PhotoPreviewCacheTests {
    @Test func resolvedPathPrefersStoredThenCachedAndHandlesUnsafeIDs() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-preview-cache-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stored = dir.appendingPathComponent("stored.jpg")
        try Data("stored".utf8).write(to: stored)
        let cached = PhotoPreviewCache.cacheFileURL(for: "photos-abc", cacheDirectory: dir)
        try Data("cached".utf8).write(to: cached)

        #expect(
            PhotoPreviewCache.resolvedPath(
                assetID: "photos-abc",
                storedPath: stored.path,
                cacheDirectory: dir
            ) == stored.path
        )
        #expect(
            PhotoPreviewCache.resolvedPath(
                assetID: "photos-abc",
                storedPath: "/nonexistent/missing.jpg",
                cacheDirectory: dir
            ) == cached.path
        )
        #expect(
            PhotoPreviewCache.resolvedPath(
                assetID: "photos-missing",
                storedPath: "",
                cacheDirectory: dir
            ) == nil
        )

        let unsafeName = PhotoPreviewCache.safeFilename(for: "../evil/path")
        #expect(!unsafeName.contains("/"))
        #expect(!unsafeName.contains(".."))
        #expect(unsafeName.hasSuffix(".jpg"))
    }

    @Test func pruneIfNeededEvictsOldestFilesBeyondByteBudget() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photo-preview-prune-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let oldURL = PhotoPreviewCache.cacheFileURL(for: "photos-old", cacheDirectory: dir)
        let newURL = PhotoPreviewCache.cacheFileURL(for: "photos-new", cacheDirectory: dir)
        try Data(repeating: 0x41, count: 600).write(to: oldURL)
        try Data(repeating: 0x42, count: 600).write(to: newURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000)],
            ofItemAtPath: oldURL.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2_000)],
            ofItemAtPath: newURL.path
        )

        PhotoPreviewCache.pruneIfNeeded(in: dir, maxBytes: 800)

        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(FileManager.default.fileExists(atPath: newURL.path))
    }
}
