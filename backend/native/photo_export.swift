import AVFoundation
import AppKit
import CoreLocation
import CryptoKit
import Foundation
import Photos

struct ExportRecord: Codable {
    let id: String
    let localIdentifier: String
    let cloudIdentifier: String?
    let path: String
    let filename: String
    let capturedAt: String?
    let width: Int
    let height: Int
    let favorite: Bool
    let mediaSubtypes: UInt
    let modifiedAt: String?
    let thumbnailPath: String?
    let mediaType: String?
    let duration: Double?
    let latitude: Double?
    let longitude: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case localIdentifier = "local_identifier"
        case cloudIdentifier = "cloud_identifier"
        case path
        case filename
        case capturedAt = "captured_at"
        case width
        case height
        case favorite
        case mediaSubtypes = "media_subtypes"
        case modifiedAt = "modified_at"
        case thumbnailPath = "thumbnail_path"
        case mediaType = "media_type"
        case duration
        case latitude
        case longitude
    }
}

struct GeocodeCellInput: Decodable {
    let key: String
    let latitude: Double
    let longitude: Double
}

func validCoordinate(for asset: PHAsset) -> (latitude: Double, longitude: Double)? {
    guard let location = asset.location else { return nil }
    let coord = location.coordinate
    guard CLLocationCoordinate2DIsValid(coord),
          coord.latitude.isFinite, coord.longitude.isFinite else { return nil }
    if abs(coord.latitude) < 1e-6 && abs(coord.longitude) < 1e-6 { return nil }
    return (coord.latitude, coord.longitude)
}

func batchExportLocations(for localIdentifiers: [String]) -> (locations: [String: [String: Double]], checked: Int) {
    var locations: [String: [String: Double]] = [:]
    let unique = Array(Set(localIdentifiers.filter { !$0.isEmpty }))
    var checked = 0
    for start in stride(from: 0, to: unique.count, by: 1000) {
        let end = min(start + 1000, unique.count)
        let chunk = Array(unique[start..<end])
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: chunk, options: nil)
        fetched.enumerateObjects { asset, _, _ in
            checked += 1
            if let coord = validCoordinate(for: asset) {
                locations[asset.localIdentifier] = [
                    "latitude": coord.latitude,
                    "longitude": coord.longitude,
                ]
            }
        }
    }
    return (locations, checked)
}

func reverseGeocodeBatch(
    cells: [GeocodeCellInput],
    delayMs: Int
) async -> (results: [String: [String: Any]], stoppedReason: String?) {
    let geocoder = CLGeocoder()
    let zhLocale = Locale(identifier: "zh_CN")
    var results: [String: [String: Any]] = [:]
    var stoppedReason: String? = nil

    for (index, cell) in cells.enumerated() {
        if index > 0 && delayMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        }
        let loc = CLLocation(latitude: cell.latitude, longitude: cell.longitude)
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(loc, preferredLocale: zhLocale)
            if let pm = placemarks.first {
                results[cell.key] = [
                    "country": pm.country ?? "",
                    "iso_country_code": pm.isoCountryCode ?? "",
                    "admin_area": pm.administrativeArea ?? "",
                    "sub_admin_area": pm.subAdministrativeArea ?? "",
                    "city": pm.locality ?? "",
                    "district": pm.subLocality ?? "",
                    "thoroughfare": pm.thoroughfare ?? "",
                    "place_name": pm.name ?? "",
                    "areas_of_interest": pm.areasOfInterest ?? [],
                    "ocean": pm.ocean ?? "",
                    "inland_water": pm.inlandWater ?? "",
                ]
            } else {
                results[cell.key] = ["empty": true]
            }
        } catch let clError as CLError {
            if clError.code == .geocodeFoundNoResult || clError.code == .geocodeFoundPartialResult {
                results[cell.key] = ["empty": true]
                continue
            }
            // Network or throttling error: stop cleanly and return partial progress.
            stoppedReason = "cl_error_\(clError.code.rawValue): \(clError.localizedDescription)"
            break
        } catch {
            stoppedReason = error.localizedDescription
            break
        }
    }
    return (results, stoppedReason)
}

enum ExportError: Error, CustomStringConvertible {
    case usage
    case unauthorized(PHAuthorizationStatus)
    case imageUnavailable(String)
    case encodingFailed(String)

    var description: String {
        switch self {
        case .usage:
            return "usage: photo-export --output DIR [--limit N] [--strategy recent|benchmark|all]"
        case .unauthorized(let status):
            return "Photos access was not granted (status: \(status.rawValue))"
        case .imageUnavailable(let identifier):
            return "Unable to load image for \(identifier)"
        case .encodingFailed(let identifier):
            return "Unable to encode image for \(identifier)"
        }
    }
}

func evenlySpacedIndices(count: Int, limit: Int) -> [Int] {
    guard count > 0, limit > 0 else { return [] }
    if limit >= count { return Array(0..<count) }
    if limit == 1 { return [0] }
    return (0..<limit).map { Int((Double($0) * Double(count - 1) / Double(limit - 1)).rounded()) }
}

func argument(_ name: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: name), index + 1 < CommandLine.arguments.count else {
        return nil
    }
    return CommandLine.arguments[index + 1]
}

func stableID(_ value: String) -> String {
    let digest = SHA256.hash(data: Data(value.utf8))
    return "photos-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
}

func batchCloudIdentifiers(for localIdentifiers: [String]) -> (mappings: [String: String], missing: [String]) {
    var mappings: [String: String] = [:]
    var missing: [String] = []
    let unique = Array(Set(localIdentifiers.filter { !$0.isEmpty }))
    let library = PHPhotoLibrary.shared()
    for start in stride(from: 0, to: unique.count, by: 1000) {
        let end = min(start + 1000, unique.count)
        let chunk = Array(unique[start..<end])
        let results = library.cloudIdentifierMappings(forLocalIdentifiers: chunk)
        for localID in chunk {
            switch results[localID] {
            case .success(let cloudID):
                mappings[localID] = cloudID.stringValue
            default:
                missing.append(localID)
            }
        }
    }
    return (mappings, missing)
}

func batchLocalIdentifiers(for cloudIdentifiers: [String]) -> (mappings: [String: String], missing: [String]) {
    var mappings: [String: String] = [:]
    var missing: [String] = []
    let unique = Array(Set(cloudIdentifiers.filter { !$0.isEmpty }))
    let library = PHPhotoLibrary.shared()
    for start in stride(from: 0, to: unique.count, by: 1000) {
        let end = min(start + 1000, unique.count)
        let chunk = Array(unique[start..<end])
        let cloudObjects = chunk.map { PHCloudIdentifier(stringValue: $0) }
        let results = library.localIdentifierMappings(for: cloudObjects)
        for (rawCloudID, cloudObj) in zip(chunk, cloudObjects) {
            switch results[cloudObj] {
            case .success(let localID):
                mappings[rawCloudID] = localID
            default:
                missing.append(rawCloudID)
            }
        }
    }
    return (mappings, missing)
}

func jpegData(_ image: NSImage, identifier: String) throws -> Data {
    guard
        let tiff = image.tiffRepresentation,
        let bitmap = NSBitmapImageRep(data: tiff),
        let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.88])
    else {
        throw ExportError.encodingFailed(identifier)
    }
    return data
}

func requestPreview(asset: PHAsset, manager: PHImageManager) throws -> NSImage {
    let options = PHImageRequestOptions()
    options.deliveryMode = .highQualityFormat
    options.resizeMode = .exact
    options.isNetworkAccessAllowed = true
    options.isSynchronous = true
    options.version = .current
    var result: NSImage?
    manager.requestImage(
        for: asset,
        targetSize: CGSize(width: 1600, height: 1600),
        contentMode: .aspectFit,
        options: options
    ) { image, _ in
        result = image
    }
    guard let result else {
        throw ExportError.imageUnavailable(asset.localIdentifier)
    }
    return result
}

func exportSession(
    for asset: PHAsset,
    manager: PHImageManager,
    options: PHVideoRequestOptions,
    preset: String
) async -> (AVAssetExportSession?, Error?) {
    await withCheckedContinuation { continuation in
        manager.requestExportSession(forVideo: asset, options: options, exportPreset: preset) { session, info in
            let error = info?[PHImageErrorKey] as? Error
            continuation.resume(returning: (session, error))
        }
    }
}

func requestReadOnlyAVAsset(
    for asset: PHAsset,
    manager: PHImageManager,
    options: PHVideoRequestOptions
) async -> (AVAsset?, Error?) {
    await withCheckedContinuation { continuation in
        manager.requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
            let error = info?[PHImageErrorKey] as? Error
            continuation.resume(returning: (avAsset, error))
        }
    }
}

func safeVideoExtension(from pathExtension: String) -> String {
    let lower = pathExtension.lowercased()
    guard !lower.isEmpty,
          lower.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
        return "mov"
    }
    return lower
}

func exportVideo(asset: PHAsset, manager: PHImageManager, outputDirectory: URL) async throws -> URL {
    let options = PHVideoRequestOptions()
    options.version = .current
    options.deliveryMode = .highQualityFormat
    options.isNetworkAccessAllowed = true

    let presets = [
        AVAssetExportPresetPassthrough,
        AVAssetExportPresetHighestQuality,
        AVAssetExportPreset1280x720,
    ]
    let outputFormats: [(fileType: AVFileType, ext: String)] = [
        (.mov, "mov"),
        (.mp4, "mp4"),
    ]

    var lastError: Error?

    for preset in presets {
        let (session, requestError) = await exportSession(
            for: asset,
            manager: manager,
            options: options,
            preset: preset
        )
        if let requestError {
            lastError = requestError
        }
        guard let session else { continue }

        for format in outputFormats where session.supportedFileTypes.contains(format.fileType) {
            let destination = outputDirectory.appendingPathComponent("video.\(format.ext)")
            let temporary = outputDirectory.appendingPathComponent("video.tmp.\(format.ext)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try? FileManager.default.removeItem(at: temporary)

            do {
                try await session.export(to: temporary, as: format.fileType)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: temporary, to: destination)
                return destination
            } catch {
                lastError = error
            }
        }
    }

    // Only fall back to copying if PhotoKit resolves the current version to a
    // standalone readable file (never bypass edits on an unrendered AVComposition).
    let (avAsset, avError) = await requestReadOnlyAVAsset(for: asset, manager: manager, options: options)
    if let avError {
        lastError = lastError ?? avError
    }
    if let urlAsset = avAsset as? AVURLAsset {
        let ext = safeVideoExtension(from: urlAsset.url.pathExtension)
        let destination = outputDirectory.appendingPathComponent("video.\(ext)")
        let temporary = outputDirectory.appendingPathComponent("video.tmp.\(ext)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try? FileManager.default.removeItem(at: temporary)

        do {
            try FileManager.default.copyItem(at: urlAsset.url, to: temporary)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
            return destination
        } catch {
            lastError = lastError ?? error
        }
    }

    throw lastError ?? ExportError.imageUnavailable(asset.localIdentifier)
}

@main
struct PhotoExporter {
    static func main() async {
        do {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            guard let outputValue = argument("--output") else { throw ExportError.usage }
            let limit = max(1, Int(argument("--limit") ?? "12") ?? 12)
            let strategy = argument("--strategy") ?? "recent"
            let output = URL(fileURLWithPath: outputValue, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

            if let geocodePath = argument("--reverse-geocode") {
                let raw = try Data(contentsOf: URL(fileURLWithPath: geocodePath))
                let cells = try JSONDecoder().decode([GeocodeCellInput].self, from: raw)
                let delayMs = max(0, Int(argument("--delay-ms") ?? "1250") ?? 1250)
                let (results, stoppedReason) = await reverseGeocodeBatch(cells: cells, delayMs: delayMs)
                var payload: [String: Any] = [
                    "results": results,
                    "requested": cells.count,
                    "resolved": results.count,
                ]
                if let stoppedReason {
                    payload["stopped_reason"] = stoppedReason
                }
                let data = try JSONSerialization.data(withJSONObject: payload)
                try data.write(to: output.appendingPathComponent("result.json"), options: .atomic)
                return
            }

            let existingStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            let noPrompt = CommandLine.arguments.contains("--no-prompt")
            let authorize = CommandLine.arguments.contains("--authorize")
            let status = authorize || (existingStatus == .notDetermined && !noPrompt)
                ? await PHPhotoLibrary.requestAuthorization(for: .readWrite) : existingStatus
            guard status == .authorized || status == .limited else {
                throw ExportError.unauthorized(status)
            }

            if authorize {
                let payload = ["authorized": true, "limited": status == .limited]
                let data = try JSONSerialization.data(withJSONObject: payload)
                try data.write(to: output.appendingPathComponent("result.json"), options: .atomic)
                return
            }

            if let inputPath = argument("--map-cloud-ids") {
                let raw = try Data(contentsOf: URL(fileURLWithPath: inputPath))
                let localIDs = try JSONDecoder().decode([String].self, from: raw)
                let (mappings, missing) = batchCloudIdentifiers(for: localIDs)
                let payload: [String: Any] = ["mappings": mappings, "missing": missing]
                let data = try JSONSerialization.data(withJSONObject: payload)
                try data.write(to: output.appendingPathComponent("result.json"), options: .atomic)
                return
            }

            if let inputPath = argument("--resolve-cloud-ids") {
                let raw = try Data(contentsOf: URL(fileURLWithPath: inputPath))
                let cloudIDs = try JSONDecoder().decode([String].self, from: raw)
                let (mappings, missing) = batchLocalIdentifiers(for: cloudIDs)
                let payload: [String: Any] = ["mappings": mappings, "missing": missing]
                let data = try JSONSerialization.data(withJSONObject: payload)
                try data.write(to: output.appendingPathComponent("result.json"), options: .atomic)
                return
            }

            if let inputPath = argument("--export-locations") {
                let raw = try Data(contentsOf: URL(fileURLWithPath: inputPath))
                let localIDs = try JSONDecoder().decode([String].self, from: raw)
                let (locations, checked) = batchExportLocations(for: localIDs)
                let payload: [String: Any] = [
                    "locations": locations,
                    "requested": localIDs.count,
                    "checked": checked,
                    "with_location": locations.count,
                ]
                let data = try JSONSerialization.data(withJSONObject: payload)
                try data.write(to: output.appendingPathComponent("result.json"), options: .atomic)
                return
            }

            // Full-library scans only keep a preview. Export a video on demand
            // into the caller's temporary directory when it needs indexing.
            if let identifier = argument("--video-id") {
                let matches = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
                guard let asset = matches.firstObject, asset.mediaType == .video else {
                    throw ExportError.imageUnavailable(identifier)
                }
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let modifiedAt = asset.modificationDate.map { iso.string(from: $0) } ?? ""
                guard let expected = argument("--expected-modified-at"), expected == modifiedAt else {
                    throw ExportError.imageUnavailable(identifier)
                }
                let destination = try await exportVideo(asset: asset, manager: PHImageManager.default(), outputDirectory: output)
                let current = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
                guard let current,
                      (current.modificationDate.map { iso.string(from: $0) } ?? "") == expected else {
                    try? FileManager.default.removeItem(at: destination)
                    throw ExportError.imageUnavailable(identifier)
                }
                let data = try JSONSerialization.data(withJSONObject: ["video": destination.path])
                try data.write(to: output.appendingPathComponent("result.json"), options: .atomic)
                return
            }

            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            if strategy == "recent" { options.fetchLimit = limit }
            options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
            if argument("--media-type") == "video" {
                options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
            }
            let assets = PHAsset.fetchAssets(with: options)
            var selected: [PHAsset] = []
            var selectedIDs = Set<String>()

            func appendAsset(_ asset: PHAsset) {
                if selected.count < limit && selectedIDs.insert(asset.localIdentifier).inserted {
                    selected.append(asset)
                }
            }

            if strategy == "benchmark" {
                let screenshotTarget = min(25, max(1, limit / 4))
                let generalTarget = max(0, limit - screenshotTarget)
                for index in evenlySpacedIndices(count: assets.count, limit: generalTarget) {
                    appendAsset(assets.object(at: index))
                }

                let screenshotOptions = PHFetchOptions()
                screenshotOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                screenshotOptions.predicate = NSPredicate(
                    format: "(mediaSubtype & %d) != 0",
                    PHAssetMediaSubtype.photoScreenshot.rawValue
                )
                let screenshots = PHAsset.fetchAssets(with: .image, options: screenshotOptions)
                for index in evenlySpacedIndices(count: screenshots.count, limit: screenshotTarget) {
                    appendAsset(screenshots.object(at: index))
                }
                var fillIndex = 0
                while selected.count < limit && fillIndex < assets.count {
                    appendAsset(assets.object(at: fillIndex))
                    fillIndex += 1
                }
            } else if strategy == "all" {
                assets.enumerateObjects { asset, _, _ in appendAsset(asset) }
            } else {
                assets.enumerateObjects { asset, _, stop in
                    appendAsset(asset)
                    if selected.count >= limit { stop.pointee = true }
                }
            }

            let manager = PHImageManager.default()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let manifest = output.appendingPathComponent("manifest.jsonl")
            var previous: [String: ExportRecord] = [:]
            if let old = try? String(contentsOf: manifest, encoding: .utf8) {
                for line in old.split(separator: "\n") {
                    if let record = try? JSONDecoder().decode(ExportRecord.self, from: Data(line.utf8)) {
                        previous[record.id] = record
                    }
                }
            }
            var lines: [String] = []
            var failures = 0
            var failedIDs: [String] = []
            var regenerated = 0
            let outputDir = output.resolvingSymlinksInPath().standardizedFileURL
            let (cloudMap, _) = batchCloudIdentifiers(for: selected.map(\.localIdentifier))

            for asset in selected {
                do {
                    let id = stableID(asset.localIdentifier)
                    let modifiedAt = asset.modificationDate.map { iso.string(from: $0) }
                    let old = previous[id]
                    let isVideo = asset.mediaType == .video
                    let oldURL = old.map { URL(fileURLWithPath: isVideo ? ($0.thumbnailPath ?? $0.path) : $0.path) }
                    let oldDate = oldURL.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
                    let legacyUnchanged = old?.modifiedAt == nil
                        && (asset.modificationDate.map { $0 <= (oldDate ?? .distantPast) } ?? true)
                    let sameKindAndSize = (old?.mediaType ?? "image") == (isVideo ? "video" : "image")
                        && old?.width == asset.pixelWidth && old?.height == asset.pixelHeight
                    let oldRegularFile = oldURL.map { url in
                        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        return values?.isRegularFile == true && values?.isSymbolicLink != true
                    } == true
                    let reusable = old != nil && sameKindAndSize && oldRegularFile
                        && (old?.modifiedAt == modifiedAt || legacyUnchanged)
                    let version = stableID(modifiedAt ?? asset.creationDate.map { iso.string(from: $0) } ?? "original")
                    let filename = id + "-" + version.suffix(12) + ".jpg"
                    var destination = reusable ? oldURL! : output.appendingPathComponent(filename)
                    if !reusable {
                        let image = try requestPreview(asset: asset, manager: manager)
                        let data = try jpegData(image, identifier: asset.localIdentifier)
                        if let oldURL, oldRegularFile, sameKindAndSize,
                           oldURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == outputDir,
                           oldURL.pathExtension.lowercased() == "jpg",
                           (try? Data(contentsOf: oldURL)) == data {
                            destination = oldURL
                        } else {
                            try data.write(to: destination, options: .atomic)
                            regenerated += 1
                        }
                    }
                    let thumbnail = destination
                    let coord = validCoordinate(for: asset)
                    let record = ExportRecord(
                        id: id,
                        localIdentifier: asset.localIdentifier,
                        cloudIdentifier: cloudMap[asset.localIdentifier],
                        path: destination.path,
                        filename: id + (isVideo ? ".mov" : ".jpg"),
                        capturedAt: asset.creationDate.map { iso.string(from: $0) },
                        width: asset.pixelWidth,
                        height: asset.pixelHeight,
                        favorite: asset.isFavorite,
                        mediaSubtypes: asset.mediaSubtypes.rawValue,
                        modifiedAt: modifiedAt,
                        thumbnailPath: thumbnail.path,
                        mediaType: isVideo ? "video" : "image",
                        duration: isVideo ? asset.duration : nil,
                        latitude: coord?.latitude,
                        longitude: coord?.longitude
                    )
                    let encoded = try encoder.encode(record)
                    lines.append(String(decoding: encoded, as: UTF8.self))
                } catch {
                    failures += 1
                    failedIDs.append(stableID(asset.localIdentifier))
                    FileHandle.standardError.write(Data("export error: \(error)\n".utf8))
                }
            }

            try (lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n"))
                .write(to: manifest, atomically: true, encoding: .utf8)
            let result = output.appendingPathComponent("result.json")
            let payload: [String: Any] = [
                "exported": lines.count, "failed": failures, "regenerated": regenerated,
                "strategy": strategy, "library_assets": assets.count,
                "library_images": selected.filter { $0.mediaType == .image }.count,
                "library_videos": selected.filter { $0.mediaType == .video }.count,
                "manifest": manifest.path,
                "full_snapshot": strategy == "all" && argument("--media-type") == nil && status == .authorized && selected.count == assets.count,
                "present_ids": selected.map { stableID($0.localIdentifier) }, "failed_ids": failedIDs
            ]
            let resultJSON = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            try resultJSON.write(to: result, atomically: true, encoding: .utf8)
            print(resultJSON)
        } catch {
            if let output = argument("--output"),
               let data = try? JSONSerialization.data(withJSONObject: ["error": String(describing: error)]) {
                try? data.write(to: URL(fileURLWithPath: output).appendingPathComponent("result.json"), options: .atomic)
            }
            FileHandle.standardError.write(Data("photo-export: \(error)\n".utf8))
            Foundation.exit(1)
        }
    }
}
