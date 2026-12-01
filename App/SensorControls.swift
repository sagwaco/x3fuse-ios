import SwiftUI

/// Rows are output R/G/B, columns are bottom/middle/top sensor layers, as in x3f-render's RawColor.
struct RawLayerMix {
    static let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    static let equal = Array(repeating: 1.0 / 3, count: 9)
    // Desktop's empirical DP2 Merrill mix for a 550/660/850 nm filter; not measured band separation.
    static let aerochrome = [1.6874, 0.7225, -1.4099, -0.7473, 2.965, -1.2177, -1.5352, 1.93, 0.6052]

    var gains: [Double]
    var matrix: [Double]
    var monochrome: Bool { matrix.indices.allSatisfy { abs(matrix[$0] - matrix[$0 % 3]) < 1e-6 } }

    init?(gains: [Double]?, matrix: [Double]?) {
        guard let gains, gains.count == 3, gains.allSatisfy({ (1.0 / 64...64).contains($0) }),
              let matrix, matrix.count == 9, matrix.allSatisfy({ (-4...4).contains($0) }) else { return nil }
        self.gains = gains
        self.matrix = matrix
    }

    init?(recipe: EditSettings) {
        let raw = recipe.fields["rawColor"]?.object
        self.init(gains: Self.numbers(raw?["gains"]), matrix: Self.numbers(raw?["matrix"]))
    }

    static func numbers(_ value: JSONValue?) -> [Double]? {
        guard case .array(let values) = value, values.allSatisfy({ $0.number != nil }) else { return nil }
        return values.compactMap(\.number)
    }

    static func starting(_ recipe: EditSettings, asShot: [Double]?, monochrome: Bool) -> Self? {
        let gains = RawLayerMix(recipe: recipe)?.gains ?? numbers(recipe.fields["whiteBalanceGains"]) ?? asShot
        return Self(gains: gains, matrix: monochrome ? equal : identity)
    }

    mutating func setCoefficient(_ value: Double, row: Int, column: Int, gesture: [Double]?) {
        let shared = monochrome, offset = shared ? 0 : row * 3
        let other = (0..<3).filter { $0 != column }.map { offset + $0 }
        let original = gesture ?? matrix, remaining = 1 - value
        let sum = original[other[0]] + original[other[1]]
        let first = abs(sum) < 1e-8 ? remaining / 2 : remaining * original[other[0]] / sum
        matrix[other[0]] = max(-4, remaining - 4, min(4, remaining + 4, first))
        matrix[other[1]] = remaining - matrix[other[0]]
        matrix[offset + column] = value
        if shared { matrix = Array(repeating: Array(matrix.prefix(3)), count: 3).flatMap { $0 } }
    }

    func activate(in recipe: inout EditSettings) {
        recipe.film = nil
        recipe.fields["cameraProfile"] = .null
        recipe.fields["monochrome"] = .null
        apply(to: &recipe)
    }

    func apply(to recipe: inout EditSettings) {
        recipe.fields["rawColor"] = .object(["gains": .array(gains.map(JSONValue.number)), "matrix": .array(matrix.map(JSONValue.number))])
    }
}

/// Full spectrum layer gains and channel mix for a Sigma RAW with a raw layer mix.
struct FullSpectrumControls: View {
    @ObservedObject var model: AppModel
    let mix: RawLayerMix
    @State private var row = 0
    @State private var gestureMatrix: [Double]?
    private let layers = ["Bottom", "Middle", "Top"]
    private var asShot: [Double]? { model.imageInfo?.asShotGains }

    var body: some View {
        Picker("Base curve", selection: Binding(get: { model.settings.fields["baseCurve"] == .string("linear") ? "linear" : "sigma" },
                set: { curve in model.changeSettings { $0.fields["baseCurve"] = .string(curve) } })) {
            Text("Sigma curve").tag("sigma"); Text("Linear").tag("linear")
        }.studioSegmented().accessibilityIdentifier("editor.baseCurve")
        DisclosureGroup("Layer gains") {
            ForEach(0..<3, id: \.self) { i in
                StudioSlider(model: model, title: "\(layers[i]) gain", value: log2(mix.gains[i]), range: -6...6, step: 0.01, format: "%+.2f EV") { value in
                    editMix { $0.gains[i] = pow(2, value) }
                }
            }
            if let calibrated = RawLayerMix(gains: asShot, matrix: mix.matrix) {
                Button("Use as-shot gains") { editMix { $0.gains = calibrated.gains } }
            }
        }
        DisclosureGroup("Channel mix") {
            if !mix.monochrome {
                Picker("Output channel", selection: $row) { Text("Red").tag(0); Text("Green").tag(1); Text("Blue").tag(2) }.studioSegmented()
            }
            Menu("Mix presets") {
                if mix.monochrome {
                    Button("Equal layers") { editMix { $0.matrix = RawLayerMix.equal } }
                    ForEach(0..<3, id: \.self) { layer in
                        Button("\(layers[layer]) layer only") { editMix { $0.matrix = (0..<9).map { $0 % 3 == layer ? 1 : 0 } } }
                    }
                } else {
                    Button("Identity") { editMix { $0.matrix = RawLayerMix.identity } }
                    Button("Aerochrome · DP2 Merrill") { editMix { $0.matrix = RawLayerMix.aerochrome } }
                }
            }
            ForEach([2, 1, 0], id: \.self) { column in
                StudioSlider(model: model, title: "\(layers[column]) contribution", value: mix.matrix[(mix.monochrome ? 0 : row) * 3 + column] * 100,
                             range: -400...400, step: 1, format: "%+.0f%%", onEditing: { editing in
                    gestureMatrix = editing ? RawLayerMix(recipe: model.settings)?.matrix : nil
                }) { value in editMix { $0.setCoefficient(value / 100, row: row, column: column, gesture: gestureMatrix) } }
            }
            if !mix.monochrome {
                Menu("Swap output channels") {
                    ForEach([("Red / green", 0, 1), ("Red / blue", 0, 2), ("Green / blue", 1, 2)], id: \.0) { title, first, second in
                        Button(title) { editMix { mix in for i in 0..<3 { mix.matrix.swapAt(first * 3 + i, second * 3 + i) } } }
                    }
                }
            }
        }
    }

    private func editMix(_ update: (inout RawLayerMix) -> Void) {
        // Read the live recipe. A captured mix can be stale after undo or a new selection.
        guard model.selectedAsset?.isSigmaRAW == true, var current = RawLayerMix(recipe: model.settings) else { return }
        update(&current)
        model.changeSettings { current.apply(to: &$0) }
    }
}

/// Taking filter, warmth and tone mixer for a monochrome color source or a black and white film stock.
struct MonochromeControls: View {
    @ObservedObject var model: AppModel
    private var monoFilm: Bool { model.imageInfo?.catalog.films.first { $0.index == model.settings.filmStock }?.monochrome == true }

    var body: some View {
        if RawLayerMix(recipe: model.settings) == nil && (model.selectedAsset?.isSigmaRAW == true || monoFilm) {
            Picker("Taking filter", selection: Binding(get: {
                if case .string(let filter) = model.settings.fields["monochrome"]?.object?["filter"] { return filter }
                return "neutral"
            }, set: { filter in model.changeSettings { $0.fields["monochrome"] = .object(["filter": .string(filter)]) } })) {
                ForEach(["neutral", "yellow", "orange", "red", "green"] + (monoFilm ? [] : ["blue"]), id: \.self) { Text($0.capitalized).tag($0) }
            }.pickerStyle(.menu).accessibilityIdentifier("editor.takingFilter")
        }
        StudioSlider(model: model, title: "Warmth", value: model.settings["warmth"], range: -100...100, step: 1, format: "%+.0f") { value in
            model.changeSettings { $0["warmth"] = value }
        }
        DisclosureGroup("Tone mixer") {
            ForEach(HSLBand.allCases) { band in
                let tones = RawLayerMix.numbers(model.settings.fields["toneMixer"]) ?? Array(repeating: 0, count: 8)
                if tones.count == 8 {
                    StudioSlider(model: model, title: band.title, value: tones[band.rawValue], range: -100...100, step: 1, format: "%+.0f") { value in
                        var next = tones
                        next[band.rawValue] = value
                        model.changeSettings { $0.fields["toneMixer"] = .array(next.map(JSONValue.number)) }
                    }
                }
            }
        }
    }
}

struct StudioSlider: View {
    @ObservedObject var model: AppModel
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: String
    var id: String? = nil
    var onEditing: ((Bool) -> Void)? = nil
    let set: (Double) -> Void

    var body: some View {
        let display = String(format: format, value)
        VStack(spacing: 2) {
            HStack { Text(title); Spacer(); Text(display).font(.footnote.monospacedDigit()).foregroundStyle(.secondary) }
            Slider(value: Binding(get: { value }, set: set), in: range, step: step) { editing in
                onEditing?(editing)
                model.groupSliderEdits(editing)
            }.accessibilityLabel(title).accessibilityValue(display).accessibilityIdentifier(id ?? title)
        }
    }
}
