import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import X3FuseNative

final class LibraryTests: XCTestCase {
    private func asset(_ name: String, _ ext: String, _ seconds: TimeInterval) -> ImportedAsset {
        ImportedAsset(id: UUID(), name: name, sourceName: "source.\(ext)", importedAt: Date(timeIntervalSince1970: seconds))
    }

    func testQueryFiltersSearchesAndSorts() {
        let assets = [asset("IMG_10.X3F", "x3f", 1), asset("img_2.dng", "dng", 3),
                      asset("Beach.jpg", "jpg", 2), asset("Stack.X3I", "x3i", 4)]
        XCTAssertEqual(LibraryQuery().apply(assets).map(\.name), ["Stack.X3I", "img_2.dng", "Beach.jpg", "IMG_10.X3F"])
        XCTAssertEqual(LibraryQuery(sort: .oldest).apply(assets).map(\.name).first, "IMG_10.X3F")
        XCTAssertEqual(LibraryQuery(sort: .name).apply(assets).map(\.name), ["Beach.jpg", "img_2.dng", "IMG_10.X3F", "Stack.X3I"])
        XCTAssertEqual(LibraryQuery(kind: .sigma, sort: .name).apply(assets).map(\.name), ["IMG_10.X3F", "Stack.X3I"])
        XCTAssertEqual(LibraryQuery(kind: .dng).apply(assets).map(\.name), ["img_2.dng"])
        XCTAssertEqual(LibraryQuery(kind: .photo).apply(assets).map(\.name), ["Beach.jpg"])
        XCTAssertEqual(LibraryQuery(search: " img ").apply(assets).count, 2)
        XCTAssertEqual(LibraryQuery().apply(assets) { $0.isDNG }.map(\.name), ["img_2.dng"])
    }

    func testRawAndEditedBadgesAreIndependent() {
        for ext in ["X3F", "x3i", "dng", "arw", "nef", "jpg", "HEIC", "png", "tiff"] {
            let photo = asset("Test.\(ext)", ext, 0)
            let raw = ["X3F", "x3i", "dng", "arw", "nef"].contains(ext)
            XCTAssertEqual(ThumbnailBadges(asset: photo, editedIDs: [UUID()]).spoken, raw ? "RAW" : "", ext)
            XCTAssertEqual(ThumbnailBadges(asset: photo, editedIDs: [photo.id]).spoken, raw ? "RAW, Edited" : "Edited", ext)
        }
    }

    func testSelectAllAndExportUseOnlyVisibleImages() {
        let library = [asset("a.dng", "dng", 4), asset("b.x3f", "x3f", 3), asset("c.dng", "dng", 2), asset("d.jpg", "jpg", 1)]
        let visible = LibraryQuery(kind: .dng).apply(library)
        // One hidden image is already chosen, and the count equals the visible count, but not all visible are chosen.
        var chosen: Set<UUID> = [library[1].id, library[0].id]
        XCTAssertEqual(chosen.count, visible.count)
        XCTAssertFalse(LibrarySelection.allChosen(chosen, visible: visible))
        XCTAssertEqual(LibrarySelection.targets(chosen, visible: visible, library: library).map(\.name), ["a.dng"])

        chosen = LibrarySelection.toggleAll(chosen, visible: visible)
        XCTAssertTrue(LibrarySelection.allChosen(chosen, visible: visible))
        XCTAssertEqual(LibrarySelection.targets(chosen, visible: visible, library: library).map(\.name), ["a.dng", "c.dng"])

        chosen = LibrarySelection.toggleAll(chosen, visible: visible)
        XCTAssertEqual(chosen, [library[1].id], "Deselect All leaves hidden choices alone.")
        XCTAssertEqual(LibrarySelection.targets(chosen, visible: visible, library: library), [])
        XCTAssertFalse(LibrarySelection.allChosen([], visible: []))
    }

    func testThumbnailSourcePolicyNeverAsksImageIOToDecodeRAW() {
        func source(_ ext: String) -> ThumbnailLoader.Source { ThumbnailLoader.source(for: URL(fileURLWithPath: "a.\(ext)")) }
        for ext in ["x3f", "X3I"] { XCTAssertEqual(source(ext), .sigma, ext) }
        for ext in ["dng", "DNG", "cr3", "nef", "arw", "raf", "xyz", ""] { XCTAssertEqual(source(ext), .raw, ext) }
        for ext in ["jpg", "jpeg", "heic", "png", "tif", "tiff"] { XCTAssertEqual(source(ext), .raster, ext) }

        let raw = ThumbnailLoader.options(for: .raw, maxPixelSize: 384)
        XCTAssertEqual(raw[kCGImageSourceCreateThumbnailFromImageIfAbsent] as? Bool, false)
        XCTAssertEqual(raw[kCGImageSourceCreateThumbnailFromImageAlways] as? Bool, false)
        XCTAssertEqual(raw[kCGImageSourceThumbnailMaxPixelSize] as? Int, 384)
        let raster = ThumbnailLoader.options(for: .raster, maxPixelSize: 384)
        XCTAssertEqual(raster[kCGImageSourceCreateThumbnailFromImageAlways] as? Bool, true)
        XCTAssertEqual(raster[kCGImageSourceThumbnailMaxPixelSize] as? Int, 384)
    }

    /// A JPEG with a 160 px EXIF thumbnail must still give a sharp, bounded tile.
    private func writeJPEG(to url: URL, width: Int = 2000, height: Int = 1000) throws {
        let bytes = [UInt8](repeating: 200, count: width * height * 4)
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationEmbedThumbnail: true] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    func testRasterThumbnailDownsamplesFullImage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeJPEG(to: url)
        let thumbnail = try ThumbnailLoader.thumbnail(url, options: ThumbnailLoader.options(for: .raster, maxPixelSize: 384))
        XCTAssertEqual(thumbnail.width, 384)
        XCTAssertEqual(thumbnail.height, 192)
    }

    func testFailuresExpireInsteadOfPoisoningTheAsset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = ImportedAsset(id: UUID(), name: "a.jpg", sourceName: "source.jpg", importedAt: Date())
        let other = ImportedAsset(id: UUID(), name: "b.jpg", sourceName: "source.jpg", importedAt: Date())
        let remembering = ThumbnailLoader(retryAfter: .seconds(600))
        let retrying = ThumbnailLoader(retryAfter: .zero)
        let missingResult = await remembering.image(for: missing, root: root)
        let otherResult = await retrying.image(for: other, root: root)
        XCTAssertNil(missingResult)
        XCTAssertNil(otherResult)
        for asset in [missing, other] {
            let url = asset.sourceURL(in: root)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeJPEG(to: url, width: 64, height: 32)
        }
        let remembered = await remembering.image(for: missing, root: root)
        let retried = await retrying.image(for: other, root: root)
        XCTAssertNil(remembered, "A recent failure is not retried during fast scrolling.")
        XCTAssertNotNil(retried, "An expired failure is retried.")
    }
}
