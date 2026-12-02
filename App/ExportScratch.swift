import Darwin
import Foundation

// Interactive jobs live in Application Support. Direct engine callers use purgeable scratch.
enum ExportScratch {
    private static let namespace = "X3FuseBounded-v1"

    static func make(in temporary: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let root = temporary.appendingPathComponent(namespace, isDirectory: true)
        if mkdir(root.path, 0o700) != 0, errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard ownedDirectory(root) else { throw CocoaError(.fileWriteNoPermission) }
        let job = root.appendingPathComponent("\(getpid())-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(job.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return job
    }

    static func purgeAbandoned(in temporary: URL = FileManager.default.temporaryDirectory) {
        for url in ownedChildren(of: temporary.appendingPathComponent(namespace, isDirectory: true)) {
            let parts = url.lastPathComponent.split(separator: "-", maxSplits: 1)
            guard parts.count == 2, deadProcess(parts[0]), UUID(uuidString: String(parts[1])) != nil else { continue }
            try? FileManager.default.removeItem(at: url)
        }
        purgeDeadPublications(in: temporary)
    }

    static func purgeDeadPublications(in directory: URL) {
        for url in ownedChildren(of: directory.appendingPathComponent("X3FusePublish-v1", isDirectory: true)) {
            let entry = url.lastPathComponent
            guard entry.hasPrefix(".x3fuse-"), entry.hasSuffix(".partial") else { continue }
            let parts = entry.dropFirst(8).dropLast(8).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2, deadProcess(parts[0]), UInt64(parts[1]) != nil,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: url.path), names.isEmpty || names == ["output"] else { continue }
            if !names.isEmpty {
                let output = url.appendingPathComponent("output")
                var node = stat()
                guard lstat(output.path, &node) == 0, node.st_mode & S_IFMT == S_IFREG else { continue }
                _ = unlink(output.path)
            }
            _ = rmdir(url.path)
        }
    }

    private static func ownedChildren(of root: URL) -> [URL] {
        guard ownedDirectory(root), let items = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return items.filter(ownedDirectory)
    }

    private static func ownedDirectory(_ url: URL) -> Bool {
        var node = stat()
        return lstat(url.path, &node) == 0 && node.st_mode & S_IFMT == S_IFDIR && node.st_uid == getuid()
    }

    private static func deadProcess(_ text: Substring) -> Bool {
        guard let pid = pid_t(text), pid > 0, String(pid) == text else { return false }
        return kill(pid, 0) == -1 && errno == ESRCH
    }
}
