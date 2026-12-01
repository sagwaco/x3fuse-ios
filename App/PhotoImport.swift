import Photos
import UniformTypeIdentifiers
import os

extension AppModel {
    func importPhotos(_ photos: [PHAsset]) {
        let identifiers = Set(photos.map(\.localIdentifier))
        var saved: [String: ImportedAsset]?
        importItems(photos, name: { asset in
            asset.creationDate.map { "Photo from \($0.formatted())" } ?? "Photo"
        }, copy: { @MainActor photo, library in
            if saved == nil { saved = try await library.photoCopies(for: identifiers, known: self.assets) }
            let imported = try await library.importOriginal(photo, existing: saved?[photo.localIdentifier])
            saved?[photo.localIdentifier] = imported
            return imported
        })
    }
}

// Only original still resources are candidates. An edited rendition or the JPEG half
// of an unsupported RAW pair must never silently become the imported original.
struct PhotoOriginal {
    let kind: PHAssetResourceType
    let filename: String
    let typeIdentifier: String

    private var isRAW: Bool {
        UTType(typeIdentifier)?.conforms(to: .rawImage) == true || ImageSourceTypes.isRAW(filenameExtension: (filename as NSString).pathExtension)
    }

    private var isRenderedType: Bool { UTType(typeIdentifier).map(ImageSourceTypes.photos.contains) ?? false }
    var isRawOriginal: Bool { [.photo, .alternatePhoto].contains(kind) && isRAW && !isRenderedType }

    static func select(from resources: [PhotoOriginal], stagingIn directory: URL) throws -> (index: Int, url: URL) {
        let originals = resources.indices.filter { [.photo, .alternatePhoto].contains(resources[$0].kind) }
        let raw = originals.filter { resources[$0].isRAW }
        let candidates = raw.isEmpty ? originals : raw
        guard candidates.count == 1, let choice = candidates.first else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "Photos did not provide an identifiable original. Import the original from Files instead."])
        }
        let file = resources[choice]
        let url = try file.stagedURL(in: directory)
        guard ImageSourceTypes.supports(url), !file.isRAW || (ImageSourceTypes.isRAW(filenameExtension: url.pathExtension) && !file.isRenderedType) else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSLocalizedDescriptionKey: "The original \(file.filename) is not a supported image. No preview was substituted."])
        }
        return (choice, url)
    }

    func stagedURL(in directory: URL) throws -> URL {
        guard !filename.isEmpty, filename != ".", filename != "..",
              !filename.contains("/"), !filename.contains("\\"), !filename.contains("\0") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return directory.appendingPathComponent(filename, isDirectory: false)
    }
}

extension PhotoOriginal {
    init(_ resource: PHAssetResource) {
        self.init(kind: resource.type, filename: resource.originalFilename, typeIdentifier: resource.uniformTypeIdentifier)
    }
}

func savedPhotoCopies(for identifiers: Set<String>? = nil, in assets: [ImportedAsset]) -> [String: ImportedAsset] {
    var matches = [String: ImportedAsset]()
    for asset in assets {
        guard let id = asset.photoIdentifier, identifiers?.contains(id) != false, matches[id] == nil else { continue }
        matches[id] = asset
        if let identifiers, matches.count == identifiers.count { break }
    }
    return matches
}

private extension AssetLibrary {
    func photoCopies(for identifiers: Set<String>, known: [ImportedAsset]) throws -> [String: ImportedAsset] {
        // A launch-time tap can arrive before AppModel.start finishes loading its manifests.
        let assets = known.isEmpty ? try list() : known
        return savedPhotoCopies(for: identifiers, in: assets)
    }

    func importOriginal(_ asset: PHAsset, existing: ImportedAsset?) async throws -> ImportedAsset {
        try Task.checkCancellation()
        if let existing {
            let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard access == .authorized || access == .limited,
                  PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil).count == 1 else {
                throw CocoaError(.fileReadNoPermission, userInfo: [NSLocalizedDescriptionKey: "This photo is no longer available in Photos."])
            }
            guard FileManager.default.isReadableFile(atPath: existing.sourceURL(in: store.root).path) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The saved original for \(existing.name) is unavailable. Its edits were kept unchanged."])
            }
            return existing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let originals = resources.map(PhotoOriginal.init)
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let (index, url) = try PhotoOriginal.select(from: originals, stagingIn: directory)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        try await streamOriginal(resources[index], to: url)
        try Task.checkCancellation()
        return try importFile(url, photoIdentifier: asset.localIdentifier)
    }
}

private func streamOriginal(_ resource: PHAssetResource, to url: URL) async throws {
    try Data().write(to: url, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: url)
    let manager = PHAssetResourceManager.default()
    let request = OSAllocatedUnfairLock(initialState: (id: PHAssetResourceDataRequestID?.none, cancelled: false))
    @Sendable func cancel() {
        let id = request.withLock { state in
            state.cancelled = true
            return state.id
        }
        if let id { manager.cancelDataRequest(id) }
    }
    do {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                // PhotoKit delivers both handlers on a serial queue. Keep only the current chunk.
                var writeError: Error?
                var receivedBytes = false
                let id = manager.requestData(for: resource, options: options) { chunk in
                    guard writeError == nil, !chunk.isEmpty else { return }
                    do {
                        try file.write(contentsOf: chunk)
                        receivedBytes = true
                    } catch {
                        writeError = error
                        cancel()
                    }
                } completionHandler: { error in
                    if let error = writeError ?? error { continuation.resume(throwing: error) }
                    else if !receivedBytes { continuation.resume(throwing: CocoaError(.fileReadCorruptFile)) }
                    else { continuation.resume() }
                }
                let cancelled = request.withLock { state in
                    state.id = id
                    return state.cancelled
                }
                if cancelled { manager.cancelDataRequest(id) }
            }
        } onCancel: { cancel() }
        try file.close()
    } catch {
        try? file.close()
        try Task.checkCancellation()
        throw error
    }
}
