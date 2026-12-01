import Foundation
import X3FuseEngine
import os

struct PreviewResult {
    let frame: PixelFrame
    let prepareMilliseconds: Double
    let renderMilliseconds: Double
    let asShotTemperature: Double
    let sourceRevision: String
    let renderVersion: Int
    let recipe: EditSettings
}

struct ExportResult {
    let url: URL
    let milliseconds: Double
    let availableMemoryBefore: UInt64
    var warnings: [String] = []
}

private struct EngineFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case jpeg, tiff, dng
    var id: Self { self }
    var title: String { switch self { case .jpeg: return "JPEG"; case .tiff: return "Rendered TIFF"; case .dng: return "Original DNG" } }
    var fileExtension: String { switch self { case .jpeg: return "jpg"; case .tiff: return "tif"; case .dng: return "dng" } }
}

struct CameraProfile: Decodable, Identifiable {
    let id: String
    let name: String
}

struct FilmStock: Decodable, Identifiable {
    let index: Int
    let key: String
    let name: String
    let monochrome: Bool?
    var id: Int { index }
}

struct FilmCatalog: Decodable {
    let films: [FilmStock]
    var papers: [FilmStock] = []
    let defaultFilm: [String: JSONValue]
}

struct ImageInfo {
    let width: Int
    let height: Int
    let sourceRevision: String
    let renderVersion: Int
    let defaultRecipe: EditSettings
    let asShotTemperature: Double
    let catalog: FilmCatalog
    let prepareMilliseconds: Double
    var asShotTint: Double = 0
    var sfdRequiredBytes: UInt64? = nil
    var asShotGains: [Double]? = nil
    var cameraProfiles: [CameraProfile] = []
    var decoderIdentity: String? = nil
    var isProxy = false
    var canExportFullResolution = true
}

protocol ImageEngine: Sendable {
    func prepare(asset: ImportedAsset) async throws -> ImageInfo
    func normalize(_ settings: EditSettings) async throws -> EditSettings
    func applyLook(_ id: String, to settings: EditSettings) async throws -> EditSettings
    func pickWhiteBalance(asset: ImportedAsset, settings: EditSettings, sourceRevision: String, x: Float, y: Float) async throws -> EditSettings
    func validateDocument(asset: ImportedAsset, json: String, previous: RecipeDocument?) async throws -> RecipeDocument
    func exportSidecar(asset: ImportedAsset, document: RecipeDocument) async throws -> URL
    func render(asset: ImportedAsset, settings: EditSettings) async throws -> PreviewResult
    func exportPreview(asset: ImportedAsset, settings: EditSettings, source: ImageInfo) async throws -> ExportResult
    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat) async throws -> ExportResult
    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat, options: RenderExportOptions) async throws -> ExportResult
    func cancel()
    func setActive(_ active: Bool)
    func releaseSession()
    func releaseSessionAndWait() async
}

extension ImageEngine {
    func pickWhiteBalance(asset: ImportedAsset, settings: EditSettings, sourceRevision: String, x: Float, y: Float) async throws -> EditSettings {
        throw EngineFailure(message: "White balance sampling is unavailable for this engine.")
    }

    func exportPreview(asset: ImportedAsset, settings: EditSettings, source: ImageInfo) async throws -> ExportResult {
        throw EngineFailure(message: "Preview export is unavailable for this engine.")
    }

    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat, options: RenderExportOptions) async throws -> ExportResult {
        guard format == .dng || options == RenderExportOptions() else {
            throw EngineFailure(message: "This image engine does not support configurable rendered exports.")
        }
        return try await export(asset: asset, settings: settings, format: format)
    }

    func releaseSessionAndWait() async { releaseSession() }
}

final class EngineWorker: ImageEngine, @unchecked Sendable {
    static var rawDecodeMemoryBudget: UInt64 {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.physicalMemory
        #else
        return UInt64(os_proc_available_memory())
        #endif
    }

    private let queue = DispatchQueue(label: "com.sagwa.X3Fuse.native.engine", qos: .userInitiated)
    private let lock = NSLock()
    private var activeToken: OpaquePointer?
    private var epoch: UInt64 = 0
    private var enabled = true
    private var session: OpaquePointer?
    private var sessionMode: AppleRAW.DecodeMode?
    private var sessionWhiteBalance: AppleRAW.WhiteBalance?
    private var sourceID: UUID?
    private var info: [String: Any] = [:]

    func cancel() {
        lock.lock()
        epoch &+= 1
        if let activeToken { x3f_cancel_set(activeToken) }
        lock.unlock()
    }

    func setActive(_ active: Bool) {
        lock.lock()
        guard enabled != active else { lock.unlock(); return }
        enabled = active
        epoch &+= 1
        if !active, let activeToken { x3f_cancel_set(activeToken) }
        lock.unlock()
    }

    func releaseSession() {
        cancel()
        queue.async { self.clearSession() }
    }

    func releaseSessionAndWait() async {
        cancel()
        await withCheckedContinuation { done in
            queue.async { self.clearSession(); done.resume() }
        }
    }

    func prepare(asset: ImportedAsset) async throws -> ImageInfo {
        try await perform { token in
            let start = ContinuousClock.now
            try self.open(asset, token: token)
            let elapsed = start.millisecondsToNow
            let defaults = try JSONSerialization.data(withJSONObject: self.info["defaultRecipe"] as? [String: Any] ?? [:])
            let recipe = try self.normalizeNow(EditSettings(canonicalJSON: String(decoding: defaults, as: UTF8.self)))
            let catalogJSON = try self.stringResult { x3f_film_catalog($0, $1) }
            let profiles = try JSONSerialization.data(withJSONObject: self.info["cameraProfiles"] as? [[String: Any]] ?? [])
            return ImageInfo(width: self.info["width"] as? Int ?? 1, height: self.info["height"] as? Int ?? 1,
                             sourceRevision: self.info["sourceRevision"] as? String ?? "",
                             renderVersion: self.info["renderVersion"] as? Int ?? 0,
                             defaultRecipe: recipe, asShotTemperature: self.info["asShotTemperature"] as? Double ?? 6500,
                             catalog: try JSONDecoder().decode(FilmCatalog.self, from: Data(catalogJSON.utf8)),
                             prepareMilliseconds: elapsed, asShotTint: self.info["asShotTint"] as? Double ?? 0,
                             sfdRequiredBytes: self.info["sfdRequiredBytes"] as? UInt64,
                             asShotGains: self.info["asShotGains"] as? [Double],
                             cameraProfiles: try JSONDecoder().decode([CameraProfile].self, from: profiles),
                             decoderIdentity: self.info["decoderIdentity"] as? String,
                             isProxy: self.info["isProxy"] as? Bool ?? false,
                             canExportFullResolution: self.info["canExportFullResolution"] as? Bool ?? true)
        }
    }

    func normalize(_ settings: EditSettings) async throws -> EditSettings {
        try await serial { try self.normalizeNow(settings) }
    }

    func applyLook(_ id: String, to settings: EditSettings) async throws -> EditSettings {
        try await serial {
            let recipe = try self.normalizeNow(settings).json
            let json = try self.stringResult { output, error in
                recipe.withCString { recipe in
                    id.withCString { x3f_recipe_apply_look(recipe, $0, output, error) }
                }
            }
            return try EditSettings(canonicalJSON: json)
        }
    }

    func pickWhiteBalance(asset: ImportedAsset, settings: EditSettings, sourceRevision: String, x: Float, y: Float) async throws -> EditSettings {
        try await perform { token in
            guard asset.isSigmaRAW, self.sourceID == asset.id, self.info["sourceRevision"] as? String == sourceRevision,
                  let session = self.session else { throw EngineFailure(message: "The RAW preview changed. Reopen the neutral picker.") }
            let recipe = try self.normalizeNow(settings).json
            let result = try self.stringResult { output, error in
                recipe.withCString { x3f_session_pick_wb(session, $0, x, y, token, output, error) }
            }
            return try EditSettings(canonicalJSON: result)
        }
    }

    private func normalizeNow(_ settings: EditSettings) throws -> EditSettings {
        let patch = try settings.patchJSON
        let json = try stringResult { output, error in
            settings.canonicalJSON.withCString { recipe in
                patch.withCString { x3f_recipe_patch(recipe, $0, output, error) }
            }
        }
        return try EditSettings(canonicalJSON: json)
    }

    func validateDocument(asset: ImportedAsset, json: String, previous: RecipeDocument?) async throws -> RecipeDocument {
        try await perform(allowInactiveValidation: true) { token in
            guard (self.sourceID == asset.id && self.session != nil) || self.lock.withLock({ self.enabled }) else { throw CancellationError() }
            try self.open(asset, token: token, reuseAnyMode: true)
            var recipeJSON: UnsafeMutablePointer<CChar>?
            defer { x3f_string_free(recipeJSON) }
            let validated = try self.stringResult { output, error in
                json.withCString { x3f_document_validate(self.session, $0, output, &recipeJSON, nil, error) }
            }
            if var previous {
                previous.recipe = try self.normalizeNow(previous.recipe)
                let previousJSON = try previous.json
                try self.checked { error in
                    previousJSON.withCString { old in validated.withCString { x3f_document_check_previous(old, $0, error) } }
                }
            }
            guard let recipeJSON else { throw EngineFailure(message: "The engine returned no canonical recipe.") }
            return try self.readDocument(validated, recipeJSON: String(cString: recipeJSON))
        }
    }

    private func readDocument(_ json: String, recipeJSON: String) throws -> RecipeDocument {
        struct WireDocument: Decodable {
            let version: Int
            let sourceRevision: String
            let revision: UInt64
            let updatedMs: UInt64
            let decoderIdentity: String?
        }
        let value = try JSONDecoder().decode(WireDocument.self, from: Data(json.utf8))
        let recipe = try EditSettings(canonicalJSON: recipeJSON)
        return RecipeDocument(version: value.version, sourceRevision: value.sourceRevision,
                              revision: value.revision, updatedMs: value.updatedMs, recipe: recipe,
                              decoderIdentity: value.decoderIdentity)
    }

    func exportSidecar(asset: ImportedAsset, document: RecipeDocument) async throws -> URL {
        guard asset.isSigmaRAW else { throw EngineFailure(message: "Only Sigma RAW recipes can be exchanged with desktop decoders.") }
        return try await perform { token in
            try self.open(asset, token: token)
            var normalized = document
            normalized.recipe = try self.normalizeNow(document.recipe)
            let recipe = try normalized.recipe.json
            let previous = try normalized.json
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Exports", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let output = directory.appendingPathComponent(asset.name + ".x3fuse.json")
            _ = try self.stringResult { result, error in
                output.path.withCString { path in recipe.withCString { recipe in previous.withCString {
                    x3f_sidecar_write(self.session, path, recipe, normalized.revision, $0, result, error)
                } } }
            }
            return output
        }
    }

    func render(asset: ImportedAsset, settings: EditSettings) async throws -> PreviewResult {
        try await perform { token in try self.renderNow(asset: asset, settings: settings, token: token) }
    }

    private func renderNow(asset: ImportedAsset, settings: EditSettings, token: OpaquePointer) throws -> PreviewResult {
        let prepareStart = ContinuousClock.now
        let normalized = try self.normalizeNow(settings)
        try self.open(asset, token: token, settings: normalized)
        let prepareMS = prepareStart.millisecondsToNow
        guard let session = self.session else { throw EngineFailure(message: "The image session is unavailable.") }
        let recipe = try normalized.json
        var frame = X3fFrame()
        defer { x3f_frame_free(&frame) }
        let interval = AppMetrics.signposter.beginInterval("Render")
        defer { AppMetrics.signposter.endInterval("Render", interval) }
        let start = ContinuousClock.now
        try self.checked { error in
            recipe.withCString { x3f_session_render(session, $0, 1536, token, &frame, error) }
        }
        let renderMS = start.millisecondsToNow
        let width = Int(frame.width), height = Int(frame.height), stride = Int(frame.stride)
        guard width > 0, height > 0, width <= 1536, height <= 1536,
              stride == width * 4, frame.len == stride * height, let pixels = frame.bytes else {
            throw EngineFailure(message: "The engine returned an invalid image buffer.")
        }
        let copied = PixelFrame(width: width, height: height, bytesPerRow: stride,
                                pixels: Data(bytes: pixels, count: frame.len))
        return PreviewResult(frame: copied, prepareMilliseconds: prepareMS, renderMilliseconds: renderMS,
                             asShotTemperature: self.info["asShotTemperature"] as? Double ?? 6500,
                             sourceRevision: self.info["sourceRevision"] as? String ?? "",
                             renderVersion: self.info["renderVersion"] as? Int ?? 0, recipe: normalized)
    }

    func exportPreview(asset: ImportedAsset, settings: EditSettings, source: ImageInfo) async throws -> ExportResult {
        try await perform { token in
            let start = ContinuousClock.now
            guard !asset.isSigmaRAW, source.isProxy, !source.canExportFullResolution, let identity = source.decoderIdentity else {
                throw EngineFailure(message: "Preview export requires a reduced preview of a large image.")
            }
            let available = Self.rawDecodeMemoryBudget
            let preview = try self.renderNow(asset: asset, settings: settings, token: token)
            guard self.info["sourceRevision"] as? String == source.sourceRevision,
                  self.info["decoderIdentity"] as? String == identity,
                  self.info["isProxy"] as? Bool == true, self.info["canExportFullResolution"] as? Bool == false,
                  self.info["width"] as? Int == source.width, self.info["height"] as? Int == source.height else {
                throw EngineFailure(message: "The source or decoder changed. Reopen the image before saving its preview.")
            }
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Exports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let stem = URL(fileURLWithPath: asset.name).deletingPathExtension().lastPathComponent
            let output = directory.appendingPathComponent("\(stem)-preview-\(preview.frame.width)x\(preview.frame.height)-\(UUID().uuidString).jpg")
            try ImageSourcePreview.writeJPEG(preview.frame, to: output) {
                let revision = try AppleRAW.sourceHash(asset.sourceURL(in: AssetStore.application.root)) {
                    if x3f_cancel_is_set(token) { throw CancellationError() }
                }
                guard revision == source.sourceRevision else { throw EngineFailure(message: "The source changed during preview export.") }
                if x3f_cancel_is_set(token) { throw CancellationError() }
            }
            return ExportResult(url: output, milliseconds: start.millisecondsToNow, availableMemoryBefore: available)
        }
    }

    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat) async throws -> ExportResult {
        try await export(asset: asset, settings: settings, format: format, options: RenderExportOptions())
    }

    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat, options: RenderExportOptions) async throws -> ExportResult {
        guard asset.isSigmaRAW || format != .dng else { throw EngineFailure(message: "DNG conversion requires a Sigma RAW source.") }
        return try await perform { token in
            let normalized = try self.normalizeNow(settings)
            if asset.isSigmaRAW || self.sourceID != asset.id {
                try self.open(asset, token: token, reuseAnyMode: true)
            }
            let previewInfo = self.info
            if !asset.isSigmaRAW {
                try AppleRAW.validateFullExport(width: self.info["width"] as? Int ?? 0,
                                                height: self.info["height"] as? Int ?? 0)
            }
            defer { if !asset.isSigmaRAW { self.dropPixels() } }
            if !asset.isSigmaRAW {
                try self.open(asset, token: token, mode: .full, settings: normalized)
                try Self.validateExportSource(preview: previewInfo, full: self.info)
            }
            guard let session = self.session else { throw EngineFailure(message: "The image session is unavailable.") }
            let recipe = try normalized.json
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Exports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let stem = URL(fileURLWithPath: asset.name).deletingPathExtension().lastPathComponent
            let output = directory.appendingPathComponent("\(stem)-\(UUID().uuidString).\(format.fileExtension)")
            let available = UInt64(os_proc_available_memory())
            let pixels = UInt64(self.info["width"] as? Int ?? 0) * UInt64(self.info["height"] as? Int ?? 0)
            let estimatedExtra = pixels * 24 + 64 * 1024 * 1024
            guard available == 0 || available >= estimatedExtra else {
                throw EngineFailure(message: "Not enough available memory for a full-resolution export. Close other apps and try again.")
            }
            let interval = AppMetrics.signposter.beginInterval("Export")
            defer { AppMetrics.signposter.endInterval("Export", interval) }
            let start = ContinuousClock.now
            var warnings: [String] = []
            switch format {
            case .jpeg, .tiff:
                let json = try options.engineJSON(format: format)
                try self.checked { error in
                    recipe.withCString { recipe in output.path.withCString { path in json.withCString {
                        x3f_session_export_rendered(session, recipe, path, $0, false, token, error)
                    } } }
                }
            case .dng:
                guard let opcodes = Bundle.main.url(forResource: "opcodes", withExtension: nil) else {
                    throw EngineFailure(message: "The bundled DNG lens corrections are missing.")
                }
                var messages: UnsafeMutablePointer<CChar>?
                defer { x3f_string_free(messages) }
                try self.checked { error in
                    output.path.withCString { path in opcodes.path.withCString {
                        x3f_session_export_dng(session, path, $0, false, false, token, &messages, error)
                    } }
                }
                if let messages { warnings = (try? JSONDecoder().decode([String].self, from: Data(String(cString: messages).utf8))) ?? [] }
            }
            return ExportResult(url: output, milliseconds: start.millisecondsToNow, availableMemoryBefore: available, warnings: warnings)
        }
    }

    static func validateExportSource(preview: [String: Any], full: [String: Any]) throws {
        guard sameSource(preview, full), full["isProxy"] as? Bool == false else {
            throw EngineFailure(message: "The source or decoder changed since the preview. Reload the image before export.")
        }
    }

    private static func sameSource(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        guard let revision = a["sourceRevision"] as? String, let identity = a["decoderIdentity"] as? String,
              let width = a["width"] as? Int, let height = a["height"] as? Int else { return false }
        return b["sourceRevision"] as? String == revision && b["decoderIdentity"] as? String == identity
            && b["width"] as? Int == width && b["height"] as? Int == height
    }

    static func canReuseSession(current: AppleRAW.DecodeMode?, requested: AppleRAW.DecodeMode,
                                reuseAnyMode: Bool) -> Bool {
        current != nil && (reuseAnyMode || current == requested)
    }

    private func open(_ asset: ImportedAsset, token: OpaquePointer,
                      mode: AppleRAW.DecodeMode = .preview, reuseAnyMode: Bool = false, settings: EditSettings? = nil) throws {
        guard asset.hasSafeNames else { throw EngineFailure(message: "The asset manifest has an invalid filename.") }
        let requested = settings.flatMap { recipe in
            recipe.temperature.map { AppleRAW.WhiteBalance(temperature: Float($0), tint: Float(recipe.tint)) }
        }
        if session != nil, sourceID == asset.id {
            if asset.isSigmaRAW { return }
            let asShot = AppleRAW.WhiteBalance(temperature: (info["asShotTemperature"] as? NSNumber)?.floatValue ?? 6500,
                                               tint: (info["asShotTint"] as? NSNumber)?.floatValue ?? 0)
            if Self.canReuseSession(current: sessionMode, requested: mode, reuseAnyMode: reuseAnyMode),
               settings == nil || (requested ?? asShot) == (sessionWhiteBalance ?? asShot) { return }
        }
        if x3f_cancel_is_set(token) { throw CancellationError() }
        // Keep the last verified source identity even if the replacement decode fails or is cancelled.
        dropPixels()
        let interval = AppMetrics.signposter.beginInterval("Prepare")
        defer { AppMetrics.signposter.endInterval("Prepare", interval) }
        var opened: OpaquePointer?
        var canExportFullResolution = true
        do {
            let source = asset.sourceURL(in: AssetStore.application.root)
            if !asset.isSigmaRAW {
                try autoreleasepool {
                    let decoded = try ImageSourceDecoder.decode(url: source, availableMemory: Self.rawDecodeMemoryBudget,
                                                                mode: mode, whiteBalance: requested) {
                        if x3f_cancel_is_set(token) { throw CancellationError() }
                    }
                    canExportFullResolution = decoded.canExportFullResolution
                    let metadata = String(decoding: try JSONEncoder().encode(decoded.metadata), as: UTF8.self)
                    try checked { error in
                        source.path.withCString { path in
                            metadata.withCString { metadata in
                                decoded.rgba.withUnsafeBufferPointer { rgba in
                                    x3f_session_open_apple_raw(path, rgba.baseAddress, rgba.count, metadata, token, &opened, error)
                                }
                            }
                        }
                    }
                }
            } else {
                try checked { error in
                    source.path.withCString { x3f_session_open($0, token, &opened, error) }
                }
            }
            guard let opened else { throw EngineFailure(message: "The engine did not open the image.") }
            var json: UnsafeMutablePointer<CChar>?
            defer { x3f_string_free(json) }
            try checked { x3f_session_info(opened, &json, $0) }
            guard let json,
                  let metadata = try JSONSerialization.jsonObject(with: Data(String(cString: json).utf8)) as? [String: Any],
                  metadata["defaultRecipe"] is [String: Any] else {
                throw EngineFailure(message: "The engine returned invalid image metadata.")
            }
            if !asset.isSigmaRAW, sourceID == asset.id, !Self.sameSource(info, metadata) {
                throw EngineFailure(message: "The source or decoder changed. Reopen the image before editing.")
            }
            if x3f_cancel_is_set(token) { throw CancellationError() }
            session = opened
            sessionWhiteBalance = requested
            sourceID = asset.id
            sessionMode = asset.isSigmaRAW ? nil : mode
            info = metadata
            info["canExportFullResolution"] = canExportFullResolution
        } catch {
            x3f_session_free(opened)
            throw error
        }
    }

    private func dropPixels() {
        x3f_session_free(session)
        session = nil
        sessionMode = nil
        sessionWhiteBalance = nil
    }

    private func clearSession() {
        dropPixels()
        sourceID = nil
        info = [:]
    }

    private func checked(_ call: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> X3fStatus) throws {
        var message: UnsafeMutablePointer<CChar>?
        let status = call(&message)
        defer { x3f_string_free(message) }
        if status == X3F_ERR_CANCELLED { throw CancellationError() }
        guard status == X3F_OK else {
            throw EngineFailure(message: message.map { String(cString: $0) } ?? "The image engine could not complete this operation.")
        }
    }

    private func stringResult(_ call: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> X3fStatus) throws -> String {
        var output: UnsafeMutablePointer<CChar>?
        defer { x3f_string_free(output) }
        try checked { call(&output, $0) }
        guard let output else { throw EngineFailure(message: "The engine returned no JSON.") }
        return String(cString: output)
    }

    private func serial<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func perform<T>(allowInactiveValidation: Bool = false, _ work: @escaping (OpaquePointer) throws -> T) async throws -> T {
        let scheduledEpoch = lock.withLock { epoch }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let token = x3f_cancel_new() else {
                    continuation.resume(throwing: EngineFailure(message: "Could not allocate a cancellation token."))
                    return
                }
                self.lock.lock()
                let allowed = (self.enabled || allowInactiveValidation) && self.epoch == scheduledEpoch
                if allowed { self.activeToken = token }
                self.lock.unlock()
                defer {
                    self.lock.withLock { self.activeToken = nil }
                    x3f_cancel_free(token)
                }
                guard allowed else { continuation.resume(throwing: CancellationError()); return }
                do { continuation.resume(returning: try work(token)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}

extension ContinuousClock.Instant {
    var millisecondsToNow: Double {
        let parts = duration(to: .now).components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }
}
