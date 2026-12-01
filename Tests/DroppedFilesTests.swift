import XCTest
import UniformTypeIdentifiers
@testable import X3FuseNative

final class DroppedFilesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("drop-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func file(_ name: String, in folder: String, bytes: [UInt8]) throws -> URL {
        let directory = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func contents(_ url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
    }

    func testDecisionKeepsOriginalsAndRejectsRenditions() throws {
        let dng = try XCTUnwrap(UTType(filenameExtension: "dng"))
        let x3f = try XCTUnwrap(UTType(filenameExtension: "x3f"))
        XCTAssertEqual(DroppedFiles.decision(registered: [dng, .jpeg], suggestedName: "L100.DNG"), .accept(dng, filename: "L100.DNG"))
        XCTAssertEqual(DroppedFiles.decision(registered: [.data], suggestedName: "SDIM1.X3F"), .accept(.data, filename: "SDIM1.X3F"))
        XCTAssertEqual(DroppedFiles.decision(registered: [x3f], suggestedName: "SDIM1.x3f"), .accept(x3f, filename: "SDIM1.x3f"))
        // A RAW name offered only as a rendered image is never flattened.
        XCTAssertEqual(DroppedFiles.decision(registered: [.jpeg, .tiff], suggestedName: "L100.DNG"), .notOriginal)
        XCTAssertEqual(DroppedFiles.decision(registered: [.heic, .jpeg], suggestedName: "IMG_1"), .accept(.heic, filename: "IMG_1.heic"))
        XCTAssertEqual(DroppedFiles.decision(registered: [.heic, .jpeg], suggestedName: nil), .accept(.heic, filename: "Dropped Image.heic"))
        XCTAssertEqual(DroppedFiles.decision(registered: [.webP, .jpeg], suggestedName: "pic"), .notOriginal)
        XCTAssertEqual(DroppedFiles.decision(registered: [.folder], suggestedName: "DCIM"), .folder)
        XCTAssertEqual(DroppedFiles.decision(registered: [.plainText], suggestedName: "notes.txt"), .unsupported)
        // A known name with an unsupported extension is refused, never renamed to the rendition type.
        XCTAssertEqual(DroppedFiles.decision(registered: [.jpeg], suggestedName: "raw.unknownraw"), .unsupported)
        XCTAssertEqual(DroppedFiles.decision(registered: [.jpeg], suggestedName: "art.psd"), .unsupported)
        // A bare file URL is a link, not the file contents.
        XCTAssertEqual(DroppedFiles.decision(registered: [.fileURL], suggestedName: "L100.DNG"), .notOriginal)
        XCTAssertEqual(DroppedFiles.decision(registered: [.fileURL], suggestedName: nil), .notOriginal)
        XCTAssertEqual(DroppedFiles.safeName(""), "Dropped Image")
    }

    func testUnnamedRAWIsPreferredOnlyWhenUnambiguous() throws {
        let dng = try XCTUnwrap(UTType(filenameExtension: "dng"))
        let cr3 = try XCTUnwrap(UTType(filenameExtension: "cr3"))
        let nef = try XCTUnwrap(UTType(filenameExtension: "nef"))
        // A rendered format listed first never replaces the RAW.
        XCTAssertEqual(DroppedFiles.decision(registered: [.jpeg, dng], suggestedName: nil), .accept(dng, filename: "Dropped Image.dng"))
        XCTAssertEqual(DroppedFiles.decision(registered: [.heic, dng, .jpeg], suggestedName: "IMG_1"), .accept(dng, filename: "IMG_1.dng"))
        XCTAssertEqual(DroppedFiles.decision(registered: [dng, .rawImage, .jpeg], suggestedName: "IMG_2"), .accept(dng, filename: "IMG_2.dng"))
        // Several genuine RAW candidates, or only the abstract RAW type, are ambiguous.
        XCTAssertEqual(DroppedFiles.decision(registered: [dng, cr3, .jpeg], suggestedName: "IMG_3"), .notOriginal)
        XCTAssertEqual(DroppedFiles.decision(registered: [.jpeg, nef, dng], suggestedName: nil), .notOriginal)
        XCTAssertEqual(DroppedFiles.decision(registered: [.jpeg, .rawImage], suggestedName: nil), .notOriginal)
        // Without any RAW, the highest-fidelity supported image is still used.
        XCTAssertEqual(DroppedFiles.decision(registered: [.heic, .jpeg], suggestedName: "IMG_4"), .accept(.heic, filename: "IMG_4.heic"))
        XCTAssertEqual(DroppedFiles.safeName("../../evil.dng"), "evil.dng")
        XCTAssertEqual(DroppedFiles.safeName(".."), "Dropped Image")
        XCTAssertEqual(DroppedFiles.safeName(".hidden.dng"), "Dropped Image")
        XCTAssertEqual(DroppedFiles.safeName(nil), "Dropped Image")
        XCTAssertEqual(DroppedFiles.safeName("a\\b:c.jpg"), "a-b-c.jpg")
    }

    /// Imports two same-named files from different folders. The names are set explicitly,
    /// because iOS does not promise a suggested name for NSItemProvider(contentsOf:).
    private func importPair(named name: String?) async throws -> (names: [String], copies: [Data?], staging: URL) {
        let first = try file("IMG_0001.jpg", in: "card-a", bytes: [1, 2, 3])
        let second = try file("IMG_0001.jpg", in: "card-b", bytes: [4, 5, 6, 7])
        let providers = try [first, second].map { url -> NSItemProvider in
            let provider = try XCTUnwrap(NSItemProvider(contentsOf: url))
            provider.suggestedName = name
            return provider
        }
        let plan = DroppedFiles.plan(providers)
        XCTAssertNil(plan.message)
        XCTAssertEqual(plan.items.count, 2)
        let library = AssetLibrary(store: AssetStore(root: root.appendingPathComponent("Assets", isDirectory: true)))
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        var imported: [ImportedAsset] = []
        for item in plan.items { imported.append(try await DroppedFiles.importItem(item, root: staging, library: library)) }
        XCTAssertNotEqual(imported[0].id, imported[1].id)
        XCTAssertEqual(try Data(contentsOf: first), Data([1, 2, 3]), "The dropped original is unchanged.")
        return (imported.map(\.name), imported.map { try? Data(contentsOf: $0.sourceURL(in: library.root)) }, staging)
    }

    func testDuplicateBasenamesKeepTheirNamesAndBytes() async throws {
        let result = try await importPair(named: "IMG_0001.jpg")
        XCTAssertEqual(result.names, ["IMG_0001.jpg", "IMG_0001.jpg"])
        XCTAssertEqual(result.copies, [Data([1, 2, 3]), Data([4, 5, 6, 7])])
        XCTAssertEqual(contents(result.staging), [], "Staging folders are removed after each import.")
    }

    func testUnnamedDropsUseANeutralNameAndKeepBytes() async throws {
        let result = try await importPair(named: nil)
        XCTAssertEqual(result.names, ["Dropped Image.jpeg", "Dropped Image.jpeg"])
        XCTAssertEqual(result.copies, [Data([1, 2, 3]), Data([4, 5, 6, 7])])
        XCTAssertEqual(contents(result.staging), [])
    }

    func testStagedCopyOutlivesProviderTemporaryFile() async throws {
        let source = try file("A.jpg", in: "src", bytes: [9, 9, 9])
        let item = try XCTUnwrap(DroppedFiles.plan([XCTUnwrap(NSItemProvider(contentsOf: source))]).items.first)
        let folder = root.appendingPathComponent("stage", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let staged = try await DroppedFiles.stage(item, in: folder)
        XCTAssertEqual(staged.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: staged), Data([9, 9, 9]))
    }

    private final class Box<Value>: @unchecked Sendable { var value: Value?; init() {} }

    /// A provider that finishes only when its progress is cancelled, or never when `honorsCancel` is false.
    private func slowProvider(started: XCTestExpectation, progress: Box<Progress>, honorsCancel: Bool) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = "Slow.jpg"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            let loading = Progress(totalUnitCount: 1)
            if honorsCancel { loading.cancellationHandler = { completion(nil, false, CocoaError(.userCancelled)) } }
            progress.value = loading
            started.fulfill()
            return loading
        }
        return provider
    }

    /// Fails with a timeout instead of hanging if cancellation does not end the import.
    private func assertCancellation(honorsCancel: Bool) async throws {
        let started = expectation(description: "provider started")
        let finished = expectation(description: "import ended")
        let progress = Box<Progress>()
        let outcome = Box<Error>()
        let item = try XCTUnwrap(DroppedFiles.plan([slowProvider(started: started, progress: progress, honorsCancel: honorsCancel)]).items.first)
        let library = AssetLibrary(store: AssetStore(root: root.appendingPathComponent("Assets", isDirectory: true)))
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let task = Task {
            defer { finished.fulfill() }
            do { _ = try await DroppedFiles.importItem(item, root: staging, library: library) }
            catch { outcome.value = error }
        }
        await fulfillment(of: [started], timeout: 10)
        let cancelled = ContinuousClock.now
        task.cancel()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertLessThan(cancelled.duration(to: .now), .seconds(5))
        XCTAssertTrue(outcome.value is CancellationError, "\(String(describing: outcome.value))")
        XCTAssertEqual(progress.value?.isCancelled, true, "The provider's load is cancelled too.")
        XCTAssertEqual(contents(staging), [])
        let listed = try await library.list()
        XCTAssertEqual(listed, [])
    }

    func testCancellationDuringLoadStopsProviderAndCleansStaging() async throws {
        try await assertCancellation(honorsCancel: true)
    }

    func testCancellationReturnsEvenIfProviderNeverCallsBack() async throws {
        try await assertCancellation(honorsCancel: false)
    }

    func testProviderURLWithErrorIsRefused() async throws {
        let source = try file("Partial.jpg", in: "src", bytes: [1, 2])
        let provider = NSItemProvider()
        provider.suggestedName = "Partial.jpg"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            completion(source, false, CocoaError(.fileReadCorruptFile))
            return nil
        }
        let item = try XCTUnwrap(DroppedFiles.plan([provider]).items.first)
        let library = AssetLibrary(store: AssetStore(root: root.appendingPathComponent("Assets", isDirectory: true)))
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        do {
            _ = try await DroppedFiles.importItem(item, root: staging, library: library)
            XCTFail("A URL that comes with an error must not import.")
        } catch {}
        XCTAssertEqual(contents(staging), [])
        let listed = try await library.list()
        XCTAssertEqual(listed, [])
    }

    func testFailingProviderLeavesNoPartialFiles() async throws {
        let provider = NSItemProvider()
        provider.suggestedName = "Broken.jpg"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            completion(nil, false, CocoaError(.fileReadCorruptFile))
            return nil
        }
        let item = try XCTUnwrap(DroppedFiles.plan([provider]).items.first)
        let library = AssetLibrary(store: AssetStore(root: root.appendingPathComponent("Assets", isDirectory: true)))
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        do {
            _ = try await DroppedFiles.importItem(item, root: staging, library: library)
            XCTFail("A failed provider must not import.")
        } catch {}
        XCTAssertEqual(contents(staging), [])
        let listed = try await library.list()
        XCTAssertEqual(listed, [])
    }

    @MainActor
    func testDropIsRefusedWhileAnotherImportRunsAndRenditionsAreExplained() throws {
        let model = AppModel(library: AssetLibrary(store: AssetStore(root: root.appendingPathComponent("Assets", isDirectory: true))))
        let rendition = NSItemProvider()
        rendition.suggestedName = "L100.DNG"
        rendition.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { completion in
            completion(Data([0]), nil)
            return nil
        }
        XCTAssertFalse(DroppedFiles.importDrop([rendition], model: model, root: root))
        XCTAssertTrue(model.message?.contains("Import from Files") == true)
        XCTAssertFalse(model.isImporting)

        model.message = nil
        model.runImport { try await Task.sleep(for: .seconds(60)) }
        XCTAssertTrue(model.isImporting)
        let source = try file("A.jpg", in: "src", bytes: [1])
        XCTAssertFalse(DroppedFiles.importDrop([try XCTUnwrap(NSItemProvider(contentsOf: source))], model: model, root: root))
        XCTAssertEqual(model.message, "Finish the current import or export, then drop the files again.")
        model.cancelImport()
    }
}
