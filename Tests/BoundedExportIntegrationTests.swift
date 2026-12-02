import XCTest
import ImageIO
import UniformTypeIdentifiers
import Metal
import os
@testable import X3FuseNative

// All inputs and outputs are unique to this test. Optional corpus/physical runs are described in
// scripts/test-bounded-export.md. No decoder, renderer, encoder or cancellation token is mocked.
final class BoundedExportIntegrationTests: XCTestCase {
    private let files = FileManager.default
    private let store = AssetStore.application
    private let mib: UInt64 = 1 << 20

    override func setUpWithError() throws {
        #if !targetEnvironment(simulator)
        try XCTSkipUnless(Bundle.main.bundleIdentifier?.hasSuffix(".boundedqa") == true,
                          "Never run bounded QA imports in the regular app's device library.")
        #endif
    }

    private func directory() throws -> URL {
        let root = files.temporaryDirectory.appendingPathComponent("BoundedQA-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    // The saturated Display P3 primaries go below zero and above one in linear sRGB.
    private func texture(width: Int = 513, height: Int = 331) throws -> URL {
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            for y in 0..<height { for x in 0..<width {
                let i = (y * width + x) * 4
                raw[i] = (x & 1 == 0) ? 255 : UInt8(truncatingIfNeeded: y ^ x)
                raw[i+1] = UInt8(truncatingIfNeeded: 13*y + x/17)
                raw[i+2] = UInt8(truncatingIfNeeded: x/3 + 7*y)
                raw[i+3] = 255
            } }
        }
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width*4, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: XCTUnwrap(CGDataProvider(data: bytes as CFData)), decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let url = try directory().appendingPathComponent("P3-\(UUID().uuidString).tif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private struct Input {
        let asset: ImportedAsset, info: ImageInfo, recipe: EditSettings
        let original: URL, copy: URL, edits: URL, sourceHash: String, recipeHash: String
    }

    private func input(_ url: URL, complex: Bool = false, wideHalos: Bool = false, defaultRecipe: Bool = false, hash: String? = nil) async throws -> Input {
        let sourceHash = try AppleRAW.sourceHash(url) {}
        if let hash { guard hash == sourceHash else { throw EditStorageError("Wrong fixture SHA-256: \(sourceHash)") } }
        let asset = try store.importFile(url)
        let copy = asset.sourceURL(in: store.root), assetDirectory = copy.deletingLastPathComponent()
        addTeardownBlock { try? FileManager.default.removeItem(at: assetDirectory) }
        let worker = EngineWorker()
        let info = try await worker.prepareForExport(asset: asset)
        XCTAssertEqual(info.sourceRevision, sourceHash)
        var recipe = info.defaultRecipe
        if !defaultRecipe {
            recipe.exposure = -0.75
            if asset.isDNG { recipe.temperature = 4900; recipe.tint = 3 }
        }
        if complex {
            recipe.fields["crop"] = CropRect(x: 0.125, y: 0.0625, width: 0.75, height: 0.8125).json
            recipe.fields["rotation"] = .integer(1)
            recipe["yaw"] = -3; recipe["pitch"] = 1
            recipe.film = info.catalog.defaultFilm
            recipe.film?["grain"] = .bool(true); recipe.film?["halation"] = .bool(true)
            if wideHalos { recipe.film?["couplersRadius"] = .number(0.05) }
            recipe.fields["seed"] = .integer(4321)
        }
        recipe = try await worker.normalize(recipe)
        let document = RecipeDocument(version: asset.isSigmaRAW ? 2 : 3, sourceRevision: sourceHash,
                                      recipe: recipe, decoderIdentity: info.decoderIdentity)
        _ = try store.saveEdits(NativeEdits(assetID: asset.id, renderVersion: info.renderVersion, document: document,
                                           decoderIdentity: info.decoderIdentity), for: asset, replacing: nil)
        await worker.releaseSessionAndWait()
        let edits = assetDirectory.appendingPathComponent("native-edits.json")
        return try Input(asset: asset, info: info, recipe: recipe, original: url, copy: copy, edits: edits,
                         sourceHash: sourceHash, recipeHash: AppleRAW.sourceHash(edits) {})
    }

    private func unchanged(_ f: Input) throws {
        XCTAssertEqual(try AppleRAW.sourceHash(f.original) {}, f.sourceHash)
        XCTAssertEqual(try AppleRAW.sourceHash(f.copy) {}, f.sourceHash)
        XCTAssertEqual(try AppleRAW.sourceHash(f.edits) {}, f.recipeHash)
    }

    private func job(_ f: Input, _ format: ExportFormat, outputDirectory: URL? = nil,
                     update: @escaping @Sendable (String) -> Void = { _ in }) throws -> ExportJobContext {
        let root = try directory(), scratch = root.appendingPathComponent("scratch")
        try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return ExportJobContext(id: UUID(), directory: scratch, outputURL: (outputDirectory ?? root).appendingPathComponent("export.\(format.fileExtension)"),
                                sourceRevision: f.sourceHash, decoderIdentity: f.info.decoderIdentity,
                                renderVersion: f.info.renderVersion, update: update)
    }

    private func image(_ url: URL, _ format: ExportFormat, options: RenderExportOptions) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, (format == .tiff ? UTType.tiff : .jpeg).identifier)
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertEqual((props[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1, 1)
        XCTAssertNotNil(props[kCGImagePropertyProfileName as String], "ICC profile missing")
        if format == .tiff {
            let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            XCTAssertEqual((tiff?[kCGImagePropertyTIFFCompression as String] as? NSNumber)?.intValue, options.compress ? 8 : 1)
        }
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(decoded.bitsPerComponent, format == .tiff ? 16 : 8)
        XCTAssertEqual(decoded.colorSpace?.model, .rgb)
        return decoded
    }

    // Compare native decoded samples (never RGBA8-convert TIFF). ImageIO can insert an unused
    // alpha lane or row padding, which are not part of the encoded RGB. No edge/band exclusions.
    private func compare(_ reference: URL, _ output: URL, _ format: ExportFormat, _ options: RenderExportOptions,
                         dimensions: [Int]? = nil) throws {
        let a = try image(reference, format, options: options), b = try image(output, format, options: options)
        let size = [a.width, a.height]
        if let dimensions { XCTAssertEqual(size, dimensions) }
        XCTAssertEqual(a.colorSpace?.copyICCData() as Data?, b.colorSpace?.copyICCData() as Data?)
        guard size == [b.width, b.height], a.bitmapInfo == b.bitmapInfo, a.bitsPerPixel == b.bitsPerPixel,
              a.bitsPerComponent == b.bitsPerComponent, [8,16].contains(a.bitsPerComponent) else {
            return XCTFail("Output dimensions or native decoded layout changed: \(size), \([b.width,b.height])")
        }
        let component = a.bitsPerComponent / 8, stride = a.bitsPerPixel / 8
        var start = 0
        if stride == 4 * component {
            let first: Bool
            switch a.alphaInfo {
            case .first, .premultipliedFirst, .noneSkipFirst: first = true
            case .last, .premultipliedLast, .noneSkipLast: first = false
            default: return XCTFail("Unexpected ImageIO alpha layout: \(a.alphaInfo.rawValue)")
            }
            // Only a 32-bit pixel word reverses the lane order (16-bit TIFF words just byte-swap within samples).
            let reversed = component == 1 && a.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little
            start = first != reversed ? component : 0
        } else if stride != 3 * component { return XCTFail("Unexpected RGB stride \(stride)") }
        let da = try XCTUnwrap(a.dataProvider?.data), db = try XCTUnwrap(b.dataProvider?.data)
        guard CFDataGetLength(da) >= a.bytesPerRow * a.height, CFDataGetLength(db) >= b.bytesPerRow * b.height else {
            return XCTFail("Truncated decoded image")
        }
        let pa = try XCTUnwrap(CFDataGetBytePtr(da)), pb = try XCTUnwrap(CFDataGetBytePtr(db))
        var maxError = 0
        for y in 0..<a.height {
            let ra = pa + y*a.bytesPerRow, rb = pb + y*b.bytesPerRow
            if memcmp(ra, rb, a.width * stride) == 0 { continue }
            for x in 0..<a.width {
                let offset = x*stride + start
                if format == .tiff {
                    if memcmp(ra+offset, rb+offset, 3*component) != 0 { return XCTFail("RGB16 mismatch at (\(x),\(y))") }
                } else {
                    for c in offset..<(offset+3) { maxError = max(maxError, abs(Int(ra[c]) - Int(rb[c]))) }
                }
            }
        }
        XCTAssertLessThanOrEqual(maxError, 2, "Maximum absolute decoded JPEG channel error (8-bit)")
    }

    private func parity(_ f: Input, _ format: ExportFormat, _ options: RenderExportOptions,
                        cap: UInt64 = 512 << 20, force: Bool = true, dimensions: [Int]? = nil) async throws {
        let reference = EngineWorker(), bounded = EngineWorker(exportMemory: { cap }, forceBoundedExport: force)
        let fastLog = ProgressLog(), fastJob = try job(f, format) { fastLog.record($0) }
        let ref: URL
        do { ref = try await reference.export(asset: f.asset, settings: f.recipe, format: format, options: options, job: fastJob).url }
        catch let error as AppleRAWError where !fastLog.messages.contains(where: { $0.contains("full-resolution source") }) &&
            f.asset.isDNG && error.localizedDescription.contains("incomplete or invalid linear pixels") {
            throw XCTSkip("No valid full-resolution CFA/RAW reference for \(f.info.decoderIdentity ?? "unknown decoder"): \(error.localizedDescription). Not a parity pass.")
        }
        guard !fastLog.messages.contains(where: { $0.contains("source rows") }) else {
            return XCTFail("Reference also used bounded output. Repeat on a machine with enough headroom for the original exporter.")
        }
        await reference.releaseSessionAndWait()
        let progress = ProgressLog(), ctx = try job(f, format) { progress.record($0) }
        let result = try await bounded.export(asset: f.asset, settings: f.recipe, format: format, options: options, job: ctx)
        XCTAssertEqual(result.url.standardizedFileURL, ctx.outputURL.standardizedFileURL)
        XCTAssertTrue(progress.messages.contains { $0.contains("source rows") }, "Bounded prepare checkpoint absent: \(progress.messages)")
        await bounded.releaseSessionAndWait()
        if format == .jpeg {
            // Both paths feed the same encoder. A byte difference on this backend is a regression,
            // even if the independent decoded comparison happens to round it away.
            XCTAssertEqual(try AppleRAW.sourceHash(ref) {}, try AppleRAW.sourceHash(result.url) {}, "Same-backend JPEG differs")
        }
        try compare(ref, result.url, format, options, dimensions: dimensions)
        try unchanged(f)
    }

    func testSignedP3RotatedFullSizeBothFormats() async throws {
        let url = try texture(width: 2209, height: 1537)
        try autoreleasepool {
            let decoded = try ImageSourceDecoder.decode(url: url, availableMemory: EngineWorker.rawDecodeMemoryBudget, mode: .full) {}
            XCTAssertTrue(decoded.rgba.contains { $0 < -0.01 }); XCTAssertTrue(decoded.rgba.contains { $0 > 1.01 })
        }
        let f = try await input(url)
        var options = RenderExportOptions()
        options.compress = false; options.profile = .proPhotoRgb
        try await parity(f, .tiff, options, dimensions: [1537,2209])
        options.jpegQuality = 83; options.profile = .adobeRgb
        try await parity(f, .jpeg, options, dimensions: [1537,2209])
    }

    func testRotatedCropFilmAndResizeMatchRGB16ForEveryFilter() async throws {
        let f = try await input(texture(), complex: true)
        var options = RenderExportOptions()
        options.fit = true; options.maxWidth = "157"; options.maxHeight = "211"; options.profile = .adobeRgb
        for method in RenderExportOptions.Method.allCases {
            options.method = method
            try await parity(f, .tiff, options)
        }
    }

    func testWideFilmHalosWith32MiBRenderBudgetMatchNativeTIFF() async throws {
        let f = try await input(texture(width: 1453, height: 281), complex: true, wideHalos: true)
        // 128 MiB is reserved outside the renderer. The full padded film pass graph won't fit in the rest.
        try await parity(f, .tiff, RenderExportOptions(), cap: 160 * mib)
    }

    func testInterruptedBandNeverPublishesAndNewWorkerResumes() async throws {
        let f = try await input(texture(width: 1319, height: 1027)), options = RenderExportOptions()
        let reference = EngineWorker(), ref = try await reference.export(asset: f.asset, settings: f.recipe, format: .jpeg, options: options).url
        defer { try? files.removeItem(at: ref) }
        await reference.releaseSessionAndWait()
        for cancel in [false, true] {
            let log = ProgressLog(), cap: UInt64 = 512 * mib
            let worker = EngineWorker(exportMemory: { min(log.pressure ? 0 : cap, EngineWorker.rawDecodeMemoryBudget) }, forceBoundedExport: true)
            let ctx = try job(f, .jpeg) { message in
                log.record(message)
                if message.contains("source rows") { if cancel { worker.cancel() } else { log.dropHeadroom() } }
            }
            do {
                _ = try await worker.export(asset: f.asset, settings: f.recipe, format: .jpeg, options: options, job: ctx)
                XCTFail("Published despite \(cancel ? "cancel" : "zero headroom")")
            } catch {
                if cancel { XCTAssertTrue(error is CancellationError, "Unexpected interruption: \(error)") }
                else { XCTAssertTrue(error is ExportPaused, "Pressure must be resumable: \(error)") }
            }
            let interruptedRows = try XCTUnwrap(log.preparedRows.last)
            XCTAssertGreaterThan(interruptedRows, 0); XCTAssertLessThan(interruptedRows, 1027)
            let publicFiles = try files.contentsOfDirectory(atPath: ctx.outputURL.deletingLastPathComponent().path)
            XCTAssertEqual(publicFiles, [ctx.directory.lastPathComponent], "No partial may appear beside destination")
            await worker.releaseSessionAndWait()
            try unchanged(f)
            if !cancel {
                // Headroom recovered: prefer verified work even when a fresh export would use the fast path.
                let second = EngineWorker()
                let resumedLog = ProgressLog()
                let recovered = ExportJobContext(id: ctx.id, directory: ctx.directory, outputURL: ctx.outputURL,
                    sourceRevision: ctx.sourceRevision, decoderIdentity: ctx.decoderIdentity, renderVersion: ctx.renderVersion,
                    update: { resumedLog.record($0) })
                let resumed = try await second.export(asset: f.asset, settings: f.recipe, format: .jpeg, options: options, job: recovered)
                XCTAssertGreaterThan(try XCTUnwrap(resumedLog.preparedRows.first), interruptedRows, "Restart discarded the committed source band")
                XCTAssertEqual(resumed.url.standardizedFileURL, ctx.outputURL.standardizedFileURL)
                XCTAssertEqual(try AppleRAW.sourceHash(ref) {}, try AppleRAW.sourceHash(resumed.url) {})
                try compare(ref, resumed.url, .jpeg, options)
                try unchanged(f)
            }
        }
    }

    func testActualLowVolumeAfterLastSourceBandPausesAndResumes() async throws {
        #if targetEnvironment(simulator)
        let marker = files.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("BoundedQA/SmallVolume")
        guard files.fileExists(atPath: marker.path) else { throw XCTSkip("Opt in with scripts/test-bounded-export.py sim --small-disk (a new 96 MiB disk image only).") }
        let volume = URL(fileURLWithPath: try String(contentsOf: marker, encoding: .utf8)), root = volume.appendingPathComponent(UUID().uuidString)
        // Never consume the host's actual free space. Require a tiny separate mount AND a receipt
        // created in that filesystem by the test runner, even when the caller supplies a bogus marker.
        var host = stat(), mounted = stat(), stats = statfs()
        guard volume.lastPathComponent.hasPrefix("X3FuseQA-mount-"),
              (try String(contentsOf: volume.appendingPathComponent(".boundedqa-mount"), encoding: .utf8)) == volume.lastPathComponent,
              stat(files.temporaryDirectory.path, &host) == 0, stat(volume.path, &mounted) == 0, mounted.st_dev != host.st_dev,
              statfs(volume.path, &stats) == 0, UInt64(stats.f_blocks)*UInt64(stats.f_bsize) <= 96*mib else {
            throw EditStorageError("Refusing disk-pressure test on anything other than the runner's private small volume.")
        }
        let exports = root.appendingPathComponent("exports"), scratch = root.appendingPathComponent("work")
        try files.createDirectory(at: exports, withIntermediateDirectories: true); try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let reserve = root.appendingPathComponent("qa-reservation"), fd = open(reserve.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let hold = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var node = stat(); guard fstat(fd, &node) == 0, node.st_dev == mounted.st_dev else { throw POSIXError(.EXDEV) }
        let f = try await input(texture(width: 1319, height: 1027)), log = ProgressLog()
        let out = exports.appendingPathComponent("finished.tif"), id = UUID(), worker = EngineWorker(forceBoundedExport: true)
        let context = ExportJobContext(id: id, directory: scratch, outputURL: out, sourceRevision: f.sourceHash,
                                       decoderIdentity: f.info.decoderIdentity, renderVersion: f.info.renderVersion) { message in
            log.record(message)
            guard message == "Prepared 1027 of 1027 source rows" else { return }
            do {
                var fs = statfs(); guard fstatfs(hold.fileDescriptor, &fs) == 0 else { throw POSIXError(.EIO) }
                var n = Int64(fs.f_bavail) * Int64(fs.f_bsize) - (3 << 20)
                guard (1...(96 << 20)).contains(n) else { throw EditStorageError("Unexpected private-volume capacity") }
                let block = Data(repeating: 0x5a, count: 1 << 20)
                while n > 0 { let k = min(n, Int64(block.count)); try hold.write(contentsOf: block.prefix(Int(k))); n -= k }
                try hold.synchronize(); log.record("reserved space")
            } catch { log.record("reservation failed: \(error)") }
        }
        var options = RenderExportOptions(); options.compress = false
        do {
            _ = try await worker.export(asset: f.asset, settings: f.recipe, format: .tiff, options: options, job: context)
            XCTFail("Rendered despite real low disk capacity")
        } catch {
            XCTAssertTrue(error is ExportPaused && error.localizedDescription.lowercased().contains("storage"), "\(error)")
        }
        XCTAssertTrue(log.messages.contains("reserved space"), "\(log.messages)"); XCTAssertEqual(try files.contentsOfDirectory(atPath: exports.path), [])
        try hold.close(); try files.removeItem(at: reserve)
        let restored = ProgressLog(), second = EngineWorker(forceBoundedExport: true)
        let recovered = ExportJobContext(id: id, directory: scratch, outputURL: out, sourceRevision: f.sourceHash,
                                         decoderIdentity: f.info.decoderIdentity, renderVersion: f.info.renderVersion, update: { restored.record($0) })
        _ = try await second.export(asset: f.asset, settings: f.recipe, format: .tiff, options: options, job: recovered)
        XCTAssertEqual(restored.preparedRows, [1027], "The completed source spool should be verified, not recomputed")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: exports.path), [out.lastPathComponent])
        let reference = try await EngineWorker().export(asset: f.asset, settings: f.recipe, format: .tiff, options: options).url
        defer { try? files.removeItem(at: reference) }
        try compare(reference, out, .tiff, options); try unchanged(f)
        #else
        throw XCTSkip("A disposable host disk image is required, never fill a physical device.")
        #endif
    }

    private func corpus(_ env: String, fallback: String) throws -> URL {
        if let path = ProcessInfo.processInfo.environment[env] { return URL(fileURLWithPath: path) }
        let url = files.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("BoundedQA/" + fallback)
        guard files.fileExists(atPath: url.path) else { throw XCTSkip("Supply \(env) or the pinned \(fallback) fixture in Documents/BoundedQA. Not a decoder pass.") }
        return url
    }

    private func rawParity(_ env: String, _ name: String, _ hash: String, _ dimensions: [Int]) async throws {
        let url = try corpus(env, fallback: name)
        let linearChart = env == "X3FUSE_QA_CHART"
        let f = try await input(url, defaultRecipe: linearChart, hash: hash)
        // The proven strip layout must route automatically below fullDecodeBytes. The generic CFA
        // fixture is a same-decoder parity check only, never evidence of physical 1 GiB completion.
        var options = RenderExportOptions(); options.compress = false
        for format: ExportFormat in [.tiff,.jpeg] {
            try await parity(f, format, options, cap: linearChart ? 1024*mib : EngineWorker.rawDecodeMemoryBudget,
                             force: !linearChart, dimensions: dimensions)
        }
    }

    func testLeicaCFA41MP() async throws {
        try await rawParity("X3FUSE_QA_LEICA", "L1003185.DNG", "03e4ccf7c303c3f3fb8ad9f89b47a0868bc3b1772a33d316bca30a9795151c3b", [5200,7864])
    }

    func testGenericLeicaPausesBeforeOpaqueNativeDecodeAt1GiB() async throws {
        let url = try corpus("X3FUSE_QA_LEICA", fallback: "L1003185.DNG")
        let f = try await input(url, hash: "03e4ccf7c303c3f3fb8ad9f89b47a0868bc3b1772a33d316bca30a9795151c3b")
        let worker = EngineWorker(exportMemory: { 1 << 30 }), ctx = try job(f, .tiff)
        do {
            _ = try await worker.export(asset: f.asset, settings: f.recipe, format: .tiff, options: RenderExportOptions(), job: ctx)
            XCTFail("Unproven CFA decode attempted despite insufficient native decode headroom")
        } catch { XCTAssertTrue(error is ExportPaused, "Expected recoverable refusal; got \(error)") }
        XCTAssertFalse(files.fileExists(atPath: ctx.outputURL.path)); try unchanged(f)
    }

    func testColorChartLinearDNG100MP() async throws {
        try await rawParity("X3FUSE_QA_CHART", "ColorChart100MP.dng", "af56458d3cc578907fb409fe5d894b16d446b283ca658432f9034ad615df6ef7", [12500,8000])
    }

    func testSignedPanorama100MP() async throws {
        let url = try corpus("X3FUSE_QA_PANORAMA", fallback: "Panorama20000x5000.tif")
        let f = try await input(url)
        var options = RenderExportOptions(); options.compress = false
        for format: ExportFormat in [.tiff, .jpeg] {
            try await parity(f, format, options, cap: 1024*mib, force: false, dimensions: [5000,20000])
        }
    }

    func testCompareCapturedPhysicalOutputsOnHighMemoryHost() throws {
        let folder = files.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("BoundedQA/Compare")
        guard files.fileExists(atPath: folder.path) else { throw XCTSkip("Stage captured reference and physical outputs for off-device sample comparison.") }
        var options = RenderExportOptions(); options.compress = false
        for format: ExportFormat in [.jpeg, .tiff] {
            try compare(folder.appendingPathComponent("reference.\(format.fileExtension)"),
                        folder.appendingPathComponent("physical.\(format.fileExtension)"), format, options, dimensions: [12500,8000])
        }
    }

    func testRecordHighMemoryDeviceReference() async throws {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".boundedqa") == true,
              ProcessInfo.processInfo.environment["X3FUSE_QA_REFERENCE"] == "1" else {
            throw XCTSkip("Only enabled on a separate QA app to capture the physical test reference.")
        }
        let folder = files.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("BoundedQA")
        let f = try await input(folder.appendingPathComponent("ColorChart100MP.dng"), defaultRecipe: true,
                                hash: "af56458d3cc578907fb409fe5d894b16d446b283ca658432f9034ad615df6ef7")
        let root = folder.appendingPathComponent("Reference-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        var options = RenderExportOptions(); options.compress = false
        for format: ExportFormat in [.jpeg, .tiff] {
            let worker = EngineWorker(), log = ProgressLog(), ctx = try job(f, format, outputDirectory: root) { log.record($0) }
            _ = try await worker.export(asset: f.asset, settings: f.recipe, format: format, options: options, job: ctx)
            XCTAssertFalse(log.messages.contains { $0.contains("source rows") }, "Reference device could not admit high-memory export")
            await worker.releaseSessionAndWait()
        }
        try unchanged(f)
    }

    func testPhysical100MPJPEG() async throws { try await physicalGate(.jpeg) }
    func testPhysical100MPTIFF() async throws { try await physicalGate(.tiff) }

    private func physicalGate(_ format: ExportFormat) async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a consented 4 GB physical test device; simulated pressure cannot satisfy this gate.")
        #else
        guard Bundle.main.bundleIdentifier?.hasSuffix(".boundedqa") == true,
              ProcessInfo.processInfo.environment["X3FUSE_QA_PHYSICAL"] == "1" else {
            throw XCTSkip("Use the separate .boundedqa app ID and explicitly enable X3FUSE_QA_PHYSICAL.")
        }
        let ram = ProcessInfo.processInfo.physicalMemory
        guard (3*1024*mib...4608*mib).contains(ram) else { throw XCTSkip("Not 4 GB-class hardware (\(ram) bytes).") }
        let folder = files.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("BoundedQA")
        let source = folder.appendingPathComponent("ColorChart100MP.dng")
        let f = try await input(source, defaultRecipe: true, hash: "af56458d3cc578907fb409fe5d894b16d446b283ca658432f9034ad615df6ef7")
        let resultDir = folder.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: resultDir, withIntermediateDirectories: false)
        let progress = ProgressLog(), ctx = try job(f, format, outputDirectory: resultDir) { progress.record($0) }
        var chunks = [UnsafeMutableRawPointer]()
        func releaseBallast() { for p in chunks { free(p) }; chunks.removeAll() }
        defer { releaseBallast() }
        let target: UInt64 = 1008*mib, step = 8*Int(mib)
        while os_proc_available_memory() > target {
            guard chunks.count < 320, let chunk = malloc(step) else { throw EditStorageError("Could not establish real 1 GiB starting headroom.") }
            // Dirty incompressible process-owned pages: allocating untouched virtual address space is not pressure.
            arc4random_buf(chunk, step); chunks.append(chunk)
        }
        let starting = UInt64(os_proc_available_memory())
        guard starting > 0, starting <= 1024*mib else { throw EditStorageError("Invalid starting headroom: \(starting)") }
        let monitor = PhysicalMetrics(ctx.directory), start = Date(), ballastBytes = chunks.count * step
        let worker = EngineWorker() // No mocked budget and no force-bounded override in the physical gate.
        var options = RenderExportOptions(); options.compress = false
        var failure: Error?, outcome: ExportResult?
        do { outcome = try await worker.export(asset: f.asset, settings: f.recipe, format: format, options: options, job: ctx) }
        catch { failure = error }
        let elapsed = Date().timeIntervalSince(start)
        var report = monitor.stop()
        releaseBallast()
        report.merge(["returnedFinalFile": outcome != nil, "error": failure?.localizedDescription ?? "", "format": format.rawValue,
            "os": ProcessInfo.processInfo.operatingSystemVersionString, "physicalMemory": ram, "seconds": elapsed,
            "startHeadroomBytes": starting, "ballastBytes": ballastBytes, "sourceSHA256": f.sourceHash,
            "savedRecipeSHA256": f.recipeHash, "canonicalRecipe": f.recipe.canonicalJSON, "renderVersion": f.info.renderVersion, "decoder": f.info.decoderIdentity ?? "",
            "lastPhase": progress.messages.last ?? "none"]) { _, new in new }
        if let outcome { report["exportAvailableMemoryBefore"] = outcome.availableMemoryBefore; report["outputSHA256"] = try AppleRAW.sourceHash(outcome.url) {} }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted,.sortedKeys])
        try data.write(to: resultDir.appendingPathComponent("report.json"), options: .atomic)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json"); attachment.name = "4GB-\(format.rawValue)"; attachment.lifetime = .keepAlways; add(attachment)
        try unchanged(f)
        if let failure { XCTAssertFalse(files.fileExists(atPath: ctx.outputURL.path)); throw failure }
        let result = try XCTUnwrap(outcome)
        XCTAssertGreaterThan(result.availableMemoryBefore, 0); XCTAssertLessThanOrEqual(result.availableMemoryBefore, 1024*mib)
        XCTAssertTrue(progress.messages.contains { $0.contains("source rows") }, "Expected production to choose bounded route")
        // Inspect metadata only. Move the full decoded comparison off-device so it is not counted as export memory.
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(result.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary))
        let p = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String:Any])
        XCTAssertEqual(p[kCGImagePropertyPixelWidth as String] as? Int, 12500); XCTAssertEqual(p[kCGImagePropertyPixelHeight as String] as? Int, 8000)
        XCTAssertEqual(p[kCGImagePropertyDepth as String] as? Int, format == .jpeg ? 8 : 16)
        #endif
    }
}

#if !targetEnvironment(simulator)
private final class PhysicalMetrics: @unchecked Sendable {
    private let queue = DispatchQueue(label: "BoundedQA.metrics")
    private let timer: DispatchSourceTimer, gpu = MTLCreateSystemDefaultDevice(), root: URL
    private var peakRAM: UInt64 = 0, minFree = UInt64.max, peakMetal = 0, peakDisk: Int64 = 0, samples = 0
    init(_ directory: URL) {
        root = directory; timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50)); timer.setEventHandler { [weak self] in self?.sample() }; timer.resume()
    }
    private func sample() {
        peakRAM = max(peakRAM, MemorySampler.footprint()); minFree = min(minFree, UInt64(os_proc_available_memory()))
        peakMetal = max(peakMetal, gpu?.currentAllocatedSize ?? 0)
        if samples % 10 == 0, let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            var bytes: Int64 = 0
            for case let url as URL in e { var s = stat(); if lstat(url.path, &s) == 0 { bytes += s.st_blocks * 512 } }
            peakDisk = max(peakDisk, bytes)
        }
        samples += 1
    }
    func stop() -> [String:Any] {
        timer.cancel()
        return queue.sync { sample(); return ["sampledPeakPhysicalFootprintBytes": peakRAM, "sampledMinHeadroomBytes": minFree,
             "sampledPeakMetalBytes": peakMetal, "sampledPeakScratchAllocatedBytes": peakDisk, "samples": samples] }
    }
}
#endif

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = [String](), pressured = false
    var messages: [String] { lock.withLock { entries } }
    var preparedRows: [Int] {
        messages.filter { $0.hasPrefix("Prepared ") && $0.hasSuffix(" source rows") }
            .compactMap { Int($0.dropFirst("Prepared ".count).prefix(while: \.isNumber)) }
    }
    var pressure: Bool { lock.withLock { pressured } }
    func record(_ value: String) { lock.withLock { entries.append(value) } }
    func dropHeadroom() { lock.withLock { pressured = true } }
}
