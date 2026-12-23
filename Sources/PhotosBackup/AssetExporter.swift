import CryptoKit
import Foundation
import Photos
import PhotosBackupCore

/// Core's, under the name the app and its tests have always used.
typealias PickedFile = PhotosBackupCore.PickedFile

struct ExportedAsset {
    let assetID: String
    let url: URL
    let filename: String
    let size: Int64
    /// Which version of the asset this file is; nil when Photos gave no
    /// modification date.
    let stamp: EditStamp?
}

struct ExportError: LocalizedError {
    let errorDescription: String?
}

/// Writes the bytes Photos holds for each asset into a staging folder for
/// gpmc. Originals still in iCloud ("Optimize Mac Storage") are downloaded.
@MainActor
struct AssetExporter {
    /// A lookup by identifier with default options leaves out some of what
    /// was asked for. Albums hand out the burst frames someone filed in them
    /// one by one, but default options drop every frame but a burst's pick
    /// (2026-10-27: 195 such frames failed every run as "No longer in the
    /// Photos library"). Choose Photos hands out photos from the Hidden album
    /// once it is unlocked, and default options drop hidden ones (2026-10-28:
    /// all 62 picks from it failed the same way). Hidden photos are looked up
    /// for picks alone: an album's batch was listed at the start of a pass,
    /// and a photo hidden since then must still stay behind.
    static func lookup(includingHidden: Bool) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = includingHidden
        return options
    }

    /// - Parameters:
    ///   - shouldStop: checked before each asset, with its size when that is
    ///     known before the export (see expectedSize); an export in progress
    ///     (an iCloud download) cannot be interrupted.
    ///   - started: called with each asset's upload filename before its export.
    ///   - finished: called with each asset's result as soon as it has one.
    ///   - includingHidden: the owner picked these assets themselves.
    ///   - pickedFiles: files the picker handed over for picks PhotoKit
    ///     cannot see (PickedFile), used only when the lookup misses.
    func export(_ assetIDs: [String], includingHidden: Bool = false, pickedFiles: [String: URL] = [:], into directory: URL,
                shouldStop: (_ upcoming: Int64?) -> Bool,
                started: (String, String) -> Void,
                finished: (String, Result<ExportedAsset, Error>) -> Void) async {
        var assets: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: Self.lookup(includingHidden: includingHidden))
            .enumerateObjects { asset, _, _ in assets[asset.localIdentifier] = asset }

        for (index, id) in assetIDs.enumerated() {
            let resources = assets[id].map { PHAssetResource.assetResources(for: $0) } ?? []
            let resource = assets[id].flatMap { Self.rendition(of: $0, in: resources) }
            let upcoming = assets[id] == nil ? pickedFiles[id].flatMap(Self.fileSize) : resource.flatMap(Self.expectedSize)
            if shouldStop(upcoming) { return }
            guard let asset = assets[id] else {
                if let file = pickedFiles[id] {
                    let captured = await PickedFile.capturedDate(of: file)
                    let name = PickedFile.uploadName(file.lastPathComponent, captured: captured)
                    started(id, name)
                    finished(id, Self.stage(file, as: id, named: name, captured: captured,
                                            in: directory.appendingPathComponent(String(index), isDirectory: true)))
                } else if includingHidden {
                    // A pick PhotoKit cannot see whose file the picker did
                    // not hand over: it is in the library, only hidden.
                    finished(id, .failure(ExportError(errorDescription: "Photos did not hand over this hidden item; choose it again")))
                } else {
                    finished(id, .failure(ExportError(errorDescription: "No longer in the Photos library")))
                }
                continue
            }
            guard let resource else {
                finished(id, .failure(ExportError(errorDescription: "Photos has no file for this item")))
                continue
            }
            let original = resources.first { $0.type == .photo || $0.type == .video }?.originalFilename
            let filename = ExportNaming.uploadFilename(original: original, rendition: resource.originalFilename)
            // Read before the export: an edit made while it runs then shows
            // up as newer than the stamp, and is picked up next time.
            let edited = Self.isEdited(resource)
            let modified = asset.modificationDate
            started(id, filename)
            let identity = edited ? await Self.editIdentity(in: resources) : nil
            let stamp = modified.map { EditStamp(modified: $0, edited: edited, editIdentity: identity) }
            do {
                // One folder per asset: two IMG_0001.JPG from different
                // cameras must not overwrite each other.
                let folder = directory.appendingPathComponent(String(index), isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent(filename)
                try await Self.write(resource, to: url)
                // gpmc sends the file's mtime as the item's timestamp, which
                // Google Photos falls back on when the file has no EXIF date
                // (screenshots, many videos).
                if let date = asset.creationDate {
                    try? FileManager.default.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: url.path)
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                finished(id, .success(ExportedAsset(assetID: id, url: url, filename: filename, size: size, stamp: stamp)))
            } catch {
                finished(id, .failure(ExportError(errorDescription: "Export failed: \(error.localizedDescription)")))
            }
        }
    }

    /// The identifiers among `assetIDs` that PhotoKit will not hand this app,
    /// even looking for hidden photos: on a Mac whose Hidden album is locked,
    /// every hidden one.
    static func unseen(_ assetIDs: [String]) -> [String] {
        var seen = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: lookup(includingHidden: true))
            .enumerateObjects { asset, _, _ in seen.insert(asset.localIdentifier) }
        return assetIDs.filter { !seen.contains($0) }
    }

    /// A picked file as the batch item for `id`: copied, not moved, so a
    /// retry still has it until Google confirms the upload. Its mtime is set
    /// to the capture time, as the PhotoKit path does with creationDate.
    static func stage(_ file: URL, as id: String, named name: String, captured: Date?, in folder: URL) -> Result<ExportedAsset, Error> {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name)
            try FileManager.default.copyItem(at: file, to: url)
            if let captured {
                try? FileManager.default.setAttributes([.modificationDate: captured, .creationDate: captured], ofItemAtPath: url.path)
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return .success(ExportedAsset(assetID: id, url: url, filename: name, size: size, stamp: nil))
        } catch {
            return .failure(ExportError(errorDescription: "Could not stage the picked file: \(error.localizedDescription)"))
        }
    }

    struct EditState {
        let edited: Bool
        let modified: Date?
        /// The edit's identity (see editIdentity); nil when unedited or unreadable.
        let identity: String?
    }

    /// Whether each asset's current rendition is an edited one, which edit,
    /// and its date now. Reads resources for these assets only (the ones
    /// whose date moved), never for the library.
    static func editStates(of assetIDs: [String]) async -> [String: EditState] {
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: lookup(includingHidden: false)).enumerateObjects { asset, _, _ in assets.append(asset) }
        var states: [String: EditState] = [:]
        for asset in assets {
            let resources = PHAssetResource.assetResources(for: asset)
            let edited = rendition(of: asset, in: resources).map(isEdited) ?? false
            let identity = edited ? await editIdentity(in: resources) : nil
            states[asset.localIdentifier] = EditState(edited: edited, modified: asset.modificationDate, identity: identity)
        }
        return states
    }

    /// A SHA-256 of the asset's adjustment data: the recipe of the edit, a
    /// small plist that changes when the edit changes and not when Photos
    /// re-renders it or the asset is favourited. nil when there is none or
    /// it cannot be read, and the caller falls back to uploading.
    static func editIdentity(in resources: [PHAssetResource]) async -> String? {
        guard let adjustments = resources.first(where: { $0.type == .adjustmentData }) else { return nil }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            var hasher = SHA256()
            var empty = true
            PHAssetResourceManager.default().requestData(for: adjustments, options: options, dataReceivedHandler: { chunk in
                hasher.update(data: chunk)
                empty = empty && chunk.isEmpty
            }, completionHandler: { error in
                guard error == nil, !empty else { return continuation.resume(returning: nil) }
                continuation.resume(returning: hasher.finalize().map { String(format: "%02x", $0) }.joined())
            })
        }
    }

    /// The version Photos shows: the edited rendition when there is one,
    /// else the original. A Live Photo uploads as its still.
    static func rendition(of asset: PHAsset, in resources: [PHAssetResource]) -> PHAssetResource? {
        func first(_ types: PHAssetResourceType...) -> PHAssetResource? {
            for type in types { if let match = resources.first(where: { $0.type == type }) { return match } }
            return nil
        }
        switch asset.mediaType {
        case .image: return first(.fullSizePhoto, .photo, .alternatePhoto)
        case .video: return first(.fullSizeVideo, .video)
        default: return resources.first
        }
    }

    /// The bytes `resource` will take once written, read before the export so
    /// an export ahead can keep within its window. PhotoKit has no public size
    /// for a resource; its `fileSize` property is read where the resource has
    /// one (responds(to:) first, since KVC on a missing key raises), and nil
    /// otherwise, when the window may pass its cap by that one item.
    static func expectedSize(_ resource: PHAssetResource) -> Int64? {
        guard resource.responds(to: NSSelectorFromString("fileSize")),
              let size = (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value, size > 0 else { return nil }
        return size
    }

    private static func fileSize(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }

    /// Photos keeps an edit's render as a full-size resource beside the original.
    private static func isEdited(_ resource: PHAssetResource) -> Bool {
        resource.type == .fullSizePhoto || resource.type == .fullSizeVideo
    }

    private static func write(_ resource: PHAssetResource, to url: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}
