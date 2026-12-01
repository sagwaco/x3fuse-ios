import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import X3FuseNative

final class ImageSourceTests: XCTestCase {
    private func fixture(_ type: UTType, width: Int = 64, height: Int = 48) throws -> URL {
        // Midtone red on top, blue below: exposes nonlinear input, swapped rows and double orientation.
        let bytes = (0..<width * height).flatMap { (i: Int) -> [UInt8] in
            i / width < height / 2 ? [128, 0, 0, 255] : [0, 0, 128, 255]
        }
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData)), decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(try XCTUnwrap(type.preferredFilenameExtension))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testPhotoContentAndLinearColor() throws {
        for type: UTType in [.jpeg, .tiff, .png, .heic] {
            let url = try fixture(type)
            let decoded = try ImageSourceDecoder.decode(url: url, availableMemory: .max, mode: .full, checkCancellation: {})
            XCTAssertEqual(decoded.metadata.decoderIdentity, "apple-imageio-v1:\(type.identifier)")
            XCTAssertEqual(decoded.metadata.originalWidth, 64)
            XCTAssertEqual(decoded.metadata.originalHeight, 48)
            XCTAssertEqual(decoded.metadata.orientation, 6)
            XCTAssertEqual(decoded.rgba[0], 0.216, accuracy: 0.025)
            XCTAssertEqual(decoded.rgba[decoded.rgba.count - 2], 0.216, accuracy: 0.025)
        }
    }

    func testDuplicateOriginalRecoversWithoutEditsOrPhotoIdentifier() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let store = AssetStore(root: root.appendingPathComponent("Assets")), library = AssetLibrary(store: store)
        let source = try fixture(.jpeg)
        let name = "Original.\(source.pathExtension.uppercased())", photoID = "local-asset/L0/001"
        let original = try await library.importFile(source, displayName: name, photoIdentifier: photoID)
        XCTAssertEqual(try store.list().first?.photoIdentifier, photoID)
        for unsafe in ["../escape.\(source.pathExtension)", "wrong.dng"] {
            XCTAssertThrowsError(try store.importFile(source, displayName: unsafe))
        }
        let edits = original.sourceURL(in: store.root).deletingLastPathComponent().appendingPathComponent("native-edits.json")
        let incompatible = Data("unsupported recipe".utf8)
        try incompatible.write(to: edits)
        let copy = try await library.duplicateOriginal(original)
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertEqual(copy.name, name)
        XCTAssertNil(copy.photoIdentifier)
        XCTAssertEqual(try Data(contentsOf: copy.sourceURL(in: store.root)), try Data(contentsOf: source))
        XCTAssertNil(try store.loadEdits(for: copy).data)
        XCTAssertEqual(try Data(contentsOf: edits), incompatible)
        XCTAssertEqual(Set(try store.list()), Set([original, copy]))
    }

    func testReadOnlyImportIsPrivateAndCancellationDiscardsPartialCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AssetStore(root: root.appendingPathComponent("Assets"))
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("locked.CR2")
        let bytes = Data(repeating: 0x7b, count: 2 * 1_048_576 + 13)
        try bytes.write(to: source)
        try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: source.path)
        let saved = try store.importFile(source)
        let copy = saved.sourceURL(in: store.root)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertEqual(try files.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try files.attributesOfItem(atPath: source.path)[.posixPermissions] as? Int, 0o444)
        let scratch = try AssetStore.stagingParent(beside: store.root)
        XCTAssertNotEqual(scratch, store.root, "An interrupted same-volume import must not strand RAW bytes in the durable library.")
        let preexisting = Set(try files.contentsOfDirectory(atPath: scratch.path))
        var interrupted = false
        var partial: URL?
        XCTAssertThrowsError(try store.importFile(source) {
            let pending = try files.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix(".import-") && !preexisting.contains($0.lastPathComponent) }?.appendingPathComponent("source.cr2")
            partial = pending
            if let pending, let written = (try? files.attributesOfItem(atPath: pending.path))?[.size] as? Int,
               written > 0, written < bytes.count { interrupted = true; throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(interrupted)
        XCTAssertFalse(files.fileExists(atPath: try XCTUnwrap(partial).deletingLastPathComponent().path))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: store.root.path), [saved.id.uuidString])
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testRecoverySkipsUnsafeNamesSymlinksAndOversizeManifests() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AssetStore(root: root.appendingPathComponent("Assets"))
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let source = root.appendingPathComponent("ok.jpg")
        try Data([1]).write(to: source)
        let asset = try store.importFile(source)
        let copy = asset.sourceURL(in: store.root), manifest = copy.deletingLastPathComponent().appendingPathComponent("asset.json")
        let original = try Data(contentsOf: manifest)
        for (name, sourceName) in [("../../escape.jpg", "source.jpg"), ("bad\\nphoto.jpg", "source.jpg"),
                                   ("okay.jpg", "../outside.jpg"), ("wrong.nef", "source.jpg")] {
            let modified = ImportedAsset(id: asset.id, name: name, sourceName: sourceName, importedAt: asset.importedAt)
            try JSONEncoder().encode(modified).write(to: manifest)
            XCTAssertEqual(try store.list(), [])
        }
        try Data(repeating: 0, count: 1_048_577).write(to: manifest)
        XCTAssertEqual(try store.list(), [])
        try original.write(to: manifest)
        XCTAssertEqual(try store.list(), [asset])
        try files.removeItem(at: copy)
        try files.createSymbolicLink(at: copy, withDestinationURL: source)
        XCTAssertEqual(try store.list(), [])
        XCTAssertThrowsError(try store.importFile(copy))
    }

    func testTransparentPNGFlattensInLinearLight() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try XCTUnwrap(CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: try XCTUnwrap(CGDataProvider(data: Data([255, 0, 0, 128, 255, 255, 255, 0]) as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let decoded = try ImageSourceDecoder.decode(url: url, availableMemory: .max, mode: .full, checkCancellation: {})
        XCTAssertEqual(decoded.rgba[0], 128 / 255.0, accuracy: 0.01)
        XCTAssertEqual(decoded.rgba[3], 1)
        XCTAssertEqual(Array(decoded.rgba[4...]), [0, 0, 0, 1])
    }

    func testRejectsMislabeledAndUnsupportedSources() throws {
        let url = try fixture(.png)
        for ext in ["arw", "jpeg", "dng"] {
            let bad = url.deletingPathExtension().appendingPathExtension(ext)
            defer { try? FileManager.default.removeItem(at: bad) }
            try FileManager.default.copyItem(at: url, to: bad)
            XCTAssertThrowsError(try ImageSourceDecoder.decode(url: bad, availableMemory: .max, mode: .preview, checkCancellation: {}))
        }
        XCTAssertThrowsError(try ImageSourceDecoder.decode(url: url, availableMemory: 0, mode: .preview, checkCancellation: {}))
        XCTAssertFalse(ImageSourceTypes.supports(URL(fileURLWithPath: "test.pdf")))
        for ext in ["X3F", "X3I", "DNG", "JPEG", "HEIC", "HEIF", "tif", "png", "arw", "cr2", "nef"] {
            XCTAssertTrue(ImageSourceTypes.supports(URL(fileURLWithPath: "test.\(ext)")), ext)
        }
    }

    func testPreviewJPEGPublicationIsNoReplaceAndCancellationSafe() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("preview.jpg")
        let frame = PixelFrame(width: 2, height: 1, bytesPerRow: 8, pixels: Data([255, 0, 128, 255, 255, 0, 128, 255]))
        XCTAssertThrowsError(try ImageSourcePreview.writeJPEG(frame, to: url) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
            throw CancellationError()
        })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        try ImageSourcePreview.writeJPEG(frame, to: url) {}
        let original = try Data(contentsOf: url)
        XCTAssertThrowsError(try ImageSourcePreview.writeJPEG(frame, to: url) {})
        XCTAssertThrowsError(try ImageSourcePreview.writeJPEG(frame, to: url) { throw CancellationError() })
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [url.lastPathComponent])
    }

    func testLargePhotoCanOnlyExportExplicitPreviewJPEG() async throws {
        // A 1-bit gray TIFF exercises the real >24MP boundary with a 3MB fixture.
        let width = 6000, height = 4001, stride = width / 8
        let bytes = Data(repeating: 255, count: stride * height)
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1,
            bytesPerRow: stride, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
            provider: try XCTUnwrap(CGDataProvider(data: bytes as CFData)), decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("tif")
        defer { try? FileManager.default.removeItem(at: url) }
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let asset = try AssetStore.application.importFile(url)
        defer { try? FileManager.default.removeItem(at: asset.sourceURL(in: AssetStore.application.root).deletingLastPathComponent()) }
        let engine = EngineWorker()
        defer { engine.releaseSession() }
        let info = try await engine.prepare(asset: asset)
        XCTAssertEqual(info.height, width)
        XCTAssertTrue(info.isProxy)
        XCTAssertFalse(info.canExportFullResolution)
        var wrong = info
        wrong.decoderIdentity = "another decoder"
        do {
            _ = try await engine.exportPreview(asset: asset, settings: info.defaultRecipe, source: wrong)
            XCTFail("Expected source check")
        } catch { XCTAssertTrue(error.localizedDescription.contains("changed")) }
        do {
            _ = try await engine.export(asset: asset, settings: info.defaultRecipe, format: .jpeg)
            XCTFail("Expected full export limit")
        } catch { XCTAssertTrue(error.localizedDescription.contains("24 megapixels")) }
        var edit = info.defaultRecipe
        edit.exposure = -2
        let out = try await engine.exportPreview(asset: asset, settings: edit, source: info).url
        defer { try? FileManager.default.removeItem(at: out) }
        let small = try ImageSourceDecoder.decode(url: out, availableMemory: .max, mode: .full, checkCancellation: {})
        XCTAssertEqual(small.metadata.height, 1536)
        XCTAssertEqual(small.metadata.width, 1024)
        XCTAssertTrue(out.lastPathComponent.contains("preview-1024x1536"))
        XCTAssertEqual(small.rgba[0], 0.25, accuracy: 0.015)
    }

    func testProxyEditRendersAndExportsFullResolutionFromOriginal() async throws {
        let url = try fixture(.jpeg, width: 3200, height: 80)
        let bytes = try Data(contentsOf: url)
        let asset = try AssetStore.application.importFile(url)
        let copy = asset.sourceURL(in: AssetStore.application.root)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        XCTAssertFalse(asset.isSigmaRAW)
        XCTAssertFalse(asset.isDNG)
        let engine = EngineWorker()
        defer { engine.releaseSession() }
        let info = try await engine.prepare(asset: asset)
        XCTAssertTrue(info.isProxy)
        XCTAssertTrue(info.canExportFullResolution)
        XCTAssertEqual(info.width, 80)
        XCTAssertEqual(info.height, 3200)
        var edit = info.defaultRecipe
        edit.exposure = 1
        edit["sharpen"] = 0
        let preview = try await engine.render(asset: asset, settings: edit).frame
        XCTAssertEqual(preview.height, 1536)
        let row = preview.bytesPerRow * (preview.height / 2)
        // Orientation 6 places the blue band on the left. +1 EV makes 128 sRGB about 176.
        XCTAssertEqual(Double(preview.pixels[row + preview.width / 4 * 4 + 2]), 176, accuracy: 6)
        XCTAssertEqual(Double(preview.pixels[row + preview.width * 3 / 4 * 4]), 176, accuracy: 6)
        for format: ExportFormat in [.jpeg, .tiff] {
            let out = try await engine.export(asset: asset, settings: edit, format: format).url
            defer { try? FileManager.default.removeItem(at: out) }
            let full = try ImageSourceDecoder.decode(url: out, availableMemory: .max, mode: .full, checkCancellation: {})
            XCTAssertEqual(full.metadata.orientation, 1)
            XCTAssertEqual(full.metadata.width, 80)
            XCTAssertEqual(full.metadata.height, 3200)
            let start = 80 * 1600 * 4
            XCTAssertEqual(full.rgba[start + 20 * 4 + 2], 0.432, accuracy: 0.035)
            XCTAssertEqual(full.rgba[start + 60 * 4], 0.432, accuracy: 0.035)
        }
        do {
            _ = try await engine.export(asset: asset, settings: edit, format: .dng)
            XCTFail("A regular photo must never be exported as a DNG.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Sigma")) }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
    }
}
