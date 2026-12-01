import Combine
import UIKit
import XCTest
@testable import X3FuseNative

@MainActor
final class EditIndicatorTests: XCTestCase {
    func testRasterDraftSaveUndoResetAndConflict() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).pngData { ctx in
            UIColor.blue.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        }.write(to: url)
        let store = AssetStore.application, asset = try store.importFile(url)
        let directory = asset.sourceURL(in: store.root).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(library: AssetLibrary(store: store))
        model.assets = [asset]; model.select(asset.id)
        let deadline = Date().addingTimeInterval(10)
        while model.selectionLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.currentEdits, model.message ?? "Failed to open the test PNG")
        XCTAssertFalse(model.editedAssetIDs.contains(asset.id))
        XCTAssertNil(try store.loadEdits(for: asset).data, "Opening alone must not write a recipe")
        model.changeSettings { $0.exposure = 1 }
        XCTAssertFalse(model.editedAssetIDs.contains(asset.id), "The draft is not a saved edit")
        _ = await model.prepareForBatchExport()
        XCTAssertTrue(model.editedAssetIDs.contains(asset.id))
        let relaunched = await AssetLibrary(store: store).editedIDs(in: [asset])
        XCTAssertTrue(relaunched.contains(asset.id))
        model.undoEdit(); _ = await model.prepareForBatchExport()
        XCTAssertFalse(model.editedAssetIDs.contains(asset.id))
        model.redoEdit(); _ = await model.prepareForBatchExport()
        XCTAssertTrue(model.editedAssetIDs.contains(asset.id))
        model.resetEdits(); _ = await model.prepareForBatchExport()
        XCTAssertFalse(model.editedAssetIDs.contains(asset.id))
        let reset = await AssetLibrary(store: store).editedIDs(in: [asset])
        XCTAssertFalse(reset.contains(asset.id), "Reset leaves a recipe file, but not an edit")

        let future = Data("{\"version\":99,\"assetID\":\"\(asset.id)\"}".utf8)
        let editsURL = directory.appendingPathComponent("native-edits.json")
        try future.write(to: editsURL, options: .atomic)
        model.changeSettings { $0.exposure = 2 }
        _ = await model.prepareForBatchExport()
        XCTAssertNotNil(model.selectedSaveError)
        XCTAssertFalse(model.editedAssetIDs.contains(asset.id))
        XCTAssertEqual(try Data(contentsOf: editsURL), future)
        XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: asset.sourceURL(in: store.root)))
    }

    func testRAWLibrarySnapshotUsesSavedSourceDefaultsAndConservativeOldDocuments() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let url = sandbox.appendingPathComponent("photo.x3f")
        try Data("intentionally undecodable RAW".utf8).write(to: url)
        let store = AssetStore(root: sandbox.appendingPathComponent("Assets")), library = AssetLibrary(store: store)
        let asset = try store.importFile(url), unedited = try store.importFile(url)
        _ = try await library.setCulling(unedited, flag: .pick, stars: 5)
        let engine = EngineWorker()
        let defaults = try await engine.normalize(EditSettings(canonicalJSON: #"{"seed":1234,"sharpen":50,"film":null,"cameraProfile":"Vivid","crop":{"x":0.1,"y":0,"width":0.8,"height":1}}"#))
        let doc = RecipeDocument(sourceRevision: String(repeating: "b", count: 64), recipe: defaults)
        var saved = NativeEdits(assetID: asset.id, renderVersion: 1, document: doc, sourceDefaults: defaults)
        var bytes = try store.saveEdits(saved, for: asset, replacing: nil)
        func ids() async throws -> Set<UUID> { await AssetLibrary(store: store).editedIDs(in: [asset, unedited]) }
        var edited = try await ids(); XCTAssertEqual(edited, [])
        var crop = defaults; crop.fields["crop"] = .null
        saved.document.recipe = try await engine.normalize(crop)
        bytes = try store.saveEdits(saved, for: asset, replacing: bytes)
        edited = try await ids(); XCTAssertEqual(edited, [asset.id], "Removing an as-shot crop is an edit")

        saved.sourceDefaults = nil
        bytes = try store.saveEdits(saved, for: asset, replacing: bytes)
        edited = try await ids(); XCTAssertEqual(edited, [], "An old envelope cannot prove which crop the source had")
        var adjustment = defaults; adjustment.exposure = -1
        saved.document.recipe = try await engine.normalize(adjustment)
        bytes = try store.saveEdits(saved, for: asset, replacing: bytes)
        edited = try await ids(); XCTAssertEqual(edited, [asset.id])
        XCTAssertEqual(try store.loadEdits(for: asset).data, bytes, "Browsing must not rewrite old metadata")

        // The initial asset publication must not wait for badge IO. A newer successful reset wins over this old scan.
        let model = AppModel(library: library)
        var published = false
        let observation = model.$assets.dropFirst().sink { listed in
            guard listed.contains(asset) else { return }
            published = true
            XCTAssertTrue(model.editedAssetIDs.isEmpty)
            model.updateEditedID(asset.id, edited: false)
        }
        await model.start()
        observation.cancel()
        XCTAssertTrue(published)
        XCTAssertFalse(model.editedAssetIDs.contains(asset.id))

        let editsURL = asset.sourceURL(in: store.root).deletingLastPathComponent().appendingPathComponent("native-edits.json")
        for bad in [Data("{broken".utf8), Data("{\"version\":999,\"assetID\":\"\(asset.id)\"}".utf8), Data(repeating: 32, count: 1_048_577)] {
            try bad.write(to: editsURL, options: .atomic)
            edited = try await ids(); XCTAssertEqual(edited, [])
            XCTAssertEqual(try Data(contentsOf: editsURL), bad)
        }
        try FileManager.default.removeItem(at: editsURL)
        let target = sandbox.appendingPathComponent("external-edits.json")
        try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: editsURL, withDestinationURL: target)
        edited = try await ids(); XCTAssertEqual(edited, [])
    }
}
