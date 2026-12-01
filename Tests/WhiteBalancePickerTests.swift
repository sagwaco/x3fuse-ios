import XCTest
import UIKit
@testable import X3FuseNative

final class WhiteBalancePickerTests: XCTestCase {
    func testFitMapsTopLeftCoordinatesWithoutSamplingLetterbox() throws {
        let fit = NeutralPickGeometry(image: CGSize(width: 400, height: 200), view: CGSize(width: 300, height: 300))
        XCTAssertEqual(fit.rect, CGRect(x: 0, y: 75, width: 300, height: 150))
        XCTAssertNil(fit.normalized(CGPoint(x: 100, y: 74)))
        XCTAssertNil(fit.normalized(CGPoint(x: 100, y: 226)))
        XCTAssertEqual(fit.normalized(CGPoint(x: 225, y: 112.5)), CGPoint(x: 0.75, y: 0.25))
        let rotated = NeutralPickGeometry(image: CGSize(width: 200, height: 400), view: CGSize(width: 300, height: 300))
        XCTAssertNil(rotated.normalized(CGPoint(x: 74, y: 100)))
        for p in [CGPoint.zero, CGPoint(x: 0.2, y: 0.7), CGPoint(x: 1, y: 1)] {
            let back = try XCTUnwrap(rotated.normalized(rotated.displayed(p)))
            XCTAssertEqual(back.x, p.x, accuracy: 1e-8); XCTAssertEqual(back.y, p.y, accuracy: 1e-8)
        }
        XCTAssertNil(NeutralPickGeometry(image: .zero, view: fit.rect.size).normalized(.zero))
    }

    @MainActor
    func testPickerSessionRejectsSourceSelectionRevisionAndDecoderChanges() {
        let asset = ImportedAsset(id: UUID(), name: "sample.x3i", sourceName: "source.x3i", importedAt: Date())
        let original = NativeEdits(assetID: asset.id, renderVersion: 20, document: RecipeDocument(sourceRevision: "original", recipe: EditSettings()))
        let session = AdjustmentSession(kind: .neutral, asset: asset, snapshot: original)
        XCTAssertTrue(session.matches(original, selectedID: asset.id))
        XCTAssertFalse(session.matches(original, selectedID: UUID()))
        XCTAssertFalse(session.matches(nil, selectedID: asset.id))
        var changed = original
        changed.document.setRecipe(EditSettings())
        XCTAssertFalse(session.matches(changed, selectedID: asset.id))
        changed = original; changed.document.sourceRevision = "new contents"
        XCTAssertFalse(session.matches(changed, selectedID: asset.id))
        changed = original; changed.decoderIdentity = "apple-raw-v1:example:8.dng"
        XCTAssertFalse(session.matches(changed, selectedID: asset.id))
        changed = original; changed.document.decoderIdentity = "apple-raw-v1:example:8.dng"
        XCTAssertFalse(session.matches(changed, selectedID: asset.id))
        changed = NativeEdits(assetID: asset.id, renderVersion: original.renderVersion + 1, document: original.document)
        XCTAssertFalse(session.matches(changed, selectedID: asset.id))
    }

    func testWorkerRefusesPickOnPreparedApplePhotoAndWhenDeactivated() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
        let data = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).jpegData(withCompressionQuality: 0.9) { context in
            UIColor.gray.setFill(); context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = try AssetStore.application.importFile(url)
        defer { try? FileManager.default.removeItem(at: asset.sourceURL(in: AssetStore.application.root).deletingLastPathComponent()) }
        let worker = EngineWorker()
        defer { worker.releaseSession() }
        let info = try await worker.prepare(asset: asset)
        let sample = { try await worker.pickWhiteBalance(asset: asset, settings: info.defaultRecipe, sourceRevision: info.sourceRevision, x: 0.5, y: 0.5) }
        do { _ = try await sample(); XCTFail("An Apple-decoded frame has no Sigma layers to sample") } catch { XCTAssertFalse(error is CancellationError) }
        worker.setActive(false)
        do { _ = try await sample(); XCTFail("An inactive worker must not sample") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: url), data)
    }
}
