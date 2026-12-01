import Foundation
import UniformTypeIdentifiers

/// Imports files dropped on the library. It accepts only file representations of the original,
/// copies each into a private staging folder off the main thread, then uses the shared import pipeline.
enum DroppedFiles {
    enum Decision: Equatable {
        case accept(UTType, filename: String)
        case unsupported, notOriginal, folder
    }

    struct Item: @unchecked Sendable {
        let provider: NSItemProvider
        let type: UTType
        let name: String
    }

    struct Plan {
        var items: [Item] = []
        var unsupported: [String] = []
        var notOriginal: [String] = []
        var folders: [String] = []

        var message: String? {
            var lines: [String] = []
            func names(_ list: [String]) -> String { list.prefix(5).joined(separator: ", ") + (list.count > 5 ? ", and \(list.count - 5) more" : "") }
            if !notOriginal.isEmpty {
                lines.append("\(names(notOriginal)): the dragged item did not include one clear original file. Use Import from Files or the Photos tab to copy the original.")
            }
            if !folders.isEmpty { lines.append("\(names(folders)): use Import Folder to import a folder.") }
            if !unsupported.isEmpty { lines.append("\(names(unsupported)): not a supported photo or camera RAW file.") }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
    }

    static let stagingRoot = FileManager.default.temporaryDirectory.appendingPathComponent("dropped-imports", isDirectory: true)

    /// Chooses the representation to copy. Types are in the provider's fidelity order.
    /// The name comes only from the provider's suggested name. A loaded file URL can be a random temporary name.
    /// A file name with a supported extension must be offered as that exact type or as plain file data,
    /// so a RAW is never replaced by a rendered JPEG or TIFF. A name with any other extension is refused.
    static func decision(registered: [UTType], suggestedName: String?) -> Decision {
        if registered.contains(where: { $0.conforms(to: .directory) }) { return .folder }
        let name = safeName(suggestedName)
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty {
            guard ImageSourceTypes.supports(URL(fileURLWithPath: name)), let nameType = UTType(filenameExtension: ext) else {
                return .unsupported
            }
            guard let match = registered.first(where: { $0 == nameType || (!$0.conforms(to: .image) && !$0.conforms(to: .url)
                                                                             && nameType.conforms(to: $0)) })
            else { return .notOriginal }
            return .accept(match, filename: name)
        }
        // Without an extension, a camera RAW wins over any rendered format, whatever the order.
        // Only one concrete, supported RAW type is accepted; otherwise the original is ambiguous.
        let raws = registered.filter { $0.conforms(to: .rawImage) || ($0.preferredFilenameExtension.map {
            ImageSourceTypes.isSigma(URL(fileURLWithPath: "a." + $0)) } ?? false) }
        if !raws.isEmpty {
            let concrete = Set(raws.filter { type in
                guard type != .rawImage, let typeExt = type.preferredFilenameExtension else { return false }
                return ImageSourceTypes.supports(URL(fileURLWithPath: "a." + typeExt))
            })
            guard concrete.count == 1, let type = concrete.first, let typeExt = type.preferredFilenameExtension else { return .notOriginal }
            return .accept(type, filename: name + "." + typeExt)
        }
        // Otherwise take the highest-fidelity image. A converted lower-fidelity copy is not the original.
        // A link to a file, such as a bare file URL, is not a copy of its contents: use Import from Files for it.
        let allowed = ImageSourceTypes.allowedContentTypes
        func isAllowed(_ type: UTType) -> Bool { allowed.contains { type.conforms(to: $0) } }
        guard let type = registered.first(where: { $0.conforms(to: .image) || isAllowed($0) }) else {
            return registered.contains { $0.conforms(to: .url) } ? .notOriginal : .unsupported
        }
        guard isAllowed(type), let typeExt = type.preferredFilenameExtension else { return .notOriginal }
        let filename = name + "." + typeExt
        return ImageSourceTypes.supports(URL(fileURLWithPath: filename)) ? .accept(type, filename: filename) : .unsupported
    }

    /// A single path component that cannot leave the staging folder.
    static func safeName(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "Dropped Image" }
        let component = (name as NSString).lastPathComponent
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !component.isEmpty, component != ".", component != "..", !component.contains("/"), !component.hasPrefix("."),
              component.utf8.count <= 255 else { return "Dropped Image" }
        return component
    }

    static func plan(_ providers: [NSItemProvider]) -> Plan {
        var plan = Plan()
        for provider in providers {
            let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
            let label = safeName(provider.suggestedName)
            switch decision(registered: types, suggestedName: provider.suggestedName) {
            case .accept(let type, let filename): plan.items.append(Item(provider: provider, type: type, name: filename))
            case .unsupported: plan.unsupported.append(label)
            case .notOriginal: plan.notOriginal.append(label)
            case .folder: plan.folders.append(label)
            }
        }
        return plan
    }

    /// Starts one import for the accepted items. It does nothing while another import, export, or recipe transfer runs.
    @MainActor @discardableResult
    static func importDrop(_ providers: [NSItemProvider], model: AppModel, root: URL = stagingRoot) -> Bool {
        guard !model.isImporting, !model.isExporting, !model.isTransferringRecipe, !model.isBenchmarking else {
            model.message = "Finish the current import or export, then drop the files again."
            return false
        }
        let plan = plan(providers)
        if let message = plan.message { model.message = message }
        guard !plan.items.isEmpty else { return false }
        let items = plan.items
        model.runImport {
            await model.copyImportItems(items, name: { $0.name }, copy: { item, library in
                try await importItem(item, root: root, library: library)
            })
        }
        return true
    }

    static func importItem(_ item: Item, root: URL, library: AssetLibrary) async throws -> ImportedAsset {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let staged = try await stage(item, in: folder)
        try Task.checkCancellation()
        return try await library.importFile(staged)
    }

    /// Copies the provider's file while its temporary URL is still valid, on the provider's queue.
    /// The folder must be new and empty; each item gets its own folder, so equal names never collide.
    /// Cancellation returns at once, even if the provider never calls back.
    static func stage(_ item: Item, in folder: URL) async throws -> URL {
        let destination = folder.appendingPathComponent(item.name)
        let loading = Loading()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard loading.start(continuation) else { return }
                let progress = item.provider.loadFileRepresentation(for: item.type, openInPlace: false) { url, _, error in
                    guard !loading.isFinished else { return }
                    loading.finish(Result {
                        if let error { throw error }
                        guard let url, url.isFileURL else { throw CocoaError(.fileReadUnknown) }
                        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        guard values.isRegularFile == true, values.isSymbolicLink != true else {
                            throw CocoaError(.fileReadInvalidFileName)
                        }
                        try FileManager.default.copyItem(at: url, to: destination)
                    })
                }
                loading.set(progress)
            }
        } onCancel: { loading.cancel() }
        do {
            try result.get()
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw Task.isCancelled ? CancellationError() : error
        }
        return destination
    }

    /// Resumes the load exactly once: with the provider's result or with cancellation.
    /// Progress and the continuation are used outside the lock, so a callback cannot deadlock.
    private final class Loading: @unchecked Sendable {
        private let lock = NSLock()
        private var progress: Progress?
        private var continuation: CheckedContinuation<Result<Void, Error>, Never>?
        private var finished = false

        var isFinished: Bool { lock.withLock { finished } }

        /// Returns false when cancellation came first; the continuation is then already resumed.
        func start(_ continuation: CheckedContinuation<Result<Void, Error>, Never>) -> Bool {
            let alreadyFinished = lock.withLock {
                if !finished { self.continuation = continuation }
                return finished
            }
            if alreadyFinished { continuation.resume(returning: .failure(CancellationError())) }
            return !alreadyFinished
        }

        func set(_ progress: Progress) {
            let cancelNow = lock.withLock {
                if !finished { self.progress = progress }
                return finished
            }
            if cancelNow { progress.cancel() }
        }

        func finish(_ result: Result<Void, Error>) {
            let waiting: CheckedContinuation<Result<Void, Error>, Never>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: result)
        }

        func cancel() {
            let current = lock.withLock { progress }
            finish(.failure(CancellationError()))
            current?.cancel()
        }
    }
}
