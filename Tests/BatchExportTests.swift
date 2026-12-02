import Combine
import UIKit
import XCTest
@testable import X3FuseNative

@MainActor
final class BatchExportTests: XCTestCase {
    func testCullingRoundTripIndependentOfRecipeAndFutureMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = AssetStore(root: root)
        let library = AssetLibrary(store: store)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("same.x3f")
        let bytes = Data("unchanged RAW".utf8)
        try bytes.write(to: source)
        let a = try store.importFile(source), b = try store.importFile(source)
        let directory = a.sourceURL(in: root).deletingLastPathComponent()
        let recipe = directory.appendingPathComponent("native-edits.json")
        let futureRecipe = Data("{\"version\":999}".utf8)
        try futureRecipe.write(to: recipe)
        _ = try await library.setCulling(a, stars: 4)
        _ = try await library.setCulling(a, flag: .pick)
        let reloaded = AssetLibrary(store: store)
        let mark = try await reloaded.loadCulling(a), other = try await reloaded.loadCulling(b)
        XCTAssertEqual(mark.stars, 4)
        XCTAssertEqual(mark.flag, .pick)
        XCTAssertEqual(other, CullingMark())
        XCTAssertTrue(CullingFilter(flags: [.pick, .reject], comparison: .atLeast, stars: 3).matches(mark))
        XCTAssertFalse(CullingFilter(flags: [.reject], comparison: .exactly, stars: 4).matches(mark))
        XCTAssertFalse(CullingFilter(comparison: .atMost, stars: 3).matches(mark))
        XCTAssertEqual(try Data(contentsOf: recipe), futureRecipe)
        XCTAssertEqual(try Data(contentsOf: a.sourceURL(in: root)), bytes)
        let controls = LibraryCulling()
        await controls.load([a, b], library: library)
        async let first: Void = controls.set(a, stars: 5, library: library)
        async let second: Void = controls.set(b, flag: .reject, library: library)
        _ = await (first, second)
        let snapshot = await reloaded.cullingSnapshot([a, b])
        XCTAssertEqual(snapshot.marks, controls.marks)
        XCTAssertEqual(snapshot.marks[a.id]?.flag, .pick)
        XCTAssertEqual(snapshot.marks[a.id]?.stars, 5)
        XCTAssertEqual(snapshot.marks[b.id]?.flag, .reject)

        let cull = directory.appendingPathComponent("culling.json")
        for invalid in ["{\"version\":2,\"flag\":\"pick\",\"stars\":0}", "{\"version\":1,\"flag\":\"pick\",\"stars\":6}", "unfinished"] {
            let original = Data(invalid.utf8)
            try original.write(to: cull)
            do { _ = try await reloaded.setCulling(a, flag: .reject); XCTFail("Replaced unreadable metadata") }
            catch { XCTAssertEqual(try Data(contentsOf: cull), original) }
        }
        let invalid = try Data(contentsOf: cull)
        async let invalidWrite: Void = controls.set(a, stars: 1, library: library)
        async let validWrite: Void = controls.set(b, stars: 3, library: library)
        _ = await (invalidWrite, validWrite)
        let valid = try await reloaded.loadCulling(b)
        XCTAssertEqual(valid.flag, .reject)
        XCTAssertEqual(valid.stars, 3)
        XCTAssertNotNil(controls.errors[a.id])
        XCTAssertNil(controls.errors[b.id])
        XCTAssertEqual(try Data(contentsOf: cull), invalid)
    }

    func testOriginalExportRequiresAllSelectedAssetsToBeSigma() {
        func asset(_ ext: String) -> ImportedAsset {
            ImportedAsset(id: UUID(), name: "sample.\(ext)", sourceName: "source.\(ext)", importedAt: Date())
        }
        let x3f = asset("x3f"), x3i = asset("x3i"), jpeg = asset("jpg"), dng = asset("dng")
        XCTAssertEqual(BatchFormat.available(for: []), [])
        XCTAssertEqual(BatchFormat.available(for: [x3f, x3i]), BatchFormat.allCases)
        XCTAssertEqual(BatchFormat.available(for: [jpeg]), [.jpeg, .tiff])
        XCTAssertEqual(BatchFormat.available(for: [x3i, dng]), [.jpeg, .tiff])
        let model = AppModel()
        model.assets = [x3f, jpeg]
        for format in [BatchFormat.dng, .originalTIFF, .embeddedJPEG] {
            model.batchExport.start(model: model, assets: model.assets, format: format, options: RenderExportOptions())
            XCTAssertNil(model.batchExport.task, "Model must reject impossible requests even when the picker is bypassed")
            XCTAssertFalse(model.isExporting)
        }
        model.assets = [x3f]
        model.batchExport.start(model: model, assets: [x3f, jpeg], format: .dng, options: RenderExportOptions())
        XCTAssertNil(model.batchExport.task, "A stale selection must not export only the surviving files")
    }

    func testFutureRenderVersionIsNotOpenedByEditorOrBatch() throws {
        let info = ImageInfo(width: 10, height: 10, sourceRevision: "photo", renderVersion: 20, defaultRecipe: EditSettings(),
                             asShotTemperature: 6500, catalog: FilmCatalog(films: [], defaultFilm: [:]), prepareMilliseconds: 0)
        let document = RecipeDocument(sourceRevision: "photo", recipe: EditSettings())
        let future = NativeEdits(assetID: UUID(), renderVersion: 21, document: document)
        XCTAssertThrowsError(try LoadedEdits(data: nil, content: .current(future)).document(for: info))
        let older = NativeEdits(assetID: future.assetID, renderVersion: 19, document: document)
        XCTAssertEqual(try LoadedEdits(data: nil, content: .current(older)).document(for: info), document)
    }

    func testRenderedBatchUsesPendingEditAndContinuesAfterInvalidRecipe() async throws {
        let (model, assets) = try makePhotos(count: 3)
        defer { removeAssets(assets) }
        let bad = assets[1].sourceURL(in: AssetStore.application.root).deletingLastPathComponent().appendingPathComponent("native-edits.json")
        let future = Data("{\"version\":999,\"assetID\":\"\(assets[1].id)\"}".utf8)
        try future.write(to: bad)
        let original = try Data(contentsOf: assets[0].sourceURL(in: AssetStore.application.root))
        try await open(assets[0], model: model)
        model.changeSettings { $0.exposure = 1 }
        let batch = model.batchExport
        batch.start(model: model, assets: assets, format: .jpeg, options: RenderExportOptions())
        let job = try XCTUnwrap(batch.task)
        await job.value
        defer { batch.outputs.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(batch.failures.map(\.id), [assets[1].id])
        XCTAssertEqual(batch.completed, 3)
        XCTAssertEqual(Set(batch.outputs).count, 2, "Identically named imports must not overwrite one another")
        XCTAssertEqual(try Data(contentsOf: bad), future)
        XCTAssertEqual(try Data(contentsOf: assets[0].sourceURL(in: AssetStore.application.root)), original)
        guard batch.outputs.count == 2 else { return XCTFail(batch.failures.map(\.detail).joined(separator: "; ")) }
        XCTAssertGreaterThan(try redChannel(batch.outputs[0]), try redChannel(batch.outputs[1]), "First export must use the pending exposure edit, not the default recipe")
    }

    func testConflictingPendingEditsDoNotFallBackToValidOlderDiskRecipe() async throws {
        let (model, assets) = try makePhotos(count: 1)
        defer { removeAssets(assets) }
        let asset = assets[0]
        try await open(asset, model: model)
        let old = try JSONEncoder().encode(XCTUnwrap(model.currentEdits))
        let path = asset.sourceURL(in: AssetStore.application.root).deletingLastPathComponent().appendingPathComponent("native-edits.json")
        // Simulate another writer between selection's compare-and-swap token and the pending save.
        try old.write(to: path, options: .atomic)
        model.changeSettings { $0.exposure = 1 }
        let batch = model.batchExport
        batch.start(model: model, assets: assets, format: .jpeg, options: RenderExportOptions())
        let job = try XCTUnwrap(batch.task)
        await job.value
        defer { batch.outputs.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertTrue(batch.outputs.isEmpty)
        XCTAssertEqual(batch.failures.map(\.id), [asset.id])
        XCTAssertTrue(try XCTUnwrap(batch.failures.first).detail.contains("Pending edits"))
        XCTAssertEqual(try Data(contentsOf: path), old)
    }

    func testCancellationAfterPublicationKeepsOnlyCompletedFilesAndUnlocksLibrary() async throws {
        let (model, assets) = try makePhotos(count: 3)
        defer { removeAssets(assets) }
        let batch = model.batchExport
        // Cancel at the publication boundary rather than relying on execution speed.
        let observation = batch.$outputs.filter { $0.count == 1 }.first().sink { _ in batch.cancel() }
        defer { observation.cancel() }
        batch.start(model: model, assets: assets, format: .jpeg, options: RenderExportOptions())
        let job = try XCTUnwrap(batch.task)
        XCTAssertFalse(model.canStartBatchExport)
        batch.start(model: model, assets: [assets[2]], format: .tiff, options: RenderExportOptions())
        await job.value
        defer { batch.outputs.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertTrue(batch.cancelled)
        XCTAssertEqual(batch.total, 3)
        XCTAssertEqual(batch.completed, 1)
        XCTAssertTrue(model.canStartBatchExport)
        let url = try XCTUnwrap(batch.outputs.first)
        XCTAssertNotNil(UIImage(contentsOfFile: url.path))
        let files = try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        let stem = URL(fileURLWithPath: assets[0].name).deletingPathExtension().lastPathComponent
        XCTAssertEqual(files.filter { $0.lastPathComponent.contains(stem) }.map(\.lastPathComponent), [url.lastPathComponent])
    }

    func testPressureAfterFirstPublicationPausesAndForegroundResumeKeepsSameBatch() async throws {
        let (model, assets) = try makePhotos(count: 2)
        defer { removeAssets(assets) }
        let batch = model.batchExport
        let observation = batch.$outputs.filter { $0.count == 1 }.first().sink { _ in model.memoryWarning() }
        defer { observation.cancel() }
        batch.start(model: model, assets: assets, format: .jpeg, options: .init())
        await batch.task?.value
        let first = try XCTUnwrap(batch.outputs.first)
        let jobID = try XCTUnwrap(batch.pending?.id)
        XCTAssertFalse(batch.cancelled)
        XCTAssertNotNil(batch.pauseReason)
        model.enterBackground(); batch.resume(model: model)
        XCTAssertNil(batch.task)
        model.setActive(true)
        XCTAssertNil(batch.task, "Foregrounding must not restart a pressure-paused export")
        batch.start(model: model, assets: [assets[1]], format: .tiff, options: .init())
        XCTAssertEqual(batch.pending?.id, jobID)
        batch.resume(model: model)
        await batch.task?.value
        defer { batch.outputs.forEach { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(batch.outputs.count, 2)
        XCTAssertEqual(batch.outputs.first, first)
        XCTAssertNil(batch.pending)
        XCTAssertNil(batch.pauseReason)
    }

    private func open(_ asset: ImportedAsset, model: AppModel) async throws {
        model.select(asset.id)
        let opened = expectation(description: "photo selected")
        let observation = model.$selectionLoading.filter { !$0 }.first().sink { _ in opened.fulfill() }
        await fulfillment(of: [opened], timeout: 30)
        observation.cancel()
        _ = try XCTUnwrap(model.currentEdits, model.message ?? "No validated document")
    }

    private func makePhotos(count: Int) throws -> (AppModel, [ImportedAsset]) {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("batch-test-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: source) }
        let data = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 36)).jpegData(withCompressionQuality: 1) { context in
            UIColor(white: 0.35, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 48, height: 36))
        }
        try data.write(to: source)
        let model = AppModel()
        for _ in 0..<count { model.assets.append(try AssetStore.application.importFile(source)) }
        return (model, model.assets)
    }

    private func removeAssets(_ assets: [ImportedAsset]) {
        for asset in assets { try? FileManager.default.removeItem(at: asset.sourceURL(in: AssetStore.application.root).deletingLastPathComponent()) }
    }

    private func redChannel(_ url: URL) throws -> UInt8 {
        let image = try XCTUnwrap(UIImage(contentsOfFile: url.path)?.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel[0]
    }
}
