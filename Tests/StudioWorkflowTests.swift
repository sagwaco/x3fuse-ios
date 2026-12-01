import XCTest
@testable import X3FuseNative

final class StudioWorkflowTests: XCTestCase {
    func testDragIsOneUndoStepAndNewEditDiscardsRedo() {
        var history = EditHistory()
        let initial = EditSettings()
        var halfway = initial, final = initial
        halfway.exposure = 0.5
        final.exposure = 1
        history.groupSliderEdits(true)
        history.record(initial)
        history.record(halfway)
        history.groupSliderEdits(false)
        XCTAssertEqual(history.undo(current: final), initial)
        XCTAssertFalse(history.canUndo)
        XCTAssertEqual(history.redo(current: initial), final)
        XCTAssertEqual(history.undo(current: final), initial)
        history.record(initial)
        XCTAssertFalse(history.canRedo)
    }

    @MainActor
    func testMergedSidecarRequiresValidatedMemoryBudget() {
        var edit = EditSettings()
        XCTAssertTrue(AppModel.canPrepare(edit, required: nil, available: 0))
        edit.fields["x3iSource"] = .string("merge")
        XCTAssertFalse(AppModel.canPrepare(edit, required: nil, available: .max))
        XCTAssertFalse(AppModel.canPrepare(edit, required: 100, available: 99))
        XCTAssertTrue(AppModel.canPrepare(edit, required: 100, available: 100))
    }

    @MainActor
    func testReselectDuringInitialLibraryLoadDoesNotDuplicatePhotosTile() async {
        let asset = ImportedAsset(id: UUID(), name: "existing.jpg", sourceName: "source.jpg", importedAt: .now, photoIdentifier: "existing")
        let model = AppModel()
        // Return the asset as a Photos reselect while launch has just populated the same manifest.
        await model.copyImportItems([asset], name: { $0.name }) { asset, _ in
            model.assets = [asset]
            return asset
        }
        XCTAssertEqual(model.assets.map(\.id), [asset.id])
        model.select(nil)
    }

    @MainActor
    func testLaunchListsImportsWithoutPreparingFirstImage() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let source = scratch.appendingPathComponent("camera.x3f")
        try Data("test original".utf8).write(to: source)
        let store = AssetStore(root: scratch.appendingPathComponent("assets"))
        let asset = try store.importFile(source)
        let model = AppModel(library: AssetLibrary(store: store))
        await model.start()
        XCTAssertEqual(model.assets.map(\.id), [asset.id])
        XCTAssertNil(model.selectedAsset)
        XCTAssertFalse(model.selectionLoading)
        XCTAssertNil(model.currentEdits)
        XCTAssertNil(model.message)
    }
}
