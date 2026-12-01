import XCTest
@testable import X3FuseNative

final class VolumeImportTests: XCTestCase {
    func testCancelledScanDoesNotReadTheFolder() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AssetLibrary().volumeCandidates(in: URL(fileURLWithPath: "/does-not-exist"))
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError { }
    }

    func testCardScanFindsNestedOriginalsButDoesNotFollowLinks() async throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let card = temp.appendingPathComponent("card")
        let dcim = card.appendingPathComponent("DCIM/100CAM")
        try fm.createDirectory(at: dcim, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        for name in ["one.JPG", "two.X3F", "sidecar.json", ".hidden.jpg"] {
            try Data().write(to: dcim.appendingPathComponent(name))
        }
        try fm.createDirectory(at: card.appendingPathComponent("not-a-file.jpg"), withIntermediateDirectories: false)
        let outside = temp.appendingPathComponent("outside.jpg")
        try Data().write(to: outside)
        try fm.createSymbolicLink(at: card.appendingPathComponent("linkedDir"), withDestinationURL: temp)
        try fm.createSymbolicLink(at: dcim.appendingPathComponent("linked.jpg"), withDestinationURL: outside)
        let library = AssetLibrary()
        let entries = try await library.volumeCandidates(in: card)
        XCTAssertEqual(entries.map(\.url.lastPathComponent).sorted(), ["one.JPG", "two.X3F"])
        XCTAssertTrue(entries.allSatisfy { $0.error == nil })
        do {
            _ = try await library.volumeCandidates(in: card.appendingPathComponent("linkedDir"))
            XCTFail("A symlink must not be accepted as the root.")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadInvalidFileName) }
    }
}
