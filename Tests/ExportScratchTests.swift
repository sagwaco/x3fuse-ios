import XCTest
@testable import X3FuseNative

final class ExportScratchTests: XCTestCase {
    func testOnlyAbandonedPrivateScratchIsPurged() throws {
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let live = try ExportScratch.make(in: root)
        let other = root.appendingPathComponent("untouched")
        try Data([0xA5]).write(to: other)
        let dead = live.deletingLastPathComponent().appendingPathComponent("2147483647-\(UUID().uuidString)")
        try files.createDirectory(at: dead, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: dead.appendingPathComponent("link"), withDestinationURL: other)
        let publish = root.appendingPathComponent("X3FusePublish-v1")
        let partial = publish.appendingPathComponent(".x3fuse-2147483647-0.partial")
        try files.createDirectory(at: partial, withIntermediateDirectories: true)
        try files.linkItem(at: other, to: partial.appendingPathComponent("output"))
        let unknown = publish.appendingPathComponent(".x3fuse-2147483647-1.partial")
        try files.createDirectory(at: unknown, withIntermediateDirectories: false)
        try Data([1]).write(to: unknown.appendingPathComponent("foreign"))
        let link = live.deletingLastPathComponent().appendingPathComponent("2147483647-\(UUID().uuidString)")
        try files.createSymbolicLink(at: link, withDestinationURL: unknown)
        ExportScratch.purgeAbandoned(in: root)
        XCTAssertFalse(files.fileExists(atPath: dead.path)); XCTAssertFalse(files.fileExists(atPath: partial.path))
        XCTAssertTrue(files.fileExists(atPath: live.path)); XCTAssertTrue(files.fileExists(atPath: link.path))
        XCTAssertEqual(try Data(contentsOf: other), Data([0xA5]))
        XCTAssertEqual(try Data(contentsOf: unknown.appendingPathComponent("foreign")), Data([1]))
    }
}
