import Photos
import UniformTypeIdentifiers
import XCTest
@testable import X3FuseNative

final class PhotoImportTests: XCTestCase {
    private let jpeg = PhotoOriginal(kind: .photo, filename: "IMG_1234.JPG", typeIdentifier: UTType.jpeg.identifier)
    private let raw = PhotoOriginal(kind: .alternatePhoto, filename: "IMG_1234.DNG", typeIdentifier: "public.data")
    private let rendered = PhotoOriginal(kind: .fullSizePhoto, filename: "edited.JPG", typeIdentifier: UTType.jpeg.identifier)

    private func selectedIndex(_ resources: [PhotoOriginal]) throws -> Int {
        try PhotoOriginal.select(from: resources, stagingIn: FileManager.default.temporaryDirectory).index
    }

    func testImportsRAWRegardlessOfPairOrderAndIgnoresRenditions() throws {
        XCTAssertEqual(try selectedIndex([rendered, jpeg, raw]), 2)
        XCTAssertEqual(try selectedIndex([raw, jpeg]), 0)
        XCTAssertEqual(try selectedIndex([rendered, jpeg]), 1)
        XCTAssertThrowsError(try selectedIndex([rendered]))
    }

    func testRAWBadgeRecognizesOriginalsNotRenditions() {
        let renderedRAW = PhotoOriginal(kind: .fullSizePhoto, filename: "edited.dng", typeIdentifier: UTType.rawImage.identifier)
        let mislabeled = PhotoOriginal(kind: .alternatePhoto, filename: "camera.dng", typeIdentifier: UTType.jpeg.identifier)
        XCTAssertFalse([jpeg, rendered, renderedRAW, mislabeled].contains(where: \.isRawOriginal))
        XCTAssertTrue([jpeg, raw].contains(where: \.isRawOriginal), "A RAW+JPEG capture gets R even when the RAW is the alternate.")
    }

    func testMultipleRAWOriginalsAreAmbiguousInEitherOrder() {
        let primary = PhotoOriginal(kind: .photo, filename: "primary.DNG", typeIdentifier: UTType.rawImage.identifier)
        XCTAssertThrowsError(try selectedIndex([primary, raw]))
        XCTAssertThrowsError(try selectedIndex([raw, primary]))
    }

    func testUnknownOrMisnamedRawCannotFallBackToJPEG() {
        let unknown = PhotoOriginal(kind: .alternatePhoto, filename: "camera.unknownraw", typeIdentifier: UTType.rawImage.identifier)
        let mislabeled = PhotoOriginal(kind: .alternatePhoto, filename: "camera.jpg", typeIdentifier: UTType.rawImage.identifier)
        let opaque = PhotoOriginal(kind: .alternatePhoto, filename: "camera.unknownraw", typeIdentifier: UTType.data.identifier)
        let disguisedJPEG = PhotoOriginal(kind: .alternatePhoto, filename: "camera.dng", typeIdentifier: UTType.jpeg.identifier)
        for alternate in [unknown, mislabeled, opaque, disguisedJPEG] {
            XCTAssertThrowsError(try selectedIndex([jpeg, alternate]))
        }
    }

    func testReopenMatchesOnlyExactPhotosIdentityWithoutChangingSavedCopies() {
        func copy(_ identifier: String?) -> ImportedAsset {
            ImportedAsset(id: UUID(), name: "IMG_0001.DNG", sourceName: "source.dng", importedAt: .now, photoIdentifier: identifier)
        }
        let oldFileImport = copy(nil), edited = copy("photo-a"), olderCopy = copy("photo-a"), other = copy("photo-b")
        let matches = savedPhotoCopies(for: ["photo-a", "unseen"], in: [oldFileImport, other, edited, olderCopy])
        XCTAssertEqual(matches, ["photo-a": edited])
        XCTAssertEqual(savedPhotoCopies(in: [oldFileImport, other, edited, olderCopy]), ["photo-a": edited, "photo-b": other])
        XCTAssertTrue(savedPhotoCopies(for: ["photo-a"], in: [oldFileImport]).isEmpty)
    }

    func testSelectionUsesIdentifiersInTapOrderEvenIfAlbumChanges() {
        let reordered = ["new", "third", "second", "first"]
        XCTAssertEqual(photosInSelectionOrder(["first", "third"], fetched: reordered, id: \.self), ["first", "third"])
        XCTAssertNil(photosInSelectionOrder(["first", "removed"], fetched: reordered, id: \.self))
    }

    func testStagingUsesUnchangedFilenameInPrivateDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let name = "Sang's 사진 #2 %.DNG"
        let original = PhotoOriginal(kind: .photo, filename: name, typeIdentifier: UTType.rawImage.identifier)
        let url = try original.stagedURL(in: directory)
        XCTAssertEqual(url.lastPathComponent, name)
        XCTAssertEqual(url.deletingLastPathComponent(), directory)
        for name in ["", ".", "..", "../escape.DNG", "dir/name.JPG", "/private/name.JPG", "a\\b.DNG", "a\0b.JPG"] {
            let invalid = PhotoOriginal(kind: .photo, filename: name, typeIdentifier: UTType.image.identifier)
            XCTAssertThrowsError(try invalid.stagedURL(in: directory))
        }
    }
}
