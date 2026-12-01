import XCTest
@testable import X3FuseNative

@MainActor
final class RemoveImportTests: XCTestCase {
    private struct Sandbox {
        let root: URL
        let store: AssetStore
        let library: AssetLibrary
        let card: URL
        let photo: URL
        let exported: URL
        let asset: ImportedAsset
        let sibling: ImportedAsset
        let bytes = Data("external original".utf8)
        var directory: URL { store.root.appendingPathComponent(asset.id.uuidString) }

        init(photoExtension: String = "x3f") throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("remove-tests-\(UUID())", isDirectory: true)
            store = AssetStore(root: root.appendingPathComponent("Support/Assets"))
            library = AssetLibrary(store: store)
            card = root.appendingPathComponent("Card/DCIM/capture.x3f")
            photo = root.appendingPathComponent("PhotoLibrary/capture.\(photoExtension)")
            exported = root.appendingPathComponent("Documents/Exports/capture.jpg")
            for url in [card, photo, exported] {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: url)
            }
            asset = try store.importFile(photo, photoIdentifier: "fixture-photos-id")
            sibling = try store.importFile(card)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
        func assertOtherFilesIntact() throws {
            for url in [card, photo, exported, sibling.sourceURL(in: store.root)] {
                XCTAssertEqual(try Data(contentsOf: url), bytes, url.path)
            }
        }
    }

    func testOldOSDNGRemovalSurvivesRelaunchWithoutPreparingItsPixels() async throws {
        let box = try Sandbox(photoExtension: "dng"); defer { box.cleanup() }
        // The fixture is intentionally not a decodable DNG, and its persisted decoder is from a different OS.
        let identity = "apple-raw-v1:Previous_OS_build:8.dng"
        let doc = RecipeDocument(version: 3, sourceRevision: String(repeating: "a", count: 64),
                                 recipe: try EditSettings(canonicalJSON: "{\"exposure\":1}"), decoderIdentity: identity)
        let edits = NativeEdits(assetID: box.asset.id, renderVersion: 1, document: doc, decoderIdentity: identity)
        _ = try box.store.saveEdits(edits, for: box.asset, replacing: nil)
        _ = try await box.library.setCulling(box.asset, flag: .pick, stars: 4)
        let model = AppModel(library: box.library)
        model.assets = [box.asset, box.sibling]
        await model.removeImportedCopy(box.asset)
        XCTAssertNil(model.message)
        XCTAssertEqual(model.assets, [box.sibling])
        XCTAssertEqual(try AssetStore(root: box.store.root).list(), [box.sibling], "Removal survives relaunch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.directory.path))
        XCTAssertFalse(model.isTransferringRecipe)
        try box.assertOtherFilesIntact()
    }

    func testCancelledOrBusyRemovalIsANoOpAndPlainRemovalNeverPreparesRAW() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let model = AppModel(library: box.library)
        model.assets = [box.asset, box.sibling]
        model.selectedID = box.asset.id
        await model.removeImportedCopy(box.asset)
        model.selectedID = nil
        model.isExporting = true
        await model.removeImportedCopy(box.asset)
        model.isExporting = false
        var checks = 0
        do {
            _ = try await box.library.removeImport(box.asset) { checks += 1; return checks == 1 }
            XCTFail("Removal continued after permission to commit was withdrawn")
        } catch is CancellationError { }
        XCTAssertTrue(try box.store.list().contains(box.asset))
        XCTAssertEqual(try Data(contentsOf: box.asset.sourceURL(in: box.store.root)), box.bytes)
        await model.removeImportedCopy(box.asset)
        XCTAssertNil(model.message)
        XCTAssertEqual(try box.store.list(), [box.sibling])
        try box.assertOtherFilesIntact()
    }

    func testUnknownFilesFutureOrInvalidSidecarsAndStaleManifestsPreventRemoval() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let hash = String(repeating: "9", count: 64)
        let futureRenderer = NativeEdits(assetID: box.asset.id, renderVersion: Int.max, document: RecipeDocument(sourceRevision: hash, recipe: EditSettings()))
        let malformedRecipe = NativeEdits(assetID: box.asset.id, renderVersion: 1, document: RecipeDocument(sourceRevision: hash,
            recipe: try EditSettings(canonicalJSON: "{\"exposure\":\"invalid\"}")))
        let manifest = box.directory.appendingPathComponent("asset.json")
        let originalManifest = try Data(contentsOf: manifest)
        var stale = box.asset
        stale.photoIdentifier = "a-different-import"
        var newer = try XCTUnwrap(JSONSerialization.jsonObject(with: originalManifest) as? [String: Any])
        newer["schemaVersion"] = 7
        for (name, bytes) in [
            (".unrecognized", Data([0x7f])),
            ("native-edits.json", Data("{\"version\":999,\"assetID\":\"\(box.asset.id)\"}".utf8)),
            ("native-edits.json", Data("broken".utf8)),
            ("native-edits.json", try JSONEncoder().encode(futureRenderer)),
            ("native-edits.json", try JSONEncoder().encode(malformedRecipe)),
            ("culling.json", Data("{\"version\":2,\"flag\":\"pick\",\"stars\":0}".utf8)),
            ("asset.json", try JSONEncoder().encode(stale)),
            ("asset.json", try JSONSerialization.data(withJSONObject: newer))
        ] {
            let url = box.directory.appendingPathComponent(name)
            try bytes.write(to: url, options: .atomic)
            do { _ = try await box.library.removeImport(box.asset) { true }; XCTFail("Removed asset with \(name)") }
            catch { XCTAssertEqual(try Data(contentsOf: url), bytes) }
            if name == "asset.json" { try originalManifest.write(to: url, options: .atomic) }
            else { try FileManager.default.removeItem(at: url) }
            XCTAssertEqual(try Data(contentsOf: box.asset.sourceURL(in: box.store.root)), box.bytes)
        }
        try box.assertOtherFilesIntact()
    }

    func testReplacementLinksOrChangeBeforeCommitNeverRemoveExternalFiles() async throws {
        let box = try Sandbox(); defer { box.cleanup() }
        let link = box.directory.appendingPathComponent("culling.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: box.exported)
        do { _ = try await box.library.removeImport(box.asset) { true }; XCTFail("Removed an import containing a symlink") }
        catch { XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), box.exported.path) }
        try FileManager.default.removeItem(at: link)
        let original = box.asset.sourceURL(in: box.store.root)
        try FileManager.default.removeItem(at: original)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: box.card)
        do { _ = try await box.library.removeImport(box.asset) { true }; XCTFail("Accepted an external source link") }
        catch { XCTAssertEqual(try Data(contentsOf: box.card), box.bytes) }
        try FileManager.default.removeItem(at: original)
        try box.bytes.write(to: original)
        let traversal = ImportedAsset(id: box.asset.id, name: box.asset.name, sourceName: "../../Card/DCIM/capture.x3f", importedAt: box.asset.importedAt)
        do { _ = try await box.library.removeImport(traversal) { true }; XCTFail("Accepted a traversal source") }
        catch { XCTAssertTrue(FileManager.default.fileExists(atPath: box.directory.path)) }
        let added = box.directory.appendingPathComponent("changed-after-confirmation")
        var checks = 0
        do {
            _ = try await box.library.removeImport(box.asset) {
                checks += 1
                if checks == 2 { try? box.bytes.write(to: added) }
                return true
            }
            XCTFail("Removed an import that changed while awaiting validation")
        } catch { XCTAssertEqual(try Data(contentsOf: added), box.bytes) }
        XCTAssertTrue(try box.store.list().contains(box.asset))
        try box.assertOtherFilesIntact()
    }
}
