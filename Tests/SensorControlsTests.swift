import XCTest
@testable import X3FuseNative

final class SensorControlsTests: XCTestCase {
    private let engine = EngineWorker()
    private let info = ImageInfo(width: 1, height: 1, sourceRevision: "test", renderVersion: 1,
                                 defaultRecipe: EditSettings(), asShotTemperature: 6500,
                                 catalog: FilmCatalog(films: [FilmStock(index: 20, key: "kodak_doublex", name: "Double-X", monochrome: true)], defaultFilm: [:]),
                                 prepareMilliseconds: 0, cameraProfiles: [.init(id: "Standard", name: "Standard")])

    func testInfraredRoundTripUsesRealLayerGainsAndKeepsOtherEdits() async throws {
        var original = try await engine.normalize(EditSettings(canonicalJSON: """
        {"seed":54321,"film":{"film":2,"paper":3,"evFilm":0.5},"temperature":5300,"whiteBalanceGains":[2,1,1.5],
         "exposure":0.75,"fillLight":-1.2,"baseCurve":"linear","rotation":1,"monochrome":{"filter":"yellow"}}
        """))
        let legacy = original.fields
        let raw = try XCTUnwrap(RawLayerMix.starting(original, asShot: [3, 1, 3], monochrome: false))
        raw.activate(in: &original)
        var ir = try await engine.normalize(original)
        XCTAssertNil(ir.film)
        XCTAssertEqual(ir.fields["monochrome"], .null)
        XCTAssertEqual(ir.fields["cameraProfile"], .null)
        XCTAssertEqual(RawLayerMix(recipe: ir)?.gains, [2, 1, 1.5])
        XCTAssertEqual(RawLayerMix(recipe: ir)?.matrix, RawLayerMix.identity)
        var mono = try XCTUnwrap(RawLayerMix.starting(ir, asShot: nil, monochrome: true))
        mono.setCoefficient(-3, row: 2, column: 0, gesture: nil)
        mono.apply(to: &ir)
        let restored = try await engine.normalize(EditSettings(canonicalJSON: try await engine.normalize(ir).json))
        let restoredMix = try XCTUnwrap(RawLayerMix(recipe: restored))
        XCTAssertTrue(restoredMix.monochrome)
        XCTAssertEqual(restoredMix.matrix, [-3, 2, 2, -3, 2, 2, -3, 2, 2])
        for key in ["seed", "exposure", "fillLight", "whiteBalanceGains", "temperature", "baseCurve", "rotation"] {
            XCTAssertEqual(restored.fields[key], legacy[key], key)
        }
        let standard = try await engine.applyLook("Standard", to: restored)
        XCTAssertNil(RawLayerMix(recipe: standard))
        XCTAssertEqual(standard.fields["whiteBalanceGains"], legacy["whiteBalanceGains"])
        XCTAssertNil(RawLayerMix.starting(EditSettings(), asShot: nil, monochrome: true))
    }

    func testSignedMixStaysInBoundsAndKeepsRatioThroughFullContribution() throws {
        var mix = try XCTUnwrap(RawLayerMix(gains: [1, 1, 1], matrix: [0.6, 0.3, 0.1, 0, 1, 0, 0, 0, 1]))
        let initial = mix.matrix
        for value in [1.0, 0.2, -4, 4] {
            mix.setCoefficient(value, row: 0, column: 0, gesture: initial)
            XCTAssertEqual(mix.matrix.prefix(3).reduce(0, +), 1, accuracy: 1e-6)
            XCTAssertTrue(mix.matrix.allSatisfy { (-4...4).contains($0) })
            XCTAssertEqual(mix.matrix.suffix(6), initial.suffix(6))
            if value == 0.2 { XCTAssertEqual(mix.matrix[1], 0.6, accuracy: 1e-6) }
        }
    }

    func testClipboardIsDirectionalAndPreservesDestinationGeometryAndSeed() async throws {
        let sigma = try await engine.normalize(EditSettings(canonicalJSON: """
        {"film":null,"rawColor":{"gains":[2,1,1.2],"matrix":[1,0,0,0,1,0,0,0,1]},"baseCurve":"linear",
         "whiteBalanceGains":[2,1,1.2],"temperature":4800,"denoise":8,"fillLight":1.4,"exposure":1.25,
         "crop":{"x":0.2,"y":0.1,"width":0.4,"height":0.7},"rotation":2,"pitch":15,"yaw":-10,"straighten":0.5,"seed":1234}
        """))
        let apple = try await engine.normalize(EditSettings(canonicalJSON: """
        {"film":null,"denoise":0,"seed":777,"contrast":15,"rotation":1,"sharpen":18,"texture":25,"wheels":{"balance":30}}
        """))
        let photo = try await CopiedAdjustments(recipe: sigma, kind: .sigma).applied(to: apple, targetKind: .photo, info: info, worker: engine)
        XCTAssertEqual(photo.exposure, sigma.exposure)
        for key in ["crop", "rotation", "pitch", "yaw", "straighten", "seed", "rawColor", "baseCurve", "temperature", "whiteBalanceGains", "denoise", "fillLight", "dngDemosaic", "x3iSource"] {
            XCTAssertEqual(photo.fields[key], apple.fields[key], key)
        }
        XCTAssertEqual(photo.fields["wheels"], sigma.fields["wheels"])
        let pasted = try await CopiedAdjustments(recipe: apple, kind: .photo).applied(to: sigma, targetKind: .sigma, info: info, worker: engine)
        for key in ["rawColor", "baseCurve", "temperature", "whiteBalanceGains", "denoise", "fillLight", "crop", "seed"] {
            XCTAssertEqual(pasted.fields[key], sigma.fields[key], key)
        }
        for key in ["exposure", "contrast", "sharpen", "texture", "wheels"] { XCTAssertEqual(pasted.fields[key], apple.fields[key], key) }
        let sigmaToSigma = try await CopiedAdjustments(recipe: sigma, kind: .sigma).applied(to: apple, targetKind: .sigma, info: info, worker: engine)
        XCTAssertEqual(sigmaToSigma.fields["rawColor"], sigma.fields["rawColor"])
        XCTAssertEqual(sigmaToSigma.fields["fillLight"], sigma.fields["fillLight"])
        XCTAssertEqual(sigmaToSigma.fields["seed"], apple.fields["seed"])
    }

    func testAppleWhiteBalancePastesOnlyBetweenAppleRAWDecoders() async throws {
        let destination = try EditSettings(canonicalJSON: #"{"temperature":5500,"tint":12,"denoise":0}"#)
        var recipe = EditSettings()
        for temperature in [Double(2850), nil] {
            recipe.temperature = temperature
            recipe.tint = temperature == nil ? 0 : -15
            let copied = CopiedAdjustments(recipe: recipe, kind: .appleRAW)
            for kind: CopiedAdjustments.Source in [.appleRAW, .sigma, .photo] {
                let target = kind == .photo ? EditSettings() : destination
                let applied = try await copied.applied(to: target, targetKind: kind, info: info, worker: engine)
                XCTAssertEqual(applied.temperature, kind == .appleRAW ? temperature : target.temperature)
                XCTAssertEqual(applied.tint, kind == .appleRAW ? recipe.tint : target.tint)
            }
        }
    }

    func testPasteTransfersFilmFilterButNotAnUnavailableCameraLookOrUnknownFields() async throws {
        let blackAndWhite = try await engine.applyLook("kodak_doublex", to: EditSettings())
        var filtered = blackAndWhite
        filtered.fields["monochrome"] = .object(["filter": .string("red")])
        let photo = try await CopiedAdjustments(recipe: filtered, kind: .sigma).applied(to: EditSettings(canonicalJSON: "{\"film\":null,\"denoise\":0}"), targetKind: .photo, info: info, worker: engine)
        XCTAssertEqual(photo.film, blackAndWhite.film)
        XCTAssertEqual(photo.fields["monochrome"], filtered.fields["monochrome"])
        let unavailable = try await engine.applyLook("FCBlue", to: EditSettings())
        let pasted = try await CopiedAdjustments(recipe: unavailable, kind: .sigma).applied(to: filtered, targetKind: .sigma, info: info, worker: engine)
        XCTAssertEqual(pasted.film, blackAndWhite.film)
        XCTAssertEqual(pasted.fields["monochrome"], filtered.fields["monochrome"])
        do {
            _ = try await CopiedAdjustments(recipe: EditSettings(canonicalJSON: "{\"unknownSensorTune\":5}"), kind: .sigma)
                .applied(to: filtered, targetKind: .photo, info: info, worker: engine)
            XCTFail("Unsupported recipes must not be salvaged for paste")
        } catch { XCTAssertTrue(error.localizedDescription.contains("unknownSensorTune")) }
    }
}
