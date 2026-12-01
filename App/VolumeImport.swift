import Foundation

extension AppModel {
    func importFolder(_ folder: URL) {
        runImport {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            let entries = try await self.library.volumeCandidates(in: folder)
            guard !entries.isEmpty else { throw EditStorageError("This folder contains no supported photos or camera RAW files.") }
            await self.copyImportItems(entries, name: { $0.url.lastPathComponent }) { entry, library in
                if let error = entry.error { throw EditStorageError(error) }
                return try await library.importFile(entry.url)
            }
        }
    }
}

struct VolumeCandidate {
    let url: URL
    let error: String?
}

extension AssetLibrary {
    func volumeCandidates(in folder: URL) throws -> [VolumeCandidate] {
        try Task.checkCancellation()
        let root = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard root.isDirectory == true, root.isSymbolicLink != true else { throw CocoaError(.fileReadInvalidFileName) }
        var entries: [VolumeCandidate] = []
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
            entries.append(VolumeCandidate(url: url, error: error.localizedDescription))
            return !Task.isCancelled
        }) else { throw CocoaError(.fileReadUnknown) }
        for case let url as URL in walk {
            try Task.checkCancellation()
            do {
                let info = try url.resourceValues(forKeys: keys)
                if info.isSymbolicLink == true { walk.skipDescendants(); continue }
                if info.isRegularFile == true, ImageSourceTypes.supports(url) {
                    entries.append(VolumeCandidate(url: url, error: nil))
                }
            } catch { entries.append(VolumeCandidate(url: url, error: error.localizedDescription)) }
        }
        try Task.checkCancellation()
        return entries
    }
}
