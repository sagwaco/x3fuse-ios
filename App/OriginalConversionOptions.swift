import SwiftUI

/// These are original-converter settings, never an edit recipe.
struct OriginalConversionOptions: Codable, Equatable, Sendable {
    enum Profile: String, Codable, CaseIterable, Sendable {
        case srgb, adobeRgb, proPhotoRgb, none
        var title: String {
            switch self { case .srgb: "sRGB"; case .adobeRgb: "Adobe RGB"; case .proPhotoRgb: "ProPhoto RGB"; case .none: "None (camera space)" }
        }
    }
    enum Mode: String, Codable, CaseIterable, Sendable {
        case none = "None", asShot = "as-shot", standard = "Standard", vivid = "Vivid", neutral = "Neutral"
        case portrait = "Portrait", landscape = "Landscape", classicBlue = "FOV Classic Blue", sunsetRed = "Sunset Red"
        case forestGreen = "Forest Green", classicYellow = "FOV Classic Yellow", cinema = "Cinema", tealOrange = "Teal and Orange"
        var title: String { self == .asShot ? "As shot" : rawValue }
    }
    struct Noise: Codable, Equatable, Sendable {
        enum Algorithm: String, Codable, CaseIterable, Sendable { case nlm, bm3d }
        struct Windows: Codable, Equatable, Sendable {
            var lumaPatch = 3, chromaPatch = 3, lumaSearch = 11, chromaSearch = 11
            var valid: Bool {
                [lumaPatch, chromaPatch].allSatisfy { (1...9).contains($0) && !$0.isMultiple(of: 2) } &&
                [lumaSearch, chromaSearch].allSatisfy { (1...31).contains($0) && !$0.isMultiple(of: 2) }
            }
        }
        var algorithm: Algorithm = .nlm
        var luminance = false, chroma = true, strength = 1.0
        var nlm = Windows()
    }

    var compress = false, highlightRecovery = false
    var profile: Profile = .srgb
    var cineon = false
    var mode: Mode = .none
    var denoiseIntensity = 10
    var noise = Noise()

    func isValid(for format: OriginalConversion.Format) -> Bool {
        format == .embeddedJPEG || ((0...10).contains(denoiseIntensity) && (0.1...3).contains(noise.strength) && noise.nlm.valid)
    }

    // A saved TIFF preference must not leak a mode or Cineon curve into a DNG or JPEG.
    func engineJSON(for format: OriginalConversion.Format) throws -> String {
        guard isValid(for: format) else { throw CocoaError(.coderInvalidValue) }
        guard format != .embeddedJPEG else { return "{}" }
        struct Wire: Encodable {
            let compress: Bool, denoiseIntensity: Int, denoiseOptions: Noise
            var highlightRecovery: Bool?, colorProfile: Profile?, cineon: Bool?, colorMode: String?
        }
        var wire = Wire(compress: compress, denoiseIntensity: denoiseIntensity, denoiseOptions: noise)
        if format == .dng { wire.highlightRecovery = highlightRecovery }
        else {
            wire.colorProfile = profile
            wire.cineon = profile != .none && cineon
            if profile != .none && !cineon && mode != .none { wire.colorMode = mode.rawValue }
        }
        return String(decoding: try JSONEncoder().encode(wire), as: UTF8.self)
    }

    private static let key = "originalExportOptions.v2"
    static func load(from defaults: UserDefaults = .standard) -> Self {
        if let data = defaults.data(forKey: key), let value = try? JSONDecoder().decode(Self.self, from: data),
           value.isValid(for: .tiff) { return value }
        return Self(compress: defaults.bool(forKey: "originalExport.v1.compress"),
                    highlightRecovery: defaults.bool(forKey: "originalExport.v1.highlightRecovery"))
    }
    func save(to defaults: UserDefaults = .standard) {
        guard isValid(for: .tiff), let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

struct OriginalConversionOptionsView: View {
    let format: OriginalConversion.Format
    @Binding var options: OriginalConversionOptions

    var body: some View {
        if format != .embeddedJPEG {
            Toggle("Lossless compression", isOn: $options.compress)
            if format == .dng {
                Toggle("Highlight recovery", isOn: $options.highlightRecovery)
            } else {
                Picker("TIFF color profile", selection: $options.profile) {
                    ForEach(OriginalConversionOptions.Profile.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if options.profile != .none {
                    Toggle("Cineon log for grading", isOn: $options.cineon)
                    if !options.cineon {
                        Picker("Camera color mode", selection: $options.mode) {
                            ForEach(OriginalConversionOptions.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        if options.mode != .none {
                            Text("If the camera lacks this mode, conversion uses Standard or no mode and reports a warning.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Stepper("Sensor denoise: \(options.denoiseIntensity)/10", value: $options.denoiseIntensity, in: 0...10)
            if options.denoiseIntensity > 0 {
                DisclosureGroup("Denoise settings") {
                    Picker("Algorithm", selection: $options.noise.algorithm) {
                        ForEach(OriginalConversionOptions.Noise.Algorithm.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
                    }
                    Toggle("Luminance", isOn: $options.noise.luminance)
                    Toggle("Chroma", isOn: $options.noise.chroma)
                    Stepper("Strength: \(options.noise.strength, specifier: "%.1f")×", value: $options.noise.strength, in: 0.1...3, step: 0.1)
                    if options.noise.algorithm == .nlm {
                        if options.noise.luminance {
                            window("Luminance patch", $options.noise.nlm.lumaPatch, 9)
                            window("Luminance search", $options.noise.nlm.lumaSearch, 31)
                        }
                        if options.noise.chroma {
                            window("Chroma patch", $options.noise.nlm.chromaPatch, 9)
                            window("Chroma search", $options.noise.nlm.chromaSearch, 31)
                        }
                    }
                }
            }
        }
    }

    private func window(_ name: String, _ value: Binding<Int>, _ maximum: Int) -> some View {
        Stepper("\(name): \(value.wrappedValue) px", value: value, in: 1...maximum, step: 2)
    }
}
