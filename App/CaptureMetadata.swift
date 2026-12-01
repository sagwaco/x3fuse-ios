import Foundation
import ImageIO
import SwiftUI

enum CaptureField: String, CaseIterable {
    case camera = "Camera", lens = "Lens", iso = "ISO", aperture = "Aperture"
    case shutter = "Shutter speed", focal = "Focal length", date = "Captured"
}

actor CaptureMetadataReader {
    static let shared = CaptureMetadataReader()

    func read(_ asset: ImportedAsset, root: URL) async -> [CaptureField: String] {
        guard asset.hasSafeNames, !Task.isCancelled else { return [:] }
        let url = asset.sourceURL(in: root)
        var fields = properties(at: url)
        guard asset.isSigmaRAW, fields.count < CaptureField.allCases.count, !Task.isCancelled else { return fields }
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: scratch) }
            let jpeg = scratch.appendingPathComponent("camera.jpg")
            try await OriginalConversion.convert(source: url, destination: jpeg, format: .embeddedJPEG)
            try Task.checkCancellation()
            fields.merge(properties(at: jpeg)) { original, _ in original }
        } catch { /* Some Sigma originals have no tagged embedded JPEG. */ }
        return fields
    }

    private func properties(at url: URL) -> [CaptureField: String] {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options) as? [String: Any] else { return [:] }
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let aux = properties[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] ?? [:]
        let dng = properties[kCGImagePropertyDNGDictionary as String] as? [String: Any] ?? [:]
        func text(_ value: Any?) -> String? {
            guard let raw = value as? String, raw.utf8.count <= 256 else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty || value.rangeOfCharacter(from: .controlCharacters) != nil ? nil : value
        }
        func number(_ value: Any?) -> Double? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        func positive(_ n: Double?) -> Double? { n.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } }
        func digits(_ n: Double) -> String { String(format: "%.5g", locale: Locale(identifier: "en_US_POSIX"), n) }
        var fields: [CaptureField: String] = [:]
        let make = text(tiff[kCGImagePropertyTIFFMake as String])
        let model = text(tiff[kCGImagePropertyTIFFModel as String]) ?? text(dng[kCGImagePropertyDNGUniqueCameraModel as String])
        if let make, let model, !model.lowercased().hasPrefix(make.lowercased()) { fields[.camera] = "\(make) \(model)" }
        else { fields[.camera] = model ?? make }
        fields[.lens] = text(exif[kCGImagePropertyExifLensModel as String]) ?? text(aux[kCGImagePropertyExifAuxLensModel as String])
        let iso = positive(number(exif[kCGImagePropertyExifISOSpeed as String]))
            ?? positive(number((exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first)).flatMap { $0 == 65535 ? nil : $0 }
        if let iso, iso.rounded() == iso, iso <= Double(UInt32.max) { fields[.iso] = String(UInt32(iso)) }
        let aperture = positive(number(exif[kCGImagePropertyExifFNumber as String]))
            ?? positive(number(exif[kCGImagePropertyExifApertureValue as String]).map { pow(2, $0 / 2) })
        if let aperture { fields[.aperture] = "f/" + digits(aperture) }
        let shutter = positive(number(exif[kCGImagePropertyExifExposureTime as String]))
            ?? positive(number(exif[kCGImagePropertyExifShutterSpeedValue as String]).map { pow(2, -$0) })
        if let shutter {
            let reciprocal = (1 / shutter).rounded()
            fields[.shutter] = shutter < 1 && reciprocal <= 1_000_000 && abs(shutter * reciprocal - 1) < 0.0001
                ? "1/\(Int(reciprocal)) s" : digits(shutter) + " s"
        }
        if let focal = positive(number(exif[kCGImagePropertyExifFocalLength as String])) { fields[.focal] = digits(focal) + " mm" }
        // Preserve the camera's wall-clock time; never substitute file modification/import time or invent a zone.
        if let raw = text(exif[kCGImagePropertyExifDateTimeOriginal as String]) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            if let date = formatter.date(from: raw), formatter.string(from: date) == raw {
                formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
                fields[.date] = formatter.string(from: date)
            }
        }
        return fields
    }
}

struct CaptureMetadataSection: View {
    let asset: ImportedAsset
    let root: URL
    @State private var loaded: (id: UUID, fields: [CaptureField: String])?

    var body: some View {
        if let loaded, loaded.id == asset.id {
            if !loaded.fields.isEmpty {
                Section {
                    ForEach(CaptureField.allCases, id: \.self) { field in
                        if let value = loaded.fields[field] { LabeledContent(field.rawValue, value: value) }
                    }
                } header: { Text("Capture") } footer: {
                    if asset.sourceName.hasSuffix(".x3i") { Text("Embedded capture details describe the middle exposure, not a merged image.") }
                }
            }
        } else {
            ProgressView("Reading capture details…").task(id: asset.id) {
                let fields = await CaptureMetadataReader.shared.read(asset, root: root)
                if !Task.isCancelled { loaded = (asset.id, fields) }
            }
        }
    }
}
