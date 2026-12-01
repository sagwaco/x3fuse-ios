import SwiftUI

struct RenderExportOptions: Codable, Equatable, Sendable {
    enum Profile: String, Codable, CaseIterable, Sendable {
        case srgb, adobeRgb, proPhotoRgb
        var title: String {
            switch self { case .srgb: "sRGB"; case .adobeRgb: "Adobe RGB"; case .proPhotoRgb: "ProPhoto RGB" }
        }
    }

    enum Method: String, Codable, CaseIterable, Sendable {
        case nearest, bilinear, area, bicubic, lanczos3
        var title: String { self == .lanczos3 ? "Lanczos 3" : rawValue.capitalized }
    }

    var profile: Profile = .srgb
    var jpegQuality = 95
    var compress = true
    var fit = false
    var maxWidth = "2048"
    var maxHeight = "2048"
    var method: Method = .lanczos3

    private static let key = "renderExportOptions.v1"
    private static func dimension(_ text: String) -> Int? {
        guard let value = Int(text), (1...65535).contains(value) else { return nil }
        return value
    }

    var isValid: Bool {
        (1...100).contains(jpegQuality) && (!fit || (Self.dimension(maxWidth) != nil && Self.dimension(maxHeight) != nil))
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key), let value = try? JSONDecoder().decode(Self.self, from: data),
              value.isValid else { return Self() }
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        guard isValid, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }

    func engineJSON(format: ExportFormat) throws -> String {
        guard format == .jpeg || format == .tiff, isValid else {
            throw NSError(domain: "RenderedExport", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid rendered export format, quality, or dimensions."])
        }
        var value: [String: Any] = ["format": format.rawValue, "jpegQuality": jpegQuality, "compress": compress,
                                    "colorProfile": profile.rawValue]
        if fit, let width = Self.dimension(maxWidth), let height = Self.dimension(maxHeight) {
            value["resize"] = ["maxWidth": width, "maxHeight": height, "method": method.rawValue] as [String: Any]
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }
}

/// Inline form rows for a single or batch rendered export. The caller owns the draft.
struct RenderExportOptionsView: View {
    let format: ExportFormat
    @Binding var options: RenderExportOptions

    var body: some View {
        if format != .dng {
            Picker("Color profile", selection: $options.profile) {
                ForEach(RenderExportOptions.Profile.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if format == .jpeg {
                Stepper("JPEG quality: \(options.jpegQuality)", value: $options.jpegQuality, in: 1...100)
            } else {
                Toggle("Lossless TIFF compression", isOn: $options.compress)
            }
            Toggle("Resize to fit", isOn: $options.fit)
            if options.fit {
                dimensionField("Maximum width (px)", $options.maxWidth)
                dimensionField("Maximum height (px)", $options.maxHeight)
                Picker("Resampling", selection: $options.method) {
                    ForEach(RenderExportOptions.Method.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text(options.isValid ? "Keeps aspect ratio and never enlarges the image." : "Enter width and height from 1 to 65,535 pixels.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func dimensionField(_ label: String, _ text: Binding<String>) -> some View {
        LabeledContent(label) {
            TextField(label, text: text).multilineTextAlignment(.trailing).keyboardType(.numberPad)
        }
    }
}
