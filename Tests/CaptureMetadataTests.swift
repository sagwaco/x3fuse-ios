import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import X3FuseNative

final class CaptureMetadataTests: XCTestCase {
    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func jpeg(in dir: URL, tagged: Bool) throws -> URL {
        let url = dir.appendingPathComponent("camera.jpg")
        let image = try XCTUnwrap(CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 1,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: try XCTUnwrap(CGDataProvider(data: Data([128]) as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        var properties: [CFString: Any] = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFDateTime: "2020:10:05 00:00:00"]]
        if tagged {
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFMake: "Test", kCGImagePropertyTIFFModel: "Test Camera"]
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifLensModel: "Example lens", kCGImagePropertyExifFNumber: 2.8,
                kCGImagePropertyExifISOSpeedRatings: [400], kCGImagePropertyExifExposureTime: 0.008, kCGImagePropertyExifFocalLength: 50,
                kCGImagePropertyExifDateTimeOriginal: "2021:11:07 01:11:45", kCGImagePropertyExifBodySerialNumber: "private-serial"] as [CFString: Any]
            properties[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 22.54, kCGImagePropertyGPSLatitudeRef: "N"] as [CFString: Any]
        }
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    private let taggedFields: [CaptureField: String] = [.camera: "Test Camera", .lens: "Example lens", .iso: "400",
        .aperture: "f/2.8", .shutter: "1/125 s", .focal: "50 mm", .date: "2021-11-07 01:11:45"]

    func testOnlyCaptureTagsAreExposed() async throws {
        let dir = try scratch(), store = AssetStore(root: dir.appendingPathComponent("Assets"))
        let photo = try store.importFile(jpeg(in: dir, tagged: true))
        let details = await CaptureMetadataReader.shared.read(photo, root: store.root)
        XCTAssertEqual(details, taggedFields)
        let noTags = try store.importFile(jpeg(in: dir, tagged: false))
        let empty = await CaptureMetadataReader.shared.read(noTags, root: store.root)
        XCTAssertEqual(empty, [:], "Do not substitute the TIFF modification or library import date")
    }

    func testEmbeddedCaptureNeedsNoSensorPixels() async throws {
        let dir = try scratch(), store = AssetStore(root: dir.appendingPathComponent("Assets"))
        let preview = try Data(contentsOf: jpeg(in: dir, tagged: true))
        // A real JPEG in an X3F section directory, with no sensor plane or CAMF to decode.
        var bytes = Data("FOVb".utf8)
        func word(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) } }
        word(0x20000); bytes.append(Data(count: 32))
        bytes.append(contentsOf: "SECi".utf8); word(0x20000); word(2); word(18); word(1); word(1); word(0)
        bytes.append(preview)
        let directory = UInt32(bytes.count)
        bytes.append(contentsOf: "SECd".utf8); word(0x20000); word(1); word(40); word(directory - 40); word(0); word(directory)
        let url = dir.appendingPathComponent("fixture.x3f")
        try bytes.write(to: url)
        let asset = try store.importFile(url)
        let fields = await CaptureMetadataReader.shared.read(asset, root: store.root)
        XCTAssertEqual(fields, taggedFields)
        XCTAssertEqual(try Data(contentsOf: asset.sourceURL(in: store.root)), bytes)
    }

    func testRealQuattroCaptureWhenFixtureIsProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["X3FUSE_CAPTURE_SIGMA"] else {
            throw XCTSkip("Set X3FUSE_CAPTURE_SIGMA to the real SDQH5085.X3F fixture (not distributed).")
        }
        let store = AssetStore(root: try scratch())
        let asset = try store.importFile(URL(fileURLWithPath: path))
        let fields = await CaptureMetadataReader.shared.read(asset, root: store.root)
        XCTAssertEqual(fields, [.camera: "SIGMA sd Quattro H", .lens: "50mm F1.4 DG HSM | Art 014", .iso: "100",
                                 .aperture: "f/5", .shutter: "1/200 s", .focal: "50 mm", .date: "2017-04-25 10:25:29"])
    }
}
