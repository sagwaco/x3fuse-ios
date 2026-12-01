import XCTest
import CoreImage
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

    // A single linear RGB strip, using the public DNG SDK's 05_PGTM2_unsigned8 calibration.
    private func wbDNG() throws -> URL {
        func words<T: FixedWidthInteger>(_ values: [T]) -> Data {
            values.map(\.littleEndian).withUnsafeBytes { Data($0) }
        }
        func shorts(_ v: UInt16...) -> Data { words(v) }
        func longs(_ v: UInt32...) -> Data { words(v) }
        let strip = words(Array(repeating: UInt16(8000), count: 200 * 200 * 3))
        var entries = Data(), extra = Data()
        func tag(_ id: UInt16, _ type: UInt16, _ count: UInt32, _ value: Data) {
            entries += shorts(id, type) + longs(count)
            if value.count <= 4 { entries += value + Data(repeating: 0, count: 4 - value.count) }
            else { entries += longs(UInt32(512 + extra.count)); extra += value }
        }
        tag(254, 4, 1, longs(0)); tag(256, 4, 1, longs(200)); tag(257, 4, 1, longs(200))
        tag(258, 3, 3, shorts(16, 16, 16)); tag(259, 3, 1, shorts(1)); tag(262, 3, 1, shorts(34892))
        tag(273, 4, 1, longs(1024)); tag(274, 3, 1, shorts(1)); tag(277, 3, 1, shorts(3))
        tag(278, 4, 1, longs(200)); tag(279, 4, 1, longs(UInt32(strip.count))); tag(284, 3, 1, shorts(1))
        tag(50706, 1, 4, Data([1, 4, 0, 0])); tag(50707, 1, 4, Data([1, 1, 0, 0]))
        tag(50708, 2, 12, Data("Test Camera\0".utf8)); tag(50717, 4, 3, longs(65535, 65535, 65535))
        tag(50718, 5, 2, longs(1,1, 1,1)); tag(50719, 3, 2, shorts(0,0)); tag(50720, 3, 2, shorts(200,200))
        tag(50721, 10, 9, longs(1037,1000, 0,1, 0,1, 0,1, 1,1, 0,1, 0,1, 0,1, 1212,1000))
        tag(50728, 5, 3, longs(1,1, 1,1, 1,1)); tag(50778, 3, 1, shorts(23))
        tag(51125, 5, 4, longs(1,8, 1,4, 7,8, 3,4)) // top, left, bottom, right
        var data = shorts(0x4949, 42) + longs(8) + shorts(UInt16(entries.count / 12)) + entries + longs(0)
        data += Data(repeating: 0, count: 512 - data.count) + extra
        data += Data(repeating: 0, count: 1024 - data.count) + strip
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("dng")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func centerRGB(_ image: CIImage) throws -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CIContext(options: [.workingColorSpace: try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB)),
                                          .workingFormat: CIFormat.RGBAf])
        context.render(image, toBitmap: &pixel, rowBytes: 4,
                       bounds: CGRect(x: floor(image.extent.midX), y: floor(image.extent.midY), width: 1, height: 1),
                       format: .RGBA8, colorSpace: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)))
        return Array(pixel.prefix(3))
    }

    func testEditableDNGWhiteBalanceAndOptionalCameraRAW() async throws {
        let env = ProcessInfo.processInfo.environment
        var inputs = [try wbDNG()]
        if let path = env["X3FUSE_WB_DNG"] { inputs.append(URL(fileURLWithPath: path)) }
        if let path = env["X3FUSE_WB_CAMERA_RAW"] { inputs.append(URL(fileURLWithPath: path)) }
        for url in inputs { try await checkWhiteBalance(url) }
    }

    private func checkWhiteBalance(_ url: URL) async throws {
        let store = AssetStore.application, hash = try AppleRAW.sourceHash(url) {}
        let asset = try store.importFile(url), copy = asset.sourceURL(in: store.root)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        let engine = EngineWorker()
        defer { engine.releaseSession() }
        let info = try await engine.prepare(asset: asset), identity = try XCTUnwrap(info.decoderIdentity)
        XCTAssertTrue(identity.hasPrefix(asset.isDNG ? "apple-raw-v1:" : "apple-camera-raw-v1:"), identity)
        var settings = info.defaultRecipe
        XCTAssertNil(settings.temperature)
        XCTAssertEqual(settings.tint, 0)
        settings["sharpen"] = 0
        let original = try await engine.render(asset: asset, settings: settings).frame
        // A first slider edit keeps the other axis at the camera's unrounded neutral.
        for (temperature, tint) in [(info.asShotTemperature + 50, info.asShotTint), (info.asShotTemperature, info.asShotTint + 10)] {
            var manual = settings
            manual.temperature = temperature
            manual.tint = tint
            let changed = try await engine.render(asset: asset, settings: manual).frame
            XCTAssertNotEqual(changed.pixels, original.pixels, "First manual WB edit (\(temperature), \(tint)) had no effect")
        }
        settings.temperature = 2850 // Tungsten preset, neutral tint.
        let tungsten = try await engine.render(asset: asset, settings: settings).frame
        XCTAssertNotEqual(original.pixels, tungsten.pixels, "Temperature did not change \(url.lastPathComponent)")
        settings.tint = 60
        let custom = try await engine.render(asset: asset, settings: settings)
        XCTAssertNotEqual(tungsten.pixels, custom.frame.pixels, "Tint did not change \(url.lastPathComponent)")
        settings.temperature = nil
        settings.tint = 0
        let restored = try await engine.render(asset: asset, settings: settings).frame
        XCTAssertEqual(restored.pixels, original.pixels, "As Shot must restore the camera neutral, not a Kelvin approximation")

        if asset.isDNG {
            XCTAssertEqual(CropRect(recipe: info.defaultRecipe), CropRect(x: 0.25, y: 0.125, width: 0.5, height: 0.75))
            XCTAssertEqual([original.width, original.height], [100, 150])
            settings.fields["crop"] = .null
            let uncropped = try await engine.render(asset: asset, settings: settings).frame
            XCTAssertEqual([uncropped.width, uncropped.height], [200, 200])

            // Independent, single-application reference, bypassing both EngineWorker WB and Rust.
            let raw = try XCTUnwrap(CIRAWFilter(imageURL: copy))
            raw.decoderVersion = try AppleRAW.dngDecoder(current: raw.decoderVersion, supported: raw.supportedDecoderVersions)
            try AppleRAW.configure(raw, baseline: 0)
            func verify(_ frame: PixelFrame, tint: Float) throws -> [UInt8] {
                raw.neutralTemperature = 2850
                raw.neutralTint = tint
                let expected = try centerRGB(XCTUnwrap(raw.outputImage))
                let center = (frame.height / 2) * frame.bytesPerRow + (frame.width / 2) * 4
                for c in 0..<3 { XCTAssertEqual(Int(frame.pixels[center + c]), Int(expected[c]), accuracy: 2, "WB was not applied once") }
                return expected
            }
            _ = try verify(tungsten, tint: 0)
            let expected = try verify(custom.frame, tint: 60)

            let doc = RecipeDocument(version: 3, sourceRevision: hash, recipe: custom.recipe, decoderIdentity: identity)
            let checked = try await engine.validateDocument(asset: asset, json: doc.json, previous: nil)
            _ = try store.saveEdits(NativeEdits(assetID: asset.id, renderVersion: info.renderVersion, document: checked,
                                                decoderIdentity: identity, sourceDefaults: info.defaultRecipe), for: asset, replacing: nil)
            await engine.releaseSessionAndWait()
            guard case .current(let saved) = try store.loadEdits(for: asset).content else { return XCTFail("Missing saved RAW recipe") }
            try saved.validateStoredDocument(for: asset, requireInstalledDecoder: true)
            let reopened = try await engine.validateDocument(asset: asset, json: saved.document.json, previous: nil)
            XCTAssertEqual(reopened.recipe.temperature, 2850)
            XCTAssertEqual(reopened.recipe.tint, 60)
            XCTAssertEqual(CropRect(recipe: reopened.recipe), CropRect(recipe: info.defaultRecipe))
            let reapplied = try await engine.render(asset: asset, settings: reopened.recipe).frame
            XCTAssertEqual(reapplied.pixels, custom.frame.pixels)
            for format: ExportFormat in [.jpeg, .tiff] {
                let out = try await engine.export(asset: asset, settings: reopened.recipe, format: format).url
                defer { try? FileManager.default.removeItem(at: out) }
                let image = try XCTUnwrap(CIImage(contentsOf: out))
                XCTAssertEqual(image.extent.size, CGSize(width: 100, height: 150))
                let rgb = try centerRGB(image)
                for c in 0..<3 { XCTAssertEqual(Int(rgb[c]), Int(expected[c]), accuracy: format == .jpeg ? 4 : 2, format.rawValue) }
            }
        }
        XCTAssertEqual(try AppleRAW.sourceHash(copy) {}, hash)
        XCTAssertEqual(try AppleRAW.sourceHash(url) {}, hash)
    }

    func testImageIORejectsRAWWhiteBalance() async throws {
        let asset = try AssetStore.application.importFile(fixture(.jpeg))
        defer { try? FileManager.default.removeItem(at: asset.sourceURL(in: AssetStore.application.root).deletingLastPathComponent()) }
        let engine = EngineWorker()
        defer { engine.releaseSession() }
        let info = try await engine.prepare(asset: asset)
        var edit = info.defaultRecipe
        edit.temperature = 2850
        do { _ = try await engine.render(asset: asset, settings: edit); XCTFail("ImageIO rendered a RAW WB override") }
        catch { XCTAssertTrue(error.localizedDescription.lowercased().contains("white balance"), error.localizedDescription) }
        let normalized = try await engine.normalize(edit)
        let doc = RecipeDocument(version: 3, sourceRevision: info.sourceRevision, recipe: normalized, decoderIdentity: info.decoderIdentity)
        do { _ = try await engine.validateDocument(asset: asset, json: doc.json, previous: nil); XCTFail("ImageIO accepted a RAW WB document") }
        catch { XCTAssertTrue(error.localizedDescription.lowercased().contains("white balance"), error.localizedDescription) }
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
