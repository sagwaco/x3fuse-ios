import Combine
import XCTest
@testable import X3FuseNative

final class ExportJobTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let files: AssetStore
        let store: ExportJobStore
        let original: ImportedAsset
        let job: ExportJob
        let item: ExportJob.Item
        let snapshot: ExportJobSnapshot

        init() async throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            files = AssetStore(root: root.appendingPathComponent("Assets"))
            store = ExportJobStore(root: root.appendingPathComponent("Jobs"), exports: root.appendingPathComponent("Exports"))
            let source = root.appendingPathComponent("photo.x3f")
            try Data("original".utf8).write(to: source)
            original = try files.importFile(source)
            job = try await store.create(assets: [original], format: .jpeg, options: .init(), originalOptions: .init(),
                                         sourceRoot: files.root, unsaved: [], editor: nil, fromEditor: false)
            item = try XCTUnwrap(job.items.first)
            let edits = NativeEdits(assetID: original.id, renderVersion: 1, document: .init(sourceRevision: "abc", recipe: .init()))
            snapshot = ExportJobSnapshot(edits: edits, width: 16, height: 12)
            try await store.bind(snapshot, job: job, item: item)
        }
    }

    func testRecipeIsFrozenAndChangedSourceOrSnapshotCannotReuseWork() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = f.original.sourceURL(in: f.files.root)
        let future = Data("{\"version\":999}".utf8)
        try future.write(to: source.deletingLastPathComponent().appendingPathComponent("native-edits.json"))
        let input = try await f.store.input(f.job, f.item, sourceRoot: f.files.root)
        guard case .empty = input.content else { return XCTFail("Read changed library edits into an existing job") }
        var changed = f.snapshot.edits
        changed.document.recipe.exposure = 2
        do { try await f.store.bind(.init(edits: changed, width: 16, height: 12), job: f.job, item: f.item); XCTFail("Replaced a frozen recipe") } catch { }
        let actual = try await f.store.snapshot(f.job, f.item)
        XCTAssertEqual(actual, f.snapshot)
        try Data("new original".utf8).write(to: source, options: .atomic)
        do { _ = try await f.store.input(f.job, f.item, sourceRoot: f.files.root); XCTFail("Accepted replaced source") } catch { }
    }

    func testCrashAroundPublicationRecognizesOneFileAndCancelOnlyDiscardsOwnedScratch() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let out = try await f.store.stagedURL(f.job, f.item), bytes = Data("encoded".utf8)
        try bytes.write(to: out)
        try await f.store.seal(f.job, f.item, staged: out, warnings: ["note"])
        let other = f.root.appendingPathComponent("Jobs/unrelated/keep")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let dest = await f.store.destination(f.job, f.item)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Simulate termination after the public hard link, before result.json.
        let receipt = out.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("receipt")
        try FileManager.default.linkItem(at: out, to: receipt)
        try FileManager.default.linkItem(at: receipt, to: dest)
        let reopened = ExportJobStore(root: f.root.appendingPathComponent("Jobs"), exports: f.root.appendingPathComponent("Exports"))
        let found = try await reopened.discover()
        XCTAssertEqual(found?.id, f.job.id)
        for _ in 0..<2 {
            guard case .saved(let warnings) = try await reopened.outcome(f.job, f.item) else { return XCTFail("Lost published output") }
            XCTAssertEqual(warnings, ["note"])
        }
        try await reopened.discard(f.job)
        let remaining = try await reopened.discover()
        XCTAssertNil(remaining)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(try Data(contentsOf: dest), bytes)
        XCTAssertEqual(try Data(contentsOf: f.original.sourceURL(in: f.files.root)), Data("original".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path), [dest.lastPathComponent])
    }

    func testUnsealedPartialAndTamperedSealNeverPublishOrOverwriteACollision() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let staged = try await f.store.stagedURL(f.job, f.item)
        try Data("partial".utf8).write(to: staged)
        let incomplete = try await f.store.verifiedStaged(f.job, f.item)
        XCTAssertNil(incomplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        try Data("encoded".utf8).write(to: staged)
        try await f.store.seal(f.job, f.item, staged: staged, warnings: [])
        try Data("damaged".utf8).write(to: staged)
        do { _ = try await f.store.verifiedStaged(f.job, f.item); XCTFail("Reused damaged bytes") } catch { }
        do { _ = try await f.store.publish(f.job, f.item, staged: staged, warnings: []); XCTFail("Published a changed sealed file") } catch { }
        try Data("valid".utf8).write(to: staged)
        try await f.store.seal(f.job, f.item, staged: staged, warnings: [])
        let dest = await f.store.destination(f.job, f.item)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("unrelated".utf8).write(to: dest)
        do { _ = try await f.store.publish(f.job, f.item, staged: staged, warnings: []); XCTFail("Overwrote a collision") } catch { }
        XCTAssertEqual(try Data(contentsOf: dest), Data("unrelated".utf8))
    }

    func testStorageExhaustionPausesTheJob() {
        XCTAssertNotNil(ExportPaused.forDisk(CocoaError(.fileWriteOutOfSpace)))
        XCTAssertNotNil(ExportPaused.forDisk(POSIXError(.EDQUOT)))
        XCTAssertNil(ExportPaused.forDisk(POSIXError(.EACCES)))
    }

    @MainActor
    func testUnreadableAndFutureJobsNeedExplicitDiscardAndRejectReplacement() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let manifest = f.root.appendingPathComponent("Jobs/\(f.job.id.uuidString)/job.json")
        var future = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        future["version"] = 999
        try Data("garbage".utf8).write(to: manifest, options: .atomic)
        let model = AppModel(library: AssetLibrary(store: f.files), jobStore: f.store)
        await model.start()
        XCTAssertTrue(model.assets.contains(f.original), "A corrupt job must not block loading the library")
        let old = try XCTUnwrap(model.batchExport.unreadable)
        XCTAssertEqual(try Data(contentsOf: manifest), Data("garbage".utf8))
        let next = try JSONSerialization.data(withJSONObject: future)
        try next.write(to: manifest, options: .atomic)
        do { try await f.store.discard(old); XCTFail("An old confirmation removed its replacement") } catch { }
        XCTAssertEqual(try Data(contentsOf: manifest), next)
        do { _ = try await f.store.discover(); XCTFail("Accepted unsupported job") }
        catch let problem as UnreadableExportJob { try await f.store.discard(problem) }
        let remaining = try await f.store.discover()
        XCTAssertNil(remaining)
        XCTAssertEqual(try Data(contentsOf: f.original.sourceURL(in: f.files.root)), Data("original".utf8))
    }

    @MainActor
    func testRelaunchOffersResumeWithoutStartingAutomaticallyAndCancelWorksWhilePaused() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let model = AppModel(library: AssetLibrary(store: f.files), jobStore: f.store)
        try await model.batchExport.recover(model: model)
        XCTAssertEqual(model.batchExport.pending?.id, f.job.id)
        XCTAssertNotNil(model.batchExport.pauseReason)
        model.setActive(false); model.setActive(true)
        XCTAssertNil(model.batchExport.task)
        XCTAssertFalse(model.canStartBatchExport)
        model.batchExport.cancel()
        await model.batchExport.task?.value
        XCTAssertTrue(model.batchExport.cancelled)
        XCTAssertTrue(model.canStartBatchExport)
        let remaining = try await f.store.discover()
        XCTAssertNil(remaining)
    }
}
