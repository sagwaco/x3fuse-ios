import SwiftUI

/// The desktop clipboard is app-local. Only the allowlisted adjustments travel, never source geometry or identity.
struct CopiedAdjustments {
    enum Source {
        case sigma, appleRAW, photo

        init(_ asset: ImportedAsset) {
            self = asset.isSigmaRAW ? .sigma : asset.isRAW ? .appleRAW : .photo
        }
    }

    let recipe: EditSettings
    let kind: Source

    func applied(to target: EditSettings, targetKind: Source, info: ImageInfo,
                 worker: any ImageEngine) async throws -> EditSettings {
        // Normalize both complete recipes first. In particular, never salvage fields from a future recipe.
        let source = try await worker.normalize(recipe)
        let destination = try await worker.normalize(target)
        var result = destination.fields
        let fields = source.fields
        func copy(_ keys: [String]) { for key in keys { result[key] = fields[key] } }
        copy(["exposure", "contrast", "highlights", "shadows", "whites", "blacks", "saturation", "vibrance",
              "curves", "hsl", "wheels", "sharpen", "texture", "clarity", "warmth", "toneMixer", "effects"])
        if kind == .sigma && targetKind == .sigma {
            copy(["temperature", "tint", "whiteBalanceGains", "denoise", "denoiseOptions", "fillLight"])
            // An unsupported CAMF look falls back to Standard in the renderer. Keep the target look instead.
            let profile = fields["cameraProfile"] ?? .null
            if profile == .null || info.cameraProfiles.contains(where: { .string($0.id) == profile }) {
                copy(["film", "cameraProfile", "rawColor", "monochrome", "baseCurve"])
            }
        } else {
            copy(["film"])
            // Apple's tint units are not interchangeable with Sigma's calibrated tint.
            if kind == .appleRAW && targetKind == .appleRAW { copy(["temperature", "tint"]) }
            if source.film != nil || targetKind != .sigma {
                result["cameraProfile"] = .null
                result.removeValue(forKey: "rawColor")
                let monoFilm = info.catalog.films.first { $0.index == source.filmStock }?.monochrome == true
                result["monochrome"] = monoFilm ? fields["monochrome"] : .null
                if monoFilm, fields["monochrome"]?.object?["filter"] == .string("blue") {
                    result["monochrome"] = .object(["filter": .string("neutral")])
                }
            }
        }
        // Assign whole field values: Rust's incremental object patch would keep optional keys from the old film/wheels.
        let data = try JSONEncoder().encode(result)
        return try await worker.normalize(EditSettings(canonicalJSON: String(decoding: data, as: UTF8.self)))
    }
}

@MainActor
private final class AdjustmentClipboard: ObservableObject {
    static let shared = AdjustmentClipboard()
    @Published var copied: CopiedAdjustments?
}

struct AdjustmentClipboardCommands: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var clipboard = AdjustmentClipboard.shared

    private var available: Bool {
        model.currentEdits != nil && model.canWorkInForeground && !model.selectionLoading && !model.isImporting && !model.isExporting && !model.isBenchmarking
            && !model.isApplyingLook && !model.isTransferringRecipe && !model.isCropping
    }

    var body: some View {
        Button("Copy adjustments", systemImage: "doc.on.doc") {
            guard available, let asset = model.selectedAsset else { return }
            clipboard.copied = CopiedAdjustments(recipe: model.settings, kind: .init(asset))
        }.disabled(!available).accessibilityIdentifier("editor.copyAdjustments")
        Button("Paste adjustments", systemImage: "doc.on.clipboard", action: paste)
            .disabled(!available || clipboard.copied == nil).accessibilityIdentifier("editor.pasteAdjustments")
    }

    private func paste() {
        guard available, let copied = clipboard.copied, let asset = model.selectedAsset,
              let snapshot = model.currentEdits, let info = model.imageInfo else { return }
        let target = model.settings
        func stillCurrent() -> Bool {
            available && model.selectedID == asset.id && model.currentEdits?.document.revision == snapshot.document.revision
                && model.currentEdits?.document.updatedMs == snapshot.document.updatedMs
        }
        Task { @MainActor in
            do {
                let candidate = try await copied.applied(to: target, targetKind: .init(asset), info: info, worker: model.worker)
                guard stillCurrent() else { return }
                var document = snapshot.document
                document.setRecipe(candidate)
                let validated = try await model.worker.validateDocument(asset: asset, json: document.json, previous: snapshot.document)
                guard stillCurrent() else { return }
                if target.fields != validated.recipe.fields { model.changeSettings { $0 = validated.recipe } }
            } catch is CancellationError { return }
            catch { if model.selectedID == asset.id { model.message = "Adjustments were not pasted. \(error.localizedDescription)" } }
        }
    }
}
