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

struct SensorControls: View {
    @ObservedObject var model: AppModel
    @State private var row = 0
    @State private var gestureMatrix: [Double]?
    @State private var picker: NeutralPickSession?
    private let layers = ["Bottom", "Middle", "Top"]
    private var sigma: Bool { model.selectedAsset?.isSigmaRAW == true }
    private var monoFilm: Bool { model.imageInfo?.catalog.films.first { $0.index == model.settings.filmStock }?.monochrome == true }
    private var mix: RawLayerMix? { RawLayerMix(recipe: model.settings) }
    private var asShot: [Double]? { model.imageInfo?.asShotGains }

    var body: some View {
        if sigma {
            DisclosureGroup("Sigma RAW") {
                slider("X3 Fill Light", value: model.settings["fillLight"], range: -2...2, step: 0.1, format: "%+.1f") { value in
                    model.changeSettings { $0["fillLight"] = value }
                }
                Button("Pick neutral white balance…", systemImage: "eyedropper") {
                    if let asset = model.selectedAsset, asset.isSigmaRAW, let snapshot = model.currentEdits {
                        picker = NeutralPickSession(asset: asset, snapshot: snapshot)
                    }
                }.accessibilityIdentifier("editor.neutralPicker")
                Menu {
                    Button("False color infrared") { activate(monochrome: false) }
                    Button("Monochrome infrared") { activate(monochrome: true) }
                } label: {
                    LabeledContent("Full spectrum", value: mix.map { $0.monochrome ? "Monochrome infrared" : "False color infrared" } ?? "Off")
                }.disabled(RawLayerMix.starting(model.settings, asShot: asShot, monochrome: false) == nil)
                if let mix { rawControls(mix) }
                else if model.settings.temperature != nil || model.settings.tint != 0, !model.settings.hasWhiteBalanceGains {
                    Text("Infrared starts with the camera’s as-shot layer gains. Your calibrated white balance is kept for camera matching.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }.accessibilityIdentifier("editor.sigmaRaw")
                .sheet(item: $picker) { WhiteBalancePicker(model: model, session: $0) }
        }
        if model.settings.hasMonochromeColorSource || monoFilm {
            DisclosureGroup("Monochrome controls") {
                if mix == nil && (sigma || monoFilm) {
                    Picker("Taking filter", selection: Binding(get: {
                        if case .string(let filter) = model.settings.fields["monochrome"]?.object?["filter"] { return filter }
                        return "neutral"
                    }, set: { filter in model.changeSettings { $0.fields["monochrome"] = .object(["filter": .string(filter)]) } })) {
                        ForEach(["neutral", "yellow", "orange", "red", "green"] + (monoFilm ? [] : ["blue"]), id: \.self) { Text($0.capitalized).tag($0) }
                    }
                }
                slider("Warmth", value: model.settings["warmth"], range: -100...100, step: 1, format: "%+.0f") { value in
                    model.changeSettings { $0["warmth"] = value }
                }
                DisclosureGroup("Tone mixer") {
                    ForEach(HSLBand.allCases) { band in
                        let tones = RawLayerMix.numbers(model.settings.fields["toneMixer"]) ?? Array(repeating: 0, count: 8)
                        if tones.count == 8 {
                            slider(band.title, value: tones[band.rawValue], range: -100...100, step: 1, format: "%+.0f") { value in
                                var next = tones
                                next[band.rawValue] = value
                                model.changeSettings { $0.fields["toneMixer"] = .array(next.map(JSONValue.number)) }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func rawControls(_ raw: RawLayerMix) -> some View {
        Text("Full spectrum bypasses calibrated camera color. Tune layer gains and the channel mix for your filter.")
            .font(.footnote).foregroundStyle(.secondary)
        Picker("Base curve", selection: Binding(get: { model.settings.fields["baseCurve"] == .string("linear") ? "linear" : "sigma" },
                set: { curve in model.changeSettings { $0.fields["baseCurve"] = .string(curve) } })) {
            Text("Sigma").tag("sigma"); Text("Linear").tag("linear")
        }
        DisclosureGroup("Layer gains") {
            ForEach(0..<3, id: \.self) { i in
                slider("\(layers[i]) gain", value: log2(raw.gains[i]), range: -6...6, step: 0.01, format: "%+.2f EV") { value in
                    editMix { $0.gains[i] = pow(2, value) }
                }
            }
            if let calibrated = RawLayerMix(gains: asShot, matrix: raw.matrix) {
                Button("Use as-shot gains") { editMix { $0.gains = calibrated.gains } }
            }
        }
        DisclosureGroup("Channel mix") {
            if !raw.monochrome {
                Picker("Output channel", selection: $row) { Text("Red").tag(0); Text("Green").tag(1); Text("Blue").tag(2) }.pickerStyle(.segmented)
            }
            Menu("Mix presets") {
                if raw.monochrome {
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
                slider("\(layers[column]) contribution", value: raw.matrix[(raw.monochrome ? 0 : row) * 3 + column] * 100,
                       range: -400...400, step: 1, format: "%+.0f%%", onEditing: { editing in
                    gestureMatrix = editing ? mix?.matrix : nil
                }) { value in editMix { $0.setCoefficient(value / 100, row: row, column: column, gesture: gestureMatrix) } }
            }
            if !raw.monochrome {
                Menu("Swap output channels") {
                    ForEach([("Red / green", 0, 1), ("Red / blue", 0, 2), ("Green / blue", 1, 2)], id: \.0) { title, first, second in
                        Button(title) { editMix { mix in for i in 0..<3 { mix.matrix.swapAt(first * 3 + i, second * 3 + i) } } }
                    }
                }
            }
        }
    }

    private func activate(monochrome: Bool) {
        guard sigma, let next = RawLayerMix.starting(model.settings, asShot: asShot, monochrome: monochrome) else { return }
        model.changeSettings { next.activate(in: &$0) }
    }

    private func editMix(_ update: (inout RawLayerMix) -> Void) {
        guard sigma, var mix else { return }
        update(&mix)
        model.changeSettings { mix.apply(to: &$0) }
    }

    private func slider(_ title: String, value: Double, range: ClosedRange<Double>, step: Double, format: String,
                        onEditing: ((Bool) -> Void)? = nil, set: @escaping (Double) -> Void) -> some View {
        let display = String(format: format, value)
        return VStack(spacing: 4) {
            LabeledContent(title, value: display).monospacedDigit()
            Slider(value: Binding(get: { value }, set: set), in: range, step: step) { editing in
                onEditing?(editing)
                model.groupSliderEdits(editing)
            }.accessibilityLabel(title).accessibilityValue(display)
        }
    }
}
