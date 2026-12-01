import Darwin
import SwiftUI
import X3FuseEngine

private let changedImport = EditStorageError("The imported copy changed or contains unrecognized files. Nothing was removed.")

private struct RemovalFile: Equatable {
    let inode: ino_t
    let device: dev_t
    let size: off_t
    let seconds: Int
    let nanos: Int

    init(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw changedImport }
        inode = info.st_ino; device = info.st_dev; size = info.st_size
        seconds = info.st_ctimespec.tv_sec; nanos = info.st_ctimespec.tv_nsec
    }
}

private struct RemovalInventory: Equatable {
    let inode: ino_t
    let device: dev_t
    let files: [String: RemovalFile]
    let metadata: [String: Data]
}

private extension AssetStore {
    func inventory(_ asset: ImportedAsset) throws -> RemovalInventory {
        let dir = root.appendingPathComponent(asset.id.uuidString, isDirectory: true)
        var node = stat()
        guard lstat(root.path, &node) == 0, node.st_mode & S_IFMT == S_IFDIR,
              lstat(dir.path, &node) == 0, node.st_mode & S_IFMT == S_IFDIR,
              validatedAsset(in: dir) == asset else { throw changedImport }
        let directory = node
        let allowed: Set<String> = ["asset.json", asset.sourceName, "native-edits.json", "culling.json"]
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        guard names.isSubset(of: allowed), names.contains("asset.json"), names.contains(asset.sourceName) else { throw changedImport }
        var files: [String: RemovalFile] = [:], metadata: [String: Data] = [:]
        for name in names {
            let url = dir.appendingPathComponent(name)
            guard lstat(url.path, &node) == 0, node.st_dev == directory.st_dev else { throw changedImport }
            files[name] = try RemovalFile(node)
            if name != asset.sourceName {
                let data = try Self.readBounded(url)
                // Codable ignores unknown fields when listing. Do not discard a newer manifest or sidecar when deleting.
                let known: Set<String>
                switch name {
                case "asset.json": known = ["id", "name", "sourceName", "importedAt", "photoIdentifier"]
                case "culling.json": known = ["version", "flag", "stars"]
                default: known = ["version", "assetID", "settings", "renderVersion", "document", "decoderIdentity"]
                }
                guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any], Set(fields.keys).isSubset(of: known) else {
                    throw changedImport
                }
                metadata[name] = data
            }
        }
        return RemovalInventory(inode: directory.st_ino, device: directory.st_dev, files: files, metadata: metadata)
    }

    // Commit with one same-volume rename. Never recursively delete a path supplied by an asset.
    func detach(_ asset: ImportedAsset, matching expected: RemovalInventory) throws -> String? {
        let job = try Self.stagingParent(beside: root).appendingPathComponent(".remove-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(job.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = rmdir(job.path) }
        let name = asset.id.uuidString
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let rootFD = open(root.path, flags)
        guard rootFD >= 0 else { throw changedImport }
        defer { close(rootFD) }
        let jobFD = open(job.path, flags)
        guard jobFD >= 0 else { throw changedImport }
        defer { close(jobFD) }
        guard try inventory(asset) == expected else { throw changedImport }
        try Task.checkCancellation()
        guard renameatx_np(rootFD, name, jobFD, name, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let dirFD = openat(jobFD, name, flags)
        defer { if dirFD >= 0 { close(dirFD) } }
        var node = stat()
        do {
            guard dirFD >= 0, fstat(dirFD, &node) == 0, node.st_ino == expected.inode, node.st_dev == expected.device,
                  try AssetStore(root: job).inventory(asset) == expected else { throw changedImport }
        } catch {
            if renameatx_np(jobFD, name, rootFD, name, UInt32(RENAME_EXCL)) == 0 { throw error }
            return "The copy changed during removal. Its files were not deleted; they remain in \(job.path)."
        }
        // From here the import is detached, even if cleanup fails. Report remaining bytes, not a retry against the library.
        let warning = "The import was detached, but some files could not be removed from \(job.path)."
        for (filename, original) in expected.files {
            guard fstatat(dirFD, filename, &node, AT_SYMLINK_NOFOLLOW) == 0, (try? RemovalFile(node)) == original,
                  unlinkat(dirFD, filename, 0) == 0 else { return warning }
        }
        guard fstatat(jobFD, name, &node, AT_SYMLINK_NOFOLLOW) == 0,
              node.st_ino == expected.inode, node.st_dev == expected.device,
              unlinkat(jobFD, name, AT_REMOVEDIR) == 0 else { return warning }
        return nil
    }
}

extension AssetLibrary {
    func removeImport(_ asset: ImportedAsset, allowed: @MainActor @Sendable () -> Bool) async throws -> String? {
        try Task.checkCancellation()
        guard await allowed() else { throw CancellationError() }
        let proof = try store.inventory(asset)
        _ = try loadCulling(asset)
        let loaded = try store.loadEdits(for: asset)
        guard loaded.data == proof.metadata["native-edits.json"] else { throw changedImport }
        switch loaded.content {
        case .empty: break
        case .legacy: guard asset.isSigmaRAW else { throw changedImport }
        case .current(let saved):
            let hash = saved.document.sourceRevision.utf8
            guard (1...Int(x3f_render_version())).contains(saved.renderVersion), hash.count == 64,
                  hash.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw changedImport }
            if asset.isSigmaRAW { try saved.validateDecoder(nil) }
            else {
                guard let family = ImageSourceTypes.decoderPrefix(for: URL(fileURLWithPath: asset.sourceName)),
                      let identity = saved.decoderIdentity, identity.hasPrefix(family + ":") else { throw changedImport }
                try saved.validateDecoder(identity)
            }
            // The session-free comparison parses and validates both documents. No RAW decode or current OS identity is needed.
            let valid = try saved.document.json.withCString { x3f_document_check_previous($0, $0, nil) == X3F_OK }
            guard valid else { throw changedImport }
        }
        guard await allowed() else { throw CancellationError() }
        return try store.detach(asset, matching: proof)
    }
}

extension AppModel {
    func canRemoveImport(_ asset: ImportedAsset) -> Bool {
        canStartBatchExport && !isRendering && selectedID == nil && assets.contains(asset) && !hasPendingEdits(for: asset.id)
    }

    func removeImportedCopy(_ asset: ImportedAsset) async {
        guard canRemoveImport(asset) else { return }
        isTransferringRecipe = true
        defer { isTransferringRecipe = false }
        do {
            let warning = try await library.removeImport(asset) {
                self.canWorkInForeground && self.selectedID == nil && !self.hasPendingEdits(for: asset.id) && self.assets.contains(asset)
            }
            assets.removeAll { $0 == asset }
            status = "Removed the imported copy of \(asset.name)."
            if let warning { message = warning }
        } catch is CancellationError { status = "Removal cancelled." }
        catch { message = "Could not remove \(asset.name). \(error.localizedDescription)" }
    }
}

struct RemoveImportConfirmation: ViewModifier {
    @ObservedObject var model: AppModel
    @Binding var asset: ImportedAsset?

    func body(content: Content) -> some View {
        content.alert("Remove imported copy?", isPresented: Binding(get: { asset != nil }, set: { if !$0 { asset = nil } }), presenting: asset) { item in
            Button("Remove Imported Copy", role: .destructive) { Task { await model.removeImportedCopy(item) } }
                .disabled(!model.canRemoveImport(item))
                .accessibilityIdentifier("library.confirmRemove")
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("Permanently remove the private copy of \(item.name), including its edits, flags and star rating? The source in Files, on your card or in Photos, and any exported files, are not changed.")
        }
    }
}
