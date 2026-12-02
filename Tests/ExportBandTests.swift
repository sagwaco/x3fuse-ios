import XCTest
import ImageIO
import CoreImage
@testable import X3FuseNative

final class ExportBandTests: XCTestCase {
    private func fixture() throws -> (URL, URL, ExportBands.Inspection) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("original.png"), spool = root.appendingPathComponent("source.rgb32f")
        let ci = CIImage(color: .red).cropped(to: CGRect(x: 0,y: 0,width: 67,height: 51))
        try CIContext().writePNGRepresentation(of: ci,to: url,format: .RGBA8,colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return (url,spool,try ExportBands.inspect(url: url,checkCancellation: {}))
    }

    func testResumeVerifiesCoverageAndRejectsCorruptionAndReplacedSource() throws {
        let (url,spool,source) = try fixture()
        func run(_ callback: (Int) throws -> Void = { _ in }) throws {
            try ExportBands.prepare(url: url,expected: source,spool: spool,bandRows: 7,availableMemory: { .max },
                                    checkCancellation: {},checkpoint: callback)
        }
        XCTAssertThrowsError(try run { _ in throw CancellationError() }) { XCTAssertTrue($0 is CancellationError) }
        let expected = try ImageSourceDecoder.decode(url: url,availableMemory: .max,mode: .full,checkCancellation: {})
        let prefix = try Data(contentsOf: spool)
        XCTAssertEqual(prefix.count, 67*7*12)
        let tail = try FileHandle(forWritingTo: spool)
        try tail.seekToEnd(); try tail.write(contentsOf: Data(repeating: 0xaa,count: 157)); try tail.close()
        try run()
        let result = try Data(contentsOf: spool)
        XCTAssertTrue(result.starts(with: prefix)); XCTAssertEqual(result.count, 67*51*12)
        result.withUnsafeBytes { bytes in
            for p in 0..<(67*51) { for c in 0..<3 {
                XCTAssertEqual(bytes.loadUnaligned(fromByteOffset: 12*p+4*c,as: UInt32.self), expected.rgba[4*p+c].bitPattern)
            } }
        }
        var resumed = [Int]()
        try run { resumed.append($0) }; XCTAssertEqual(resumed,[51])
        var corrupt = result; corrupt[4] ^= 1; try corrupt.write(to: spool)
        XCTAssertThrowsError(try run())
        XCTAssertEqual(try Data(contentsOf: spool),corrupt)
        try result.write(to: spool); try Data([0]).write(to: url)
        XCTAssertThrowsError(try run()); XCTAssertEqual(try Data(contentsOf: spool),result)
    }

    func testUnknownHeadroomAndUnsafeSpoolDoNotModifyOriginal() throws {
        let (url,spool,source) = try fixture(), original = try Data(contentsOf: url)
        func run(_ budget: UInt64) throws {
            try ExportBands.prepare(url: url,expected: source,spool: spool,bandRows: 3,availableMemory: { budget },
                                    checkCancellation: {},checkpoint: { _ in })
        }
        XCTAssertThrowsError(try run(0)) { XCTAssertTrue($0 is ExportBands.ResourceLimit) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.path))
        try FileManager.default.createSymbolicLink(at: spool,withDestinationURL: url)
        XCTAssertThrowsError(try run(.max)); XCTAssertEqual(try Data(contentsOf: url),original)
        try FileManager.default.removeItem(at: spool)
        try FileManager.default.linkItem(at: url,to: spool)
        XCTAssertThrowsError(try run(.max)); XCTAssertEqual(try Data(contentsOf: url),original)
    }
}
