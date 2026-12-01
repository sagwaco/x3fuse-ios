import Darwin
import Foundation

struct ImportedAsset: Codable, Identifiable, Hashable {
    let id: UUID
    let name: String
    let sourceName: String
    let importedAt: Date
    var photoIdentifier: String? = nil
    var isRAW: Bool { ImageSourceTypes.isRAW(filenameExtension: (sourceName as NSString).pathExtension) }
    var isSigmaRAW: Bool { ImageSourceTypes.isSigma(URL(fileURLWithPath: sourceName)) }
    var isDNG: Bool { URL(fileURLWithPath: sourceName).pathExtension.lowercased() == "dng" }

    var hasSafeNames: Bool {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
              !name.contains("/"), !name.contains("\\"), name.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        let url = URL(fileURLWithPath: name)
        return ImageSourceTypes.supports(url) && sourceName == "source." + url.pathExtension.lowercased()
    }

    func sourceURL(in root: URL) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true).appendingPathComponent(sourceName)
    }
}

struct AssetStore {
    let root: URL
    private let files = FileManager.default

    static let application = AssetStore(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Assets", isDirectory: true))

    func list() throws -> [ImportedAsset] {
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        return try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .compactMap(validatedAsset(in:)).sorted { $0.importedAt > $1.importedAt }
    }

    func validatedAsset(in directory: URL) -> ImportedAsset? {
        var node = stat()
        guard UUID(uuidString: directory.lastPathComponent) != nil,
              lstat(directory.path, &node) == 0, node.st_mode & S_IFMT == S_IFDIR,
              let data = try? Self.readBounded(directory.appendingPathComponent("asset.json")),
              let asset = try? JSONDecoder().decode(ImportedAsset.self, from: data),
              directory.lastPathComponent == asset.id.uuidString, asset.hasSafeNames,
              lstat(directory.appendingPathComponent(asset.sourceName).path, &node) == 0, node.st_mode & S_IFMT == S_IFREG else { return nil }
        return asset
    }

    func duplicateOriginal(_ asset: ImportedAsset) throws -> ImportedAsset {
        let directory = root.appendingPathComponent(asset.id.uuidString, isDirectory: true)
        guard let saved = validatedAsset(in: directory), saved == asset else { throw CocoaError(.fileReadCorruptFile) }
        return try importFile(saved.sourceURL(in: root), displayName: saved.name)
    }

    func importFile(_ source: URL, displayName: String? = nil, photoIdentifier: String? = nil,
                    checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> ImportedAsset {
        try checkCancellation()
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        let id = UUID()
        let ext = source.pathExtension.lowercased()
        if let photoIdentifier, photoIdentifier.isEmpty || photoIdentifier.utf8.count > 1024 ||
            photoIdentifier.rangeOfCharacter(from: .controlCharacters) != nil { throw CocoaError(.fileReadInvalidFileName) }
        let asset = ImportedAsset(id: id, name: displayName ?? source.lastPathComponent, sourceName: "source.\(ext)",
                                  importedAt: Date(), photoIdentifier: photoIdentifier)
        guard asset.hasSafeNames else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSLocalizedDescriptionKey: "Choose a supported photo or camera RAW file."])
        }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = try Self.stagingParent(beside: root).appendingPathComponent(".import-\(id.uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { coordinated in
            do {
                try Self.copyOriginal(from: coordinated, to: staging.appendingPathComponent(asset.sourceName),
                                      checkCancellation: checkCancellation)
            } catch { copyError = error }
        }
        if let error = coordinationError { throw error }
        if let error = copyError { throw error }
        try JSONEncoder().encode(asset).write(to: staging.appendingPathComponent("asset.json"), options: .atomic)
        try checkCancellation()
        try files.moveItem(at: staging, to: destination)
        return asset
    }

    func loadEdits(for asset: ImportedAsset) throws -> LoadedEdits {
        let url = editsURL(for: asset)
        guard let data = try Self.readIfPresent(url) else { return LoadedEdits(data: nil, content: .empty) }
        struct Header: Decodable { let version: Int; let assetID: UUID }
        let header = try JSONDecoder().decode(Header.self, from: data)
        guard header.assetID == asset.id else { throw EditStorageError("Saved edits belong to another asset. The file was kept unchanged.") }
        switch header.version {
        case 1:
            struct Legacy: Decodable { let settings: LegacyEditSettings }
            // The optional source-default metadata belongs only to v2; never migrate or delete a v1 document carrying it.
            guard (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["sourceDefaults"] == nil else {
                throw EditStorageError("Unrecognized legacy recipe metadata.")
            }
            let settings = try JSONDecoder().decode(Legacy.self, from: data).settings
            guard settings.isValid else { throw EditStorageError("Saved legacy edits are invalid. The file was kept unchanged.") }
            return LoadedEdits(data: data, content: .legacy(settings))
        case 2:
            return LoadedEdits(data: data, content: .current(try JSONDecoder().decode(NativeEdits.self, from: data)))
        default:
            throw EditStorageError("Saved edits use a newer version. The file was kept unchanged.")
        }
    }

    func saveEdits(_ edits: NativeEdits, for asset: ImportedAsset, replacing expected: Data?) throws -> Data {
        let current = try loadEdits(for: asset)
        if !asset.isSigmaRAW {
            let source = URL(fileURLWithPath: asset.sourceName)
            guard let identity = edits.decoderIdentity,
                  let prefix = ImageSourceTypes.decoderPrefix(for: source), identity.hasPrefix(prefix + ":") else {
                throw EditStorageError("The recipe has no matching decoder identity.")
            }
            try edits.validateDecoder(identity)
            if case .current(let saved) = current.content { try saved.validateDecoder(identity) }
            if case .legacy = current.content { throw EditStorageError("Legacy edits from another decoder cannot be overwritten.") }
        } else { try edits.validateDecoder(nil) }
        guard current.data == expected, edits.assetID == asset.id, edits.version == 2 else {
            throw EditStorageError("Saved edits changed outside this editor. The file was kept unchanged.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var persisted = edits
        if persisted.sourceDefaults?.patch.isEmpty == false { persisted.sourceDefaults = nil }
        var data = try encoder.encode(persisted)
        if data.count > 1_048_576, persisted.sourceDefaults != nil {
            persisted.sourceDefaults = nil // Optional badge metadata must not make an otherwise valid save too large.
            data = try encoder.encode(persisted)
        }
        guard data.count <= 1_048_576 else { throw EditStorageError("The recipe is larger than 1 MiB.") }
        try data.write(to: editsURL(for: asset), options: .atomic)
        return data
    }

    private static func regularFile(_ url: URL) throws -> (FileHandle, stat) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var node = stat()
        guard fstat(fd, &node) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard node.st_mode & S_IFMT == S_IFREG, node.st_size >= 0 else { throw CocoaError(.fileReadInvalidFileName) }
        return (file, node)
    }

    private static func copyOriginal(from source: URL, to destination: URL, checkCancellation: () throws -> Void) throws {
        let (input, initial) = try regularFile(source)
        defer { try? input.close() }
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var copied: Int64 = 0
            while true {
                try checkCancellation()
                guard let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
                guard Int64(chunk.count) <= initial.st_size - copied else { throw CocoaError(.fileReadCorruptFile) }
                try output.write(contentsOf: chunk)
                copied += Int64(chunk.count)
            }
            var final = stat()
            guard fstat(input.fileDescriptor, &final) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard copied == initial.st_size, final.st_size == copied,
                  initial.st_mtimespec.tv_sec == final.st_mtimespec.tv_sec,
                  initial.st_mtimespec.tv_nsec == final.st_mtimespec.tv_nsec else { throw CocoaError(.fileReadCorruptFile) }
            try output.synchronize()
            try output.close()
        } catch { try? output.close(); throw error }
    }

    // Use purgeable scratch where a same-volume move/link can still publish atomically.
    static func stagingParent(beside destination: URL) throws -> URL {
        let files = FileManager.default, tmp = files.temporaryDirectory
        var scratch = stat(), target = stat()
        guard stat(tmp.path, &scratch) == 0, stat(destination.path, &target) == 0,
              scratch.st_dev == target.st_dev else { return destination }
        let parent = tmp.appendingPathComponent("X3FuseStaging-v1", isDirectory: true)
        try files.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard lstat(parent.path, &scratch) == 0, scratch.st_mode & S_IFMT == S_IFDIR else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return parent
    }

    static func readIfPresent(_ url: URL) throws -> Data? {
        do { return try readBounded(url) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return nil }
        catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return nil }
    }

    static func readBounded(_ url: URL) throws -> Data {
        let (handle, node) = try regularFile(url)
        defer { try? handle.close() }
        guard node.st_size <= 1_048_576 else { throw EditStorageError("The metadata is larger than 1 MiB.") }
        let data = try handle.read(upToCount: 1_048_577) ?? Data()
        guard data.count == node.st_size else { throw EditStorageError("The metadata changed while reading.") }
        return data
    }

    private func editsURL(for asset: ImportedAsset) -> URL {
        root.appendingPathComponent(asset.id.uuidString).appendingPathComponent("native-edits.json")
    }
}

actor AssetLibrary {
    let store: AssetStore
    nonisolated let root: URL
    private struct WriteToken { let data: Data? }
    private var savedData: [UUID: WriteToken] = [:]
    init(store: AssetStore = .application) { self.store = store; root = store.root }
    func list() throws -> [ImportedAsset] { try store.list() }

    func editedIDs(in assets: ArraySlice<ImportedAsset>) -> Set<UUID> {
        Set(assets.compactMap { asset -> UUID? in
            var node = stat()
            guard lstat(root.appendingPathComponent(asset.id.uuidString).path, &node) == 0, node.st_mode & S_IFMT == S_IFDIR,
                  let loaded = try? store.loadEdits(for: asset) else { return nil }
            switch loaded.content {
            case .empty: return nil
            case .legacy(let legacy):
                return asset.isSigmaRAW && (legacy.exposure != 0 || legacy.temperature != nil || legacy.tint != 0) ? asset.id : nil
            case .current(let saved):
                guard (try? saved.validateStoredDocument(for: asset, requireInstalledDecoder: true)) != nil,
                      (try? saved.differsFromSourceDefaults()) == true else { return nil }
                return asset.id
            }
        })
    }

    func importFile(_ url: URL, displayName: String? = nil, photoIdentifier: String? = nil) throws -> ImportedAsset {
        try store.importFile(url, displayName: displayName, photoIdentifier: photoIdentifier)
    }
    func duplicateOriginal(_ asset: ImportedAsset) throws -> ImportedAsset { try store.duplicateOriginal(asset) }
    func loadEdits(_ asset: ImportedAsset) throws -> LoadedEdits { try store.loadEdits(for: asset) }

    @discardableResult
    func acceptEdits(_ edits: NativeEdits, asset: ImportedAsset, replacing original: Data?, persist: Bool = true) throws -> Bool {
        if persist {
            savedData[asset.id] = WriteToken(data: try store.saveEdits(edits, for: asset, replacing: original))
        } else {
            guard try store.loadEdits(for: asset).data == original else {
                throw EditStorageError("Saved edits changed while the image was opening.")
            }
            savedData[asset.id] = WriteToken(data: original)
        }
        return (persist || original != nil) && (try? edits.differsFromSourceDefaults()) == true
    }

    @discardableResult
    func saveEdits(_ edits: NativeEdits, asset: ImportedAsset) throws -> Bool {
        guard let expected = savedData[asset.id] else { throw EditStorageError("Open and validate the saved recipe before editing.") }
        savedData[asset.id] = WriteToken(data: try store.saveEdits(edits, for: asset, replacing: expected.data))
        return (try? edits.differsFromSourceDefaults()) == true
    }

    func readSidecar(_ url: URL) throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { coordinated in
            result = Result { try AssetStore.readBounded(coordinated) }
        }
        if let error { throw error }
        let data = try result.get()
        guard let text = String(data: data, encoding: .utf8) else { throw EditStorageError("The sidecar is not UTF-8 JSON.") }
        return text
    }
}

@MainActor
final class EditSaveQueue {
    var pending: [UUID: (ImportedAsset, NativeEdits)] = [:]
    private(set) var saving = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func save(using write: (NativeEdits, ImportedAsset) async throws -> Void,
              onError: (Error, ImportedAsset) -> Void) async {
        if saving {
            await withCheckedContinuation { waiters.append($0) }
            return
        }
        saving = true
        defer {
            saving = false
            let completed = waiters
            waiters.removeAll()
            completed.forEach { $0.resume() }
        }
        var failed = Set<UUID>()
        while let (id, entry) = pending.first(where: { !failed.contains($0.key) }) {
            do {
                try await write(entry.1, entry.0)
                if pending[id]?.1 == entry.1 { pending.removeValue(forKey: id) }
            } catch {
                failed.insert(id)
                onError(error, entry.0)
            }
        }
    }
}

// A new request replaces the pending request while one render is in progress.
struct LatestRequest<Value> {
    private(set) var revision: UInt64 = 0
    private var pending: (UInt64, Value)?

    mutating func submit(_ value: Value) {
        revision &+= 1
        pending = (revision, value)
    }

    mutating func take() -> (UInt64, Value)? {
        defer { pending = nil }
        return pending
    }

    mutating func cancel() {
        revision &+= 1
        pending = nil
    }
}
