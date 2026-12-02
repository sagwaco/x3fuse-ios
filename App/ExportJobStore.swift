import CryptoKit
import Darwin
import Foundation

struct ExportJobContext: Sendable {
    let id: UUID
    let directory: URL
    let outputURL: URL
    let sourceRevision: String
    let decoderIdentity: String?
    let renderVersion: Int
    let update: @Sendable (String) -> Void
}

struct ExportPaused: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func forDisk(_ error: Error) -> ExportPaused? {
        let ns = error as NSError
        if (ns.domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EDQUOT)].contains(ns.code)) ||
            (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError) {
            return ExportPaused(message: "The disk is full. Free at least 2 MiB for job records plus the remaining export space, then resume.")
        }
        return (ns.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { forDisk($0) }
    }
}

struct UnreadableExportJob: LocalizedError {
    fileprivate struct Stamp: Equatable {
        let inode: UInt64
        let type: mode_t
        let privateOwned: Bool
        let seconds, nanoseconds: Int
        init?(_ url: URL) {
            var s = stat()
            guard lstat(url.path, &s) == 0 else { return nil }
            inode = s.st_ino; type = s.st_mode & S_IFMT
            privateOwned = s.st_uid == geteuid() && (type == S_IFLNK || s.st_mode & 0o077 == 0)
            seconds = s.st_ctimespec.tv_sec; nanoseconds = s.st_ctimespec.tv_nsec
        }
    }
    let id: UUID
    fileprivate let entry: Stamp?
    fileprivate let manifest: Stamp?
    fileprivate init(id: UUID, directory: URL) {
        self.id = id
        entry = Stamp(directory)
        manifest = entry?.privateOwned == true && entry?.type == S_IFDIR ? Stamp(directory.appendingPathComponent("job.json")) : nil
    }
    var errorDescription: String? { "This interrupted export is unreadable or from a newer version. Discard it to start another export." }
}

struct ExportJob: Codable, Equatable {
    struct Item: Codable, Equatable {
        let id: UUID
        let asset: ImportedAsset
    }
    let version: Int
    let id: UUID
    let items: [Item]
    let format: BatchFormat
    let options: RenderExportOptions
    let originalOptions: OriginalConversionOptions
    let fromEditor: Bool

    var fileExtension: String { format.rendered?.fileExtension ?? format.original!.fileExtension }
}

// Freeze the saved envelope before the first item runs, even for items not opened in the editor.
private enum ExportJobRecipe: Codable {
    case empty, legacy(LegacyEditSettings), current(NativeEdits)
    init(_ content: LoadedEdits.Content) {
        switch content {
        case .empty: self = .empty
        case .legacy(let s): self = .legacy(s)
        case .current(let s): self = .current(s)
        }
    }
    var content: LoadedEdits.Content {
        switch self {
        case .empty: .empty
        case .legacy(let s): .legacy(s)
        case .current(let s): .current(s)
        }
    }
}

// Before metadata inspection, catch replacements and in-place changes to a queued original.
private struct ExportSourceStamp: Codable, Equatable {
    let inode: UInt64
    let size: Int64
    let seconds, nanoseconds: Int
    init(_ url: URL) throws {
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadNoSuchFile) }
        inode = s.st_ino; size = s.st_size; seconds = s.st_mtimespec.tv_sec; nanoseconds = s.st_mtimespec.tv_nsec
    }
}

private struct ExportRequest: Codable {
    let source: ExportSourceStamp
    let recipe: ExportJobRecipe
}

struct ExportJobSnapshot: Codable, Equatable {
    let edits: NativeEdits
    let width, height: Int
}

private struct ExportSeal: Codable {
    let itemID: UUID
    let requestDigest: String
    let file: ExportSourceStamp
    let digest: String
    let warnings: [String]
}

enum ExportOutcome: Codable {
    case saved([String]), failed(String)
}

actor ExportJobStore {
    static let application = ExportJobStore(
        root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ExportJobs", isDirectory: true),
        exports: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Exports", isDirectory: true))
    let root: URL
    let exports: URL
    private let files = FileManager.default
    init(root: URL, exports: URL) { self.root = root; self.exports = exports }

    private func write<T: Encodable>(_ value: T, _ url: URL) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 1_048_576 else { throw EditStorageError("The export job record exceeds 1 MiB.") }
        try data.write(to: url, options: .atomic)
    }
    private func read<T: Decodable>(_ url: URL) throws -> T {
        try JSONDecoder().decode(T.self, from: AssetStore.readBounded(url))
    }
    private func privateDirectory(_ url: URL) throws {
        try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try verifyDirectory(url)
    }
    private func verifyDirectory(_ url: URL) throws {
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR,
              s.st_uid == geteuid(), s.st_mode & 0o077 == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
    private func verify(_ job: ExportJob, _ item: ExportJob.Item) throws {
        try verifyDirectory(root); try verifyDirectory(dir(job)); try verifyDirectory(dir(job, item))
    }
    private func dir(_ job: ExportJob) -> URL { root.appendingPathComponent(job.id.uuidString, isDirectory: true) }
    private func dir(_ job: ExportJob, _ item: ExportJob.Item) -> URL { dir(job).appendingPathComponent(item.id.uuidString, isDirectory: true) }
    func work(_ job: ExportJob, _ item: ExportJob.Item) -> URL { dir(job, item).appendingPathComponent("work", isDirectory: true) }
    func destination(_ job: ExportJob, _ item: ExportJob.Item) -> URL {
        // Allow room in NAME_MAX even for imports with a 255-byte filename.
        var stem = URL(fileURLWithPath: item.asset.name).deletingPathExtension().lastPathComponent
        while stem.utf8.count > 175 { stem.removeLast() }
        return exports.appendingPathComponent("\(stem)-\(item.id.uuidString).\(job.fileExtension)")
    }

    func discover() throws -> ExportJob? {
        var s = stat()
        if lstat(root.path, &s) != 0, errno == ENOENT { return nil }
        try verifyDirectory(root)
        for child in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            // These namespaces never contain an executable job: capture not committed, or already discarded.
            let name = child.lastPathComponent
            if ["draft-", "discard-"].contains(where: { name.hasPrefix($0) && UUID(uuidString: String(name.dropFirst($0.count))) != nil }) {
                try files.removeItem(at: child); continue
            }
            guard let id = UUID(uuidString: name), name == id.uuidString else { continue }
            do {
                try verifyDirectory(child)
                let job: ExportJob = try read(child.appendingPathComponent("job.json"))
                guard job.id == id, job.version == 1, !job.items.isEmpty,
                      Set(job.items.map(\.id)).count == job.items.count, job.items.allSatisfy({ $0.asset.hasSafeNames }),
                      BatchFormat.available(for: job.items.map(\.asset)).contains(job.format), job.format.accepts(job.options, job.originalOptions) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return job
            } catch { throw UnreadableExportJob(id: id, directory: child) }
        }
        return nil
    }

    func create(assets: [ImportedAsset], format: BatchFormat, options: RenderExportOptions, originalOptions: OriginalConversionOptions,
                sourceRoot: URL, unsaved: Set<UUID>, editor: NativeEdits?, fromEditor: Bool) throws -> ExportJob {
        guard try discover() == nil else { throw EditStorageError("Resume or cancel the interrupted export first.") }
        let job = ExportJob(version: 1, id: UUID(), items: assets.map { .init(id: UUID(), asset: $0) }, format: format,
                            options: options, originalOptions: originalOptions, fromEditor: fromEditor)
        var folder = root
        try privateDirectory(folder)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let draft = root.appendingPathComponent("draft-" + job.id.uuidString)
        try privateDirectory(draft)
        defer { try? files.removeItem(at: draft) }
        let store = AssetStore(root: sourceRoot)
        for item in job.items {
            let folder = draft.appendingPathComponent(item.id.uuidString)
            try privateDirectory(folder)
            let request: ExportRequest
            do {
                let asset = item.asset
                guard asset.hasSafeNames, store.validatedAsset(in: asset.sourceURL(in: sourceRoot).deletingLastPathComponent()) == asset else {
                    throw EditStorageError("The imported source no longer matches the library.")
                }
                let stamp = try ExportSourceStamp(asset.sourceURL(in: sourceRoot))
                var recipe = ExportJobRecipe.empty
                if format.rendered != nil {
                    guard !unsaved.contains(asset.id) else { throw EditStorageError("Pending edits could not be saved. No older recipe was exported.") }
                    let loaded = try store.loadEdits(for: asset)
                    recipe = ExportJobRecipe(loaded.content)
                    if let editor, editor.assetID == asset.id, fromEditor { recipe = .current(editor) }
                }
                request = ExportRequest(source: stamp, recipe: recipe)
            } catch {
                if let pause = ExportPaused.forDisk(error) { throw pause }
                try write(ExportOutcome.failed(error.localizedDescription), folder.appendingPathComponent("result.json")); continue
            }
            try write(request, folder.appendingPathComponent("request.json"))
        }
        try write(job, draft.appendingPathComponent("job.json"))
        try files.moveItem(at: draft, to: dir(job))
        return job
    }

    func input(_ job: ExportJob, _ item: ExportJob.Item, sourceRoot: URL) throws -> LoadedEdits {
        try verify(job, item)
        let request: ExportRequest = try read(dir(job, item).appendingPathComponent("request.json"))
        guard try ExportSourceStamp(item.asset.sourceURL(in: sourceRoot)) == request.source else {
            throw EditStorageError("The source changed after this export was requested.")
        }
        return LoadedEdits(data: nil, content: request.recipe.content)
    }

    func snapshot(_ job: ExportJob, _ item: ExportJob.Item) throws -> ExportJobSnapshot? {
        let url = dir(job, item).appendingPathComponent("snapshot.json")
        return try AssetStore.readIfPresent(url).map { try JSONDecoder().decode(ExportJobSnapshot.self, from: $0) }
    }
    func bind(_ snapshot: ExportJobSnapshot, job: ExportJob, item: ExportJob.Item) throws {
        if let existing = try self.snapshot(job, item) {
            guard existing == snapshot else { throw EditStorageError("The export snapshot changed. No saved bands were reused.") }
            return
        }
        try write(snapshot, dir(job, item).appendingPathComponent("snapshot.json"))
    }

    func hasWork(_ job: ExportJob, _ item: ExportJob.Item) throws -> Bool {
        try verify(job, item)
        let folder = work(job, item)
        var s = stat()
        if lstat(folder.path, &s) != 0, errno == ENOENT { return false }
        try verifyDirectory(folder)
        return try !files.contentsOfDirectory(atPath: folder.path).isEmpty
    }

    func stagedURL(_ job: ExportJob, _ item: ExportJob.Item) throws -> URL {
        try verify(job, item)
        let folder = work(job, item)
        try privateDirectory(folder)
        return folder.appendingPathComponent("completed." + job.fileExtension)
    }
    private func regular(_ url: URL) throws -> stat? {
        var s = stat()
        if lstat(url.path, &s) != 0 {
            if errno == ENOENT { return nil }; throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard s.st_mode & S_IFMT == S_IFREG, s.st_size > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return s
    }
    private func requestDigest(_ job: ExportJob, _ item: ExportJob.Item) throws -> String {
        let folder = dir(job, item)
        var hash = SHA256()
        for url in [dir(job).appendingPathComponent("job.json"), folder.appendingPathComponent("request.json"),
                    folder.appendingPathComponent(job.format.rendered != nil ? "snapshot.json" : "source.json")] {
            hash.update(data: try AssetStore.readBounded(url))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func validateOriginal(_ job: ExportJob, _ item: ExportJob.Item, sourceRoot: URL, expectedRevision: String? = nil) throws {
        let digest = try AppleRAW.sourceHash(item.asset.sourceURL(in: sourceRoot)) { try Task.checkCancellation() }
        if let expectedRevision, digest != expectedRevision { throw EditStorageError("The imported original no longer matches its export snapshot.") }
        let url = dir(job, item).appendingPathComponent("source.json")
        if let data = try AssetStore.readIfPresent(url) {
            guard try JSONDecoder().decode(String.self, from: data) == digest else { throw EditStorageError("The original source changed.") }
        } else { try write(digest, url) }
    }

    func seal(_ job: ExportJob, _ item: ExportJob.Item, staged: URL, warnings: [String]) throws {
        let output = try stagedURL(job, item)
        if staged != output {
            // Compatibility engines return their own finished URL rather than using job.outputURL.
            try files.copyItem(at: staged, to: output)
        }
        guard let s = try regular(output), s.st_nlink == 1 else { throw CocoaError(.fileReadCorruptFile) }
        let file = try ExportSourceStamp(output)
        let digest = try AppleRAW.sourceHash(output) { try Task.checkCancellation() }
        try write(ExportSeal(itemID: item.id, requestDigest: try requestDigest(job, item), file: file, digest: digest, warnings: warnings),
                  dir(job, item).appendingPathComponent("ready.json"))
    }
    func verifiedStaged(_ job: ExportJob, _ item: ExportJob.Item) throws -> [String]? {
        let output = try stagedURL(job, item), folder = dir(job, item)
        guard let data = try AssetStore.readIfPresent(folder.appendingPathComponent("ready.json")) else {
            // Killed between engine publication and sealing. Restart only the uncommitted encode.
            if let s = try regular(output) {
                guard s.st_nlink == 1 else { throw CocoaError(.fileReadCorruptFile) }
                try files.removeItem(at: output)
            }
            return nil
        }
        let seal = try JSONDecoder().decode(ExportSeal.self, from: data)
        var links = 1
        if try linked(output, folder.appendingPathComponent("receipt")) { links += 1 }
        if try linked(output, destination(job, item)) { links += 1 }
        guard let s = try regular(output), try ExportSourceStamp(output) == seal.file, Int(s.st_nlink) == links, seal.itemID == item.id,
              try requestDigest(job, item) == seal.requestDigest,
              try AppleRAW.sourceHash(output, checkCancellation: { try Task.checkCancellation() }) == seal.digest else {
            throw EditStorageError("The private encoded file no longer matches the export job.")
        }
        return seal.warnings
    }
    private func linked(_ a: URL, _ b: URL) throws -> Bool {
        guard let x = try regular(a), let y = try regular(b) else { return false }
        return x.st_dev == y.st_dev && x.st_ino == y.st_ino
    }
    private func linkOnce(_ from: URL, _ to: URL) throws {
        if link(from.path, to.path) == 0 { return }
        let code = errno
        if code == EEXIST, try linked(from, to) { return }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    func outcome(_ job: ExportJob, _ item: ExportJob.Item) throws -> ExportOutcome? {
        try verify(job, item)
        let folder = dir(job, item), receipt = folder.appendingPathComponent("receipt")
        let dest = destination(job, item)
        if let data = try AssetStore.readIfPresent(folder.appendingPathComponent("result.json")) {
            let value = try JSONDecoder().decode(ExportOutcome.self, from: data)
            if case .saved = value {
                let seal: ExportSeal = try read(folder.appendingPathComponent("ready.json"))
                guard try linked(receipt, dest), try ExportSourceStamp(receipt) == seal.file else {
                    return .failed("The published file was moved or replaced.")
                }
            }
            return value
        }
        // Killed after publishing but before recording success. Do not decode or publish again.
        if try linked(receipt, dest) {
            guard let warnings = try verifiedStaged(job, item) else { throw CocoaError(.fileReadCorruptFile) }
            try record(.saved(warnings), job, item)
            return .saved(warnings)
        }
        return nil
    }
    func publish(_ job: ExportJob, _ item: ExportJob.Item, staged: URL, warnings: [String]) throws -> URL {
        let receipt = dir(job, item).appendingPathComponent("receipt"), dest = destination(job, item)
        let seal: ExportSeal = try read(dir(job, item).appendingPathComponent("ready.json"))
        guard staged == (try stagedURL(job, item)), seal.itemID == item.id, try ExportSourceStamp(staged) == seal.file,
              try requestDigest(job, item) == seal.requestDigest else { throw CocoaError(.fileReadCorruptFile) }
        try files.createDirectory(at: exports, withIntermediateDirectories: true)
        var s = stat()
        guard lstat(exports.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileWriteInvalidFileName) }
        try linkOnce(staged, receipt)
        try linkOnce(receipt, dest)
        try record(.saved(warnings), job, item)
        return dest
    }
    func record(_ outcome: ExportOutcome, _ job: ExportJob, _ item: ExportJob.Item) throws {
        try write(outcome, dir(job, item).appendingPathComponent("result.json"))
        let folder = work(job, item)
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
    }
    func discard(_ job: ExportJob) throws {
        try verifyDirectory(root); try verifyDirectory(dir(job))
        let owned: ExportJob = try read(dir(job).appendingPathComponent("job.json"))
        guard owned == job else { throw EditStorageError("The interrupted job changed. Its files were kept.") }
        try discard(id: job.id)
    }

    func discard(_ problem: UnreadableExportJob) throws {
        try verifyDirectory(root)
        let actual = UnreadableExportJob(id: problem.id, directory: root.appendingPathComponent(problem.id.uuidString))
        guard problem.entry?.privateOwned == true else { throw EditStorageError("Cannot verify ownership of this interrupted job. Its files were not touched.") }
        guard problem.entry == actual.entry, problem.manifest == actual.manifest else {
            throw EditStorageError("The interrupted job changed. Review the replacement before discarding it.")
        }
        try discard(id: problem.id)
    }

    private func discard(id: UUID) throws {
        // Rename the UUID entry itself, never follow its contents to locate cleanup targets.
        try verifyDirectory(root)
        let owned = root.appendingPathComponent(id.uuidString), trash = root.appendingPathComponent("discard-" + id.uuidString)
        if renamex_np(owned.path, trash.path, UInt32(RENAME_EXCL)) == 0 {
            try files.removeItem(at: trash)
        } else {
            let code = errno
            guard code == ENOSPC || code == EDQUOT else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            // A full volume can refuse even a rename. Invalidate the manifest before removing this job in place.
            var s = stat()
            if lstat(owned.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR {
                let manifest = owned.appendingPathComponent("job.json")
                if unlink(manifest.path) != 0, errno != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            }
            try files.removeItem(at: owned)
        }
    }
}
