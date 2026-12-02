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

private final class EngineJob: @unchecked Sendable {
    let token: OpaquePointer
    init() throws {
        guard let token = x3f_cancel_new() else { throw EngineFailure(message: "Could not allocate a cancellation token.") }
        self.token = token
    }
    func cancel() { x3f_cancel_set(token) }
    deinit { x3f_cancel_free(token) }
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
    func prepareForExport(asset: ImportedAsset) async throws -> ImageInfo
    func validateForExport(asset: ImportedAsset, json: String) async throws -> RecipeDocument
    func normalize(_ settings: EditSettings) async throws -> EditSettings
    func applyLook(_ id: String, to settings: EditSettings) async throws -> EditSettings
    func pickWhiteBalance(asset: ImportedAsset, settings: EditSettings, sourceRevision: String, x: Float, y: Float) async throws -> EditSettings
    func validateDocument(asset: ImportedAsset, json: String, previous: RecipeDocument?) async throws -> RecipeDocument
    func exportSidecar(asset: ImportedAsset, document: RecipeDocument) async throws -> URL
    func render(asset: ImportedAsset, settings: EditSettings) async throws -> PreviewResult
    func renderDetail(asset: ImportedAsset, settings: EditSettings, source: ImageInfo, region: CGRect, maxEdge: Int) async throws -> PixelDetail
    func releaseDetail(for assetID: UUID)
    func exportPreview(asset: ImportedAsset, settings: EditSettings, source: ImageInfo) async throws -> ExportResult
    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat) async throws -> ExportResult
    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat, options: RenderExportOptions) async throws -> ExportResult
    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat, options: RenderExportOptions, job: ExportJobContext) async throws -> ExportResult
    func cancel()
    func setActive(_ active: Bool)
    func releaseSession()
    func releaseSessionAndWait() async
}

extension ImageEngine {
    func prepareForExport(asset: ImportedAsset) async throws -> ImageInfo { try await prepare(asset: asset) }
    func validateForExport(asset: ImportedAsset, json: String) async throws -> RecipeDocument {
        try await validateDocument(asset: asset, json: json, previous: nil)
    }
    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat, options: RenderExportOptions, job: ExportJobContext) async throws -> ExportResult {
        try await export(asset: asset, settings: settings, format: format, options: options)
    }

    func renderDetail(asset: ImportedAsset, settings: EditSettings, source: ImageInfo, region: CGRect, maxEdge: Int) async throws -> PixelDetail {
        throw EngineFailure(message: "Detail preview is unavailable for this engine.")
    }
    func releaseDetail(for assetID: UUID) {}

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

    private let exportCeiling: @Sendable () -> UInt64
    private let forceBoundedExport: Bool

    init(exportMemory: @escaping @Sendable () -> UInt64 = { .max }, forceBoundedExport: Bool = false) {
        #if targetEnvironment(simulator)
        let ceiling: UInt64 = ProcessInfo.processInfo.environment["X3FUSE_QA_EXPORT_MIB"] == "1024" ? 1 << 30 : Self.rawDecodeMemoryBudget
        exportCeiling = { min(ceiling, exportMemory()) }
        #else
        exportCeiling = exportMemory
        #endif
        self.forceBoundedExport = forceBoundedExport
    }

    private func exportMemory() -> UInt64 { min(exportCeiling(), Self.rawDecodeMemoryBudget) }

    private let queue = DispatchQueue(label: "com.sagwa.X3Fuse.native.engine", qos: .userInitiated)
    private let lock = NSLock()
    private var activeJob: EngineJob?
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
        activeJob?.cancel()
        lock.unlock()
    }

    func setActive(_ active: Bool) {
        lock.lock()
        guard enabled != active else { lock.unlock(); return }
        enabled = active
        epoch &+= 1
        if !active { activeJob?.cancel() }
        lock.unlock()
        if !active { queue.async { if case .detail = self.sessionMode { self.dropPixels() } } }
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
            return try self.imageInfo(self.info, elapsed: start.millisecondsToNow)
        }
    }

    private func imageInfo(_ metadata: [String: Any], elapsed: Double) throws -> ImageInfo {
        let defaults = try JSONSerialization.data(withJSONObject: metadata["defaultRecipe"] as? [String: Any] ?? [:])
        let recipe = try normalizeNow(EditSettings(canonicalJSON: String(decoding: defaults, as: UTF8.self)))
        let catalogJSON = try stringResult { x3f_film_catalog($0, $1) }
        let profiles = try JSONSerialization.data(withJSONObject: metadata["cameraProfiles"] as? [[String: Any]] ?? [])
        return ImageInfo(width: metadata["width"] as? Int ?? 1, height: metadata["height"] as? Int ?? 1,
                         sourceRevision: metadata["sourceRevision"] as? String ?? "",
                         renderVersion: metadata["renderVersion"] as? Int ?? 0,
                         defaultRecipe: recipe, asShotTemperature: metadata["asShotTemperature"] as? Double ?? 6500,
                         catalog: try JSONDecoder().decode(FilmCatalog.self, from: Data(catalogJSON.utf8)),
                         prepareMilliseconds: elapsed, asShotTint: metadata["asShotTint"] as? Double ?? 0,
                         sfdRequiredBytes: metadata["sfdRequiredBytes"] as? UInt64,
                         asShotGains: metadata["asShotGains"] as? [Double],
                         cameraProfiles: try JSONDecoder().decode([CameraProfile].self, from: profiles),
                         decoderIdentity: metadata["decoderIdentity"] as? String,
                         isProxy: metadata["isProxy"] as? Bool ?? false,
                         canExportFullResolution: metadata["canExportFullResolution"] as? Bool ?? true)
    }

    func prepareForExport(asset: ImportedAsset) async throws -> ImageInfo {
        try await perform { token in
            let start = ContinuousClock.now
            if asset.isSigmaRAW {
                try self.openSigmaForExport(asset, token: token)
                return try self.imageInfo(self.info, elapsed: start.millisecondsToNow)
            }
            let source = try self.inspectForExport(asset, settings: nil, token: token)
            return try self.withMetadataSession(asset, source: source, token: token) { _, metadata in
                try self.imageInfo(metadata, elapsed: start.millisecondsToNow)
            }
        }
    }

    private func inspectForExport(_ asset: ImportedAsset, settings: EditSettings?, token: OpaquePointer) throws -> ExportBands.Inspection {
        guard asset.hasSafeNames else { throw EngineFailure(message: "Invalid source filename.") }
        if session != nil { dropPixels(); x3f_renderer_release_caches() }
        try Self.checkCancellation(token)
        guard exportMemory() >= 128 << 20 else { throw ExportPaused(message: "More app memory is needed to inspect the export source.") }
        return try autoreleasepool {
            try ExportBands.inspect(url: asset.sourceURL(in: AssetStore.application.root), whiteBalance: Self.whiteBalance(settings)) {
                try Self.checkCancellation(token)
            }
        }
    }

    private func openSigmaForExport(_ asset: ImportedAsset, token: OpaquePointer) throws {
        if session != nil, sourceID == asset.id { return }
        guard asset.hasSafeNames else { throw EngineFailure(message: "Invalid Sigma source filename.") }
        dropPixels()
        x3f_renderer_release_caches()
        let available = exportMemory()
        try checked { x3f_sigma_export_preflight(asset.sourceURL(in: AssetStore.application.root).path, available, token, $0) }
        try open(asset, token: token, reuseAnyMode: true)
    }

    private func withMetadataSession<T>(_ asset: ImportedAsset, source: ExportBands.Inspection, token: OpaquePointer,
                                        _ work: (OpaquePointer, [String: Any]) throws -> T) throws -> T {
        var opened: OpaquePointer?
        defer { x3f_session_free(opened) }
        let json = String(decoding: try JSONEncoder().encode(source.metadata), as: UTF8.self)
        try checked { x3f_session_open_apple_metadata(asset.sourceURL(in: AssetStore.application.root).path, json, token, &opened, $0) }
        guard let opened else { throw EngineFailure(message: "Missing export source metadata.") }
        let metadata = try sessionInfo(opened)
        if sourceID == asset.id, !Self.sameSource(info, metadata) {
            throw EngineFailure(message: "The source or decoder changed. Reopen the image before exporting.")
        }
        return try work(opened, metadata)
    }

    private func sessionInfo(_ opened: OpaquePointer) throws -> [String: Any] {
        let json = try stringResult { x3f_session_info(opened, $0, $1) }
        guard let value = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              value["defaultRecipe"] is [String: Any] else { throw EngineFailure(message: "Invalid image metadata.") }
        return value
    }

    private static func whiteBalance(_ settings: EditSettings?) -> AppleRAW.WhiteBalance? {
        settings.flatMap { recipe in recipe.temperature.map { .init(temperature: Float($0), tint: Float(recipe.tint)) } }
    }

    private static func checkCancellation(_ token: OpaquePointer) throws {
        if x3f_cancel_is_set(token) { throw CancellationError() }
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
            guard let session = self.session else { throw CancellationError() }
            return try self.validatedDocument(json, previous: previous, session: session)
        }
    }

    func validateForExport(asset: ImportedAsset, json: String) async throws -> RecipeDocument {
        try await perform { token in
            if asset.isSigmaRAW {
                try self.openSigmaForExport(asset, token: token)
                guard let session = self.session else { throw CancellationError() }
                return try self.validatedDocument(json, previous: nil, session: session)
            }
            let source = try self.inspectForExport(asset, settings: nil, token: token)
            return try self.withMetadataSession(asset, source: source, token: token) { session, _ in
                try self.validatedDocument(json, previous: nil, session: session)
            }
        }
    }

    private func validatedDocument(_ json: String, previous: RecipeDocument?, session: OpaquePointer) throws -> RecipeDocument {
        var recipeJSON: UnsafeMutablePointer<CChar>?
        defer { x3f_string_free(recipeJSON) }
        let validated = try stringResult { output, error in
            json.withCString { x3f_document_validate(session, $0, output, &recipeJSON, nil, error) }
        }
        if var previous {
            previous.recipe = try normalizeNow(previous.recipe)
            let previousJSON = try previous.json
            try checked { error in
                previousJSON.withCString { old in validated.withCString { x3f_document_check_previous(old, $0, error) } }
            }
        }
        guard let recipeJSON else { throw EngineFailure(message: "The engine returned no canonical recipe.") }
        return try readDocument(validated, recipeJSON: String(cString: recipeJSON))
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
        try self.open(asset, token: token, reuseAnyMode: true, settings: normalized)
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
        let copied = try Self.copyFrame(frame, maxEdge: 1536)
        return PreviewResult(frame: copied, prepareMilliseconds: prepareMS, renderMilliseconds: renderMS,
                             asShotTemperature: self.info["asShotTemperature"] as? Double ?? 6500,
                             sourceRevision: self.info["sourceRevision"] as? String ?? "",
                             renderVersion: self.info["renderVersion"] as? Int ?? 0, recipe: normalized)
    }

    private static func copyFrame(_ frame: X3fFrame, maxEdge: Int) throws -> PixelFrame {
        let width = Int(frame.width), height = Int(frame.height), stride = Int(frame.stride)
        guard (1...maxEdge).contains(width), (1...maxEdge).contains(height), stride == width * 4,
              frame.len == stride * height, let bytes = frame.bytes else {
            throw EngineFailure(message: "The engine returned an invalid image buffer.")
        }
        return PixelFrame(width: width, height: height, bytesPerRow: stride, pixels: Data(bytes: bytes, count: frame.len))
    }

    private func validateGPUSize(width: Int, height: Int) throws {
        guard let w = UInt32(exactly: width), let h = UInt32(exactly: height) else {
            throw EngineFailure(message: "Invalid source dimensions.")
        }
        try checked { x3f_renderer_validate_source_size(w, h, $0) }
    }

    func renderDetail(asset: ImportedAsset, settings: EditSettings, source: ImageInfo, region: CGRect, maxEdge: Int) async throws -> PixelDetail {
        let job = try EngineJob()
        return try await withTaskCancellationHandler {
            try await perform(job: job) { token in
                guard (1...4096).contains(maxEdge), region.origin.x >= 0, region.origin.y >= 0,
                      region.size.width > 0, region.size.height > 0, region.maxX <= 1.000001, region.maxY <= 1.000001,
                      self.sourceID == asset.id, self.info["sourceRevision"] as? String == source.sourceRevision,
                      self.info["decoderIdentity"] as? String == source.decoderIdentity,
                      self.info["renderVersion"] as? Int == source.renderVersion,
                      self.info["width"] as? Int == source.width, self.info["height"] as? Int == source.height else {
                    throw EngineFailure(message: "Invalid or stale detail preview request.")
                }
                let normalized = try self.normalizeNow(settings)
                var mode = AppleRAW.DecodeMode.preview
                if !asset.isSigmaRAW {
                    // Size the source for the edited viewport, not an entire native-size output bitmap.
                    let crop = CropRect(recipe: normalized)
                    var width = max(1, (Double(source.width) * crop.width).rounded())
                    var height = max(1, (Double(source.height) * crop.height).rounded())
                    if Int(normalized["rotation"]) % 2 != 0 { swap(&width, &height) }
                    let scale = min(1, Double(maxEdge) / max(region.width * width, region.height * height))
                    let native = max(source.width, source.height)
                    let wanted = Int(ceil(Double(native) * scale))
                    // Pan at the same sampling density without decoding again for small rounding changes.
                    let edge = min(native, max(AppleRAW.previewMaximumEdge, ((wanted + 1023) / 1024) * 1024))
                    let fraction = Double(edge) / Double(native)
                    if (try? self.validateGPUSize(width: Int(ceil(Double(source.width) * fraction)),
                                                  height: Int(ceil(Double(source.height) * fraction)))) != nil {
                        mode = .detail(maximumEdge: edge)
                    }
                }
                try self.open(asset, token: token, mode: mode, settings: normalized)
                guard let session = self.session else { throw CancellationError() }
                let json = try normalized.json
                // Round to the ABI's Float coordinates without sending a far edge beyond the image.
                let x = Float(region.minX), y = Float(region.minY)
                let area = X3fRegion(x: x, y: y, width: min(Float(region.width), 1 - x), height: min(Float(region.height), 1 - y))
                var frame = X3fFrame(), placement = X3fRegion()
                defer { x3f_frame_free(&frame) }
                try self.checked { error in
                    json.withCString { x3f_session_render_region(session, $0, area, UInt32(maxEdge), token, &frame, &placement, error) }
                }
                let rect = CGRect(x: CGFloat(placement.x), y: CGFloat(placement.y), width: CGFloat(placement.width), height: CGFloat(placement.height))
                guard rect.origin.x >= 0, rect.origin.y >= 0, rect.size.width > 0, rect.size.height > 0,
                      rect.maxX <= 1.000001, rect.maxY <= 1.000001 else {
                    throw EngineFailure(message: "The engine returned an invalid preview region.")
                }
                if x3f_cancel_is_set(token) { throw CancellationError() }
                return (try Self.copyFrame(frame, maxEdge: maxEdge + 2), rect)
            }
        } onCancel: { job.cancel() }
    }

    func releaseDetail(for assetID: UUID) {
        queue.async {
            if self.sourceID == assetID, case .detail = self.sessionMode { self.dropPixels() }
        }
    }

    func exportPreview(asset: ImportedAsset, settings: EditSettings, source: ImageInfo) async throws -> ExportResult {
        try await perform { token in
            let start = ContinuousClock.now
            guard !asset.isSigmaRAW, source.isProxy, let identity = source.decoderIdentity else {
                throw EngineFailure(message: "Preview export requires a reduced preview of a large image.")
            }
            let available = Self.rawDecodeMemoryBudget
            let preview = try self.renderNow(asset: asset, settings: settings, token: token)
            guard self.info["sourceRevision"] as? String == source.sourceRevision,
                  self.info["decoderIdentity"] as? String == identity,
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
        try await export(asset: asset, settings: settings, format: format, options: options, context: nil)
    }

    func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat, options: RenderExportOptions, job: ExportJobContext) async throws -> ExportResult {
        try await export(asset: asset, settings: settings, format: format, options: options, context: job)
    }

    private func export(asset: ImportedAsset, settings: EditSettings, format: ExportFormat, options: RenderExportOptions,
                        context: ExportJobContext?) async throws -> ExportResult {
        guard asset.hasSafeNames else { throw EngineFailure(message: "Invalid source filename.") }
        guard asset.isSigmaRAW || format != .dng else { throw EngineFailure(message: "DNG conversion requires a Sigma RAW source.") }
        return try await perform { token in
            let start = ContinuousClock.now, before = self.exportMemory()
            let interval = AppMetrics.signposter.beginInterval("Export")
            defer { AppMetrics.signposter.endInterval("Export", interval) }
            let settings = try self.normalizeNow(settings)
            let output: URL
            if let context { output = context.outputURL }
            else {
                let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Exports", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let stem = URL(fileURLWithPath: asset.name).deletingPathExtension().lastPathComponent
                output = directory.appendingPathComponent("\(stem)-\(UUID().uuidString).\(format.fileExtension)")
            }
            var warnings: [String] = []
            if format == .dng {
                try self.open(asset, token: token, reuseAnyMode: true)
                guard let session = self.session, let opcodes = Bundle.main.url(forResource: "opcodes", withExtension: nil) else {
                    throw EngineFailure(message: "The original DNG converter is unavailable.")
                }
                let pixels = try Self.pixelCount(self.info)
                guard self.exportMemory() >= pixels * 24 + (64 << 20) else { throw ExportPaused(message: "Not enough memory for original DNG conversion.") }
                var messages: UnsafeMutablePointer<CChar>?
                defer { x3f_string_free(messages) }
                try self.checked { x3f_session_export_dng(session, output.path, opcodes.path, false, false, token, &messages, $0) }
                if let messages { warnings = (try? JSONDecoder().decode([String].self, from: Data(String(cString: messages).utf8))) ?? [] }
            } else {
                let optionsJSON = try options.engineJSON(format: format)
                if asset.isSigmaRAW {
                    try self.openSigmaForExport(asset, token: token)
                    try Self.validateJob(context, against: self.info)
                    guard let session = self.session else { throw CancellationError() }
                    try self.routeRendered(context) {
                        try self.canRenderInMemory(metadata: self.info, options: options, sigma: true)
                            && self.writeInMemory(session, settings, optionsJSON, output, token)
                    } bounded: {
                        try self.writeBounded(asset, source: nil, session: session, settings: settings, options: optionsJSON, output: output, job: context, token: token)
                    }
                } else {
                    // Neither admission nor batch recipe validation needs a fit or full pixel session.
                    defer { self.dropPixels() }
                    let source = try self.inspectForExport(asset, settings: settings, token: token)
                    try self.withMetadataSession(asset, source: source, token: token) { metadataSession, metadata in
                        try Self.validateJob(context, against: metadata)
                        try self.routeRendered(context) {
                            guard self.exportMemory() >= source.fullDecodeBytes,
                                  self.canRenderInMemory(metadata: metadata, options: options, sigma: false, includeSource: true) else { return false }
                            defer { self.dropPixels() }
                            do {
                                try self.open(asset, token: token, mode: .full, settings: settings)
                                try Self.validateExportSource(preview: metadata, full: self.info)
                                guard let full = self.session, self.canRenderInMemory(metadata: self.info, options: options, sigma: false) else { return false }
                                return try self.writeInMemory(full, settings, optionsJSON, output, token)
                            } catch let error as AppleRAWError where error.isMemoryLimit { return false }
                            catch is RetryInBands { return false }
                        } bounded: {
                            try self.writeBounded(asset, source: source, session: metadataSession, settings: settings, options: optionsJSON, output: output, job: context, token: token)
                        }
                    }
                }
            }
            return ExportResult(url: output, milliseconds: start.millisecondsToNow, availableMemoryBefore: before, warnings: warnings)
        }
    }

    private static func pixelCount(_ metadata: [String: Any]) throws -> UInt64 {
        guard let w = metadata["width"] as? Int, let h = metadata["height"] as? Int, w > 0, h > 0, w <= AppleRAW.maximumPixels / h else {
            throw EngineFailure(message: "Invalid dimensions for rendered export.")
        }
        return UInt64(w * h)
    }

    private static func validateJob(_ job: ExportJobContext?, against metadata: [String: Any]) throws {
        guard let job else { return }
        guard metadata["sourceRevision"] as? String == job.sourceRevision, metadata["decoderIdentity"] as? String == job.decoderIdentity,
              metadata["renderVersion"] as? Int == job.renderVersion else {
            throw EngineFailure(message: "The source, decoder, or renderer changed. This export cannot reuse the saved job.")
        }
    }

    private func canRenderInMemory(metadata: [String: Any], options: RenderExportOptions, sigma: Bool, includeSource: Bool = false) -> Bool {
        guard !forceBoundedExport, let pixels = try? Self.pixelCount(metadata), let w = metadata["width"] as? UInt32,
              let h = metadata["height"] as? UInt32 else { return false }
        // First reject obvious misses without creating a GPU device. Then include actual texture array padding.
        let extra = pixels * (options.fit ? 50 : (sigma ? 24 : 32)) + UInt64((sigma ? 64 : 128) << 20) + (includeSource ? pixels * 12 : 0)
        guard exportMemory() >= extra else { return false }
        var bytes: UInt64 = 0
        guard (try? checked { x3f_renderer_source_texture_bytes(w, h, &bytes, $0) }) != nil, bytes >= pixels * 16 else { return false }
        return exportMemory() >= extra + (bytes - pixels * 16)
    }

    private func routeRendered(_ job: ExportJobContext?, inMemory: () throws -> Bool, bounded: () throws -> Void) throws {
        // Marker presence is only a routing hint. The bounded reader verifies the actual bytes.
        if let job, ["source.rgb32f.checkpoint.json", ".bounded-developed-v1.json"].contains(where: {
            FileManager.default.fileExists(atPath: job.directory.appendingPathComponent($0).path)
        }) {
            do { try bounded() }
            catch let pause as ExportPaused { if try !inMemory() { throw pause } }
        } else if try !inMemory() { try bounded() }
    }

    private func writeInMemory(_ session: OpaquePointer, _ settings: EditSettings, _ options: String, _ output: URL, _ token: OpaquePointer) throws -> Bool {
        let recipe = try settings.json
        do {
            try checked(retryMemory: true) { x3f_session_export_rendered(session, recipe, output.path, options, false, token, $0) }
            return true
        } catch is RetryInBands { return false }
    }

    private func writeBounded(_ asset: ImportedAsset, source: ExportBands.Inspection?, session: OpaquePointer, settings: EditSettings,
                              options: String, output: URL, job: ExportJobContext?, token: OpaquePointer) throws {
        try Self.checkCancellation(token)
        let recipe = try settings.json
        if source == nil {
            // Rust samples live device headroom after releasing a stale scene, still bounded by our ceiling.
            try checked { x3f_session_prepare_sigma_export(session, recipe, exportCeiling(), token, $0) }
        } else { x3f_renderer_release_caches() }
        let files = FileManager.default
        let scratch: URL
        if let job {
            scratch = job.directory
            ExportScratch.purgeDeadPublications(in: scratch)
        } else { scratch = try ExportScratch.make() }
        defer { if job == nil { try? files.removeItem(at: scratch) } }
        var spool: String?
        if let source {
            job?.update("Preparing full-resolution source…")
            let url = scratch.appendingPathComponent("source.rgb32f")
            if !files.fileExists(atPath: url.path) {
                let bytes = UInt64(source.metadata.width) * UInt64(source.metadata.height) * 12
                try checked { x3f_session_bounded_preflight(session, recipe, options, scratch.path, output.path, bytes, token, $0) }
            }
            do {
                try autoreleasepool {
                    try ExportBands.prepare(url: asset.sourceURL(in: AssetStore.application.root), expected: source, spool: url, bandRows: 256,
                                            availableMemory: exportMemory, checkCancellation: { try Self.checkCancellation(token) }, checkpoint: { rows in
                        job?.update("Prepared \(rows) of \(source.metadata.height) source rows")
                    })
                }
            } catch let error as ExportBands.ResourceLimit { throw ExportPaused(message: error.localizedDescription) }
            spool = url.path
        }
        try Self.checkCancellation(token)
        let available = exportMemory(), reserve: UInt64 = 128 << 20
        guard available > reserve else { throw ExportPaused(message: "More app memory is needed to render the next tile. Resume when memory is available.") }
        let budget = min(256 << 20, available - reserve)
        // The engine borrows this context only for the synchronous call, on this serial queue.
        try withUnsafePointer(to: job) { context in
            try checked { error in
                x3f_session_export_bounded(session, recipe, spool, scratch.path, output.path, options, budget, token, { raw, rows, total in
                    raw?.assumingMemoryBound(to: ExportJobContext?.self).pointee?.update(
                        rows == total ? "Encoding full resolution…" : "Rendered \(rows) of \(total) rows")
                }, UnsafeMutableRawPointer(mutating: context), error)
            }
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
        guard let current else { return false }
        if reuseAnyMode || current == requested { return true }
        guard case .detail(let wanted) = requested else { return false }
        switch current {
        case .preview: return wanted <= AppleRAW.previewMaximumEdge
        case .detail(let edge): return edge >= wanted
        case .full: return true
        }
    }

    private func open(_ asset: ImportedAsset, token: OpaquePointer,
                      mode: AppleRAW.DecodeMode = .preview, reuseAnyMode: Bool = false, settings: EditSettings? = nil) throws {
        guard asset.hasSafeNames else { throw EngineFailure(message: "The asset manifest has an invalid filename.") }
        let requested = Self.whiteBalance(settings)
        if session != nil, sourceID == asset.id {
            if asset.isSigmaRAW { return }
            let asShot = AppleRAW.WhiteBalance(temperature: (info["asShotTemperature"] as? NSNumber)?.floatValue ?? 6500,
                                               tint: (info["asShotTint"] as? NSNumber)?.floatValue ?? 0)
            if Self.canReuseSession(current: sessionMode, requested: mode, reuseAnyMode: reuseAnyMode),
               settings == nil || (requested ?? asShot) == (sessionWhiteBalance ?? asShot) { return }
        }
        if x3f_cancel_is_set(token) { throw CancellationError() }
        // Keep the small fit session during speculative zoom; its memory is already excluded from live headroom.
        switch (sessionMode, mode) {
        case (.preview, .detail) where sourceID == asset.id: break
        default: dropPixels()
        }
        let interval = AppMetrics.signposter.beginInterval("Prepare")
        defer { AppMetrics.signposter.endInterval("Prepare", interval) }
        var opened: OpaquePointer?
        var canExportFullResolution = true
        do {
            let source = asset.sourceURL(in: AssetStore.application.root)
            if !asset.isSigmaRAW {
                try autoreleasepool {
                    let decoded = try ImageSourceDecoder.decode(url: source, availableMemory: mode == .full ? exportMemory() : Self.rawDecodeMemoryBudget,
                                                                mode: mode, whiteBalance: requested) {
                        if x3f_cancel_is_set(token) { throw CancellationError() }
                    }
                    canExportFullResolution = decoded.canExportFullResolution
                    let metadata = String(decoding: try JSONEncoder().encode(decoded.metadata), as: UTF8.self)
                    try checked(retryMemory: mode == .full) { error in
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
            let metadata = try sessionInfo(opened)
            if !asset.isSigmaRAW, sourceID == asset.id, !Self.sameSource(info, metadata) {
                dropPixels()
                throw EngineFailure(message: "The source or decoder changed. Reopen the image before editing.")
            }
            if x3f_cancel_is_set(token) { throw CancellationError() }
            x3f_session_free(session)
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
        x3f_renderer_release_caches()
        sourceID = nil
        info = [:]
    }

    private struct RetryInBands: Error {}

    private func checked(retryMemory: Bool = false, _ call: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> X3fStatus) throws {
        var message: UnsafeMutablePointer<CChar>?
        let status = call(&message)
        defer { x3f_string_free(message) }
        if status == X3F_ERR_CANCELLED { throw CancellationError() }
        if retryMemory && status == X3F_ERR_RESOURCE { throw RetryInBands() }
        if status == X3F_ERR_RESOURCE || status == X3F_ERR_STORAGE {
            throw ExportPaused(message: message.map { String(cString: $0) } ?? "More memory or temporary disk space is needed to continue.")
        }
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

    private func perform<T>(allowInactiveValidation: Bool = false, job: EngineJob? = nil,
                            _ work: @escaping (OpaquePointer) throws -> T) async throws -> T {
        let scheduledEpoch = lock.withLock { epoch }
        let job = try job ?? EngineJob()
        return try await serial {
            let allowed = self.lock.withLock {
                guard (self.enabled || allowInactiveValidation), self.epoch == scheduledEpoch,
                      !x3f_cancel_is_set(job.token) else { return false }
                self.activeJob = job
                return true
            }
            guard allowed else { throw CancellationError() }
            defer { self.lock.withLock { self.activeJob = nil } }
            return try work(job.token)
        }
    }
}

extension ContinuousClock.Instant {
    var millisecondsToNow: Double {
        let parts = duration(to: .now).components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }
}
