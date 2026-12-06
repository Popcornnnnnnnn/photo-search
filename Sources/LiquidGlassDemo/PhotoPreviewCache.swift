import AppKit
import CryptoKit
import Foundation
import GRDB
import Photos

/// Bounded on-demand JPEG preview cache populated from the local Apple Photos
/// library when synced assets do not carry pre-exported files from another Mac.
enum PhotoPreviewCache {
    static let defaultMaxBytes = 500 * 1024 * 1024

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/PhotoSearch/preview-cache", isDirectory: true)
    }

    static func safeFilename(for assetID: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        if !assetID.isEmpty,
           !assetID.hasPrefix("."),
           assetID.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return "\(assetID).jpg"
        }
        let digest = SHA256.hash(data: Data(assetID.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "asset-\(hex).jpg"
    }

    static func cacheFileURL(for assetID: String, cacheDirectory: URL = defaultDirectory) -> URL {
        cacheDirectory.appendingPathComponent(safeFilename(for: assetID))
    }

    static func cachedPath(for assetID: String, cacheDirectory: URL = defaultDirectory) -> String? {
        let url = cacheFileURL(for: assetID, cacheDirectory: cacheDirectory)
        return FileManager.default.fileExists(atPath: url.path) ? url.path : nil
    }

    static func resolvedPath(
        assetID: String,
        storedPath: String,
        cacheDirectory: URL = defaultDirectory
    ) -> String? {
        if !storedPath.isEmpty, FileManager.default.fileExists(atPath: storedPath) {
            return storedPath
        }
        return cachedPath(for: assetID, cacheDirectory: cacheDirectory)
    }

    static func ensurePreview(
        assetID: String,
        storedPath: String,
        sourceIdentifier: String?,
        maxPixelSize: Int = 1200,
        cacheDirectory: URL = defaultDirectory,
        maxBytes: Int = defaultMaxBytes
    ) async -> String? {
        if let existing = resolvedPath(assetID: assetID, storedPath: storedPath, cacheDirectory: cacheDirectory) {
            return existing
        }
        guard let sourceIdentifier, !sourceIdentifier.isEmpty else { return nil }
        return try? await photoSearchBackground(priority: .utility) {
            fetchAndCachePreviewSync(
                assetID: assetID,
                sourceIdentifier: sourceIdentifier,
                maxPixelSize: maxPixelSize,
                cacheDirectory: cacheDirectory,
                maxBytes: maxBytes
            )
        }
    }

    static func ensurePreviews(
        forAssetIDs assetIDs: [String],
        databasePath: String = PhotoSearchDatabase.path,
        maxPixelSize: Int = 1200,
        cacheDirectory: URL = defaultDirectory,
        maxBytes: Int = defaultMaxBytes
    ) async -> [String: String] {
        let unique = Array(Set(assetIDs.filter { !$0.isEmpty }))
        guard !unique.isEmpty else { return [:] }

        var resolved: [String: String] = [:]
        var missing: [String] = []
        for id in unique {
            if let cached = cachedPath(for: id, cacheDirectory: cacheDirectory) {
                resolved[id] = cached
            } else {
                missing.append(id)
            }
        }
        guard !missing.isEmpty else { return resolved }

        let missingIDs = missing
        let identifiers: [String: String] = (try? await photoSearchBackground(priority: .utility) {
            try PhotoSearchDatabase.read(at: databasePath) { db in
                let placeholders = Array(repeating: "?", count: missingIDs.count).joined(separator: ", ")
                let sql = """
                    SELECT id, source_identifier FROM assets
                    WHERE id IN (\(placeholders))
                      AND is_available = 1
                      AND source_kind IN ('apple-photos', 'apple-photos-full', 'apple-photos-benchmark')
                      AND source_identifier != ''
                    """
                let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(missingIDs))
                var map: [String: String] = [:]
                for row in rows {
                    let id: String = row["id"]
                    let sid: String = row["source_identifier"]
                    map[id] = sid
                }
                return map
            }
        }) ?? [:]

        let pending = missing.compactMap { id -> (String, String)? in
            guard let sid = identifiers[id] else { return nil }
            return (id, sid)
        }
        guard !pending.isEmpty else { return resolved }

        await withTaskGroup(of: (String, String?).self) { group in
            var index = 0
            let limit = min(6, pending.count)
            while index < limit {
                let (id, sid) = pending[index]
                index += 1
                group.addTask {
                    let path = await ensurePreview(
                        assetID: id,
                        storedPath: "",
                        sourceIdentifier: sid,
                        maxPixelSize: maxPixelSize,
                        cacheDirectory: cacheDirectory,
                        maxBytes: maxBytes
                    )
                    return (id, path)
                }
            }
            while let (id, path) = await group.next() {
                if let path {
                    resolved[id] = path
                }
                if index < pending.count {
                    let (nextID, nextSID) = pending[index]
                    index += 1
                    group.addTask {
                        let nextPath = await ensurePreview(
                            assetID: nextID,
                            storedPath: "",
                            sourceIdentifier: nextSID,
                            maxPixelSize: maxPixelSize,
                            cacheDirectory: cacheDirectory,
                            maxBytes: maxBytes
                        )
                        return (nextID, nextPath)
                    }
                }
            }
        }
        return resolved
    }

    static func pruneIfNeeded(in cacheDirectory: URL, maxBytes: Int = defaultMaxBytes) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: Array(keys)) else {
            return
        }
        var entries: [(url: URL, size: Int, modified: Date)] = []
        var total = 0
        for url in urls where url.pathExtension.lowercased() == "jpg" {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            let size = values.fileSize ?? 0
            let modified = values.contentModificationDate ?? .distantPast
            entries.append((url, size, modified))
            total += size
        }
        guard total > maxBytes else { return }
        entries.sort { $0.modified < $1.modified }
        for entry in entries {
            guard total > maxBytes else { break }
            if (try? fm.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
    }

    private final class ImageBox: @unchecked Sendable {
        var image: NSImage?
    }

    nonisolated private static func fetchAndCachePreviewSync(
        assetID: String,
        sourceIdentifier: String,
        maxPixelSize: Int,
        cacheDirectory: URL,
        maxBytes: Int
    ) -> String? {
        if let existing = cachedPath(for: assetID, cacheDirectory: cacheDirectory) {
            return existing
        }
        guard !sourceIdentifier.isEmpty else { return nil }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [sourceIdentifier], options: nil).firstObject else {
            return nil
        }

        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        options.isSynchronous = true
        options.version = .current

        let box = ImageBox()
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: maxPixelSize, height: maxPixelSize),
            contentMode: .aspectFit,
            options: options
        ) { image, _ in
            box.image = image
        }

        guard let image = box.image,
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.84]) else {
            return nil
        }

        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let destination = cacheFileURL(for: assetID, cacheDirectory: cacheDirectory)
            try jpeg.write(to: destination, options: .atomic)
            pruneIfNeeded(in: cacheDirectory, maxBytes: maxBytes)
            return destination.path
        } catch {
            return nil
        }
    }
}
