import SwiftUI
import UIKit

extension LoadedEdits {
    func document(for metadata: ImageInfo) throws -> RecipeDocument {
        switch content {
        case .empty:
            return RecipeDocument(version: metadata.decoderIdentity == nil ? 2 : 3,
                                  sourceRevision: metadata.sourceRevision, recipe: metadata.defaultRecipe,
                                  decoderIdentity: metadata.decoderIdentity)
        case .legacy(let legacy):
            guard metadata.decoderIdentity == nil else {
                throw EditStorageError("Legacy edits belong to a different decoder. They were kept unchanged.")
            }
            return RecipeDocument(sourceRevision: metadata.sourceRevision, recipe: legacy.applying(to: metadata.defaultRecipe))
        case .current(let saved):
            guard saved.renderVersion <= metadata.renderVersion else {
                throw EditStorageError("Saved edits require a newer renderer. They were kept unchanged.")
            }
            try saved.validateDecoder(metadata.decoderIdentity)
            return saved.document
        }
    }
}

enum BatchFormat: String, CaseIterable {
    case jpeg = "Rendered JPEG", tiff = "Rendered TIFF", dng = "Original DNG", originalTIFF = "Original TIFF", embeddedJPEG = "Embedded JPEG"

    static func available(for assets: [ImportedAsset]) -> [Self] {
        guard !assets.isEmpty else { return [] }
        return assets.allSatisfy(\.isSigmaRAW) ? allCases : [.jpeg, .tiff]
    }

    func accepts(_ options: RenderExportOptions, _ originalOptions: OriginalConversionOptions) -> Bool {
        if let original { return originalOptions.isValid(for: original) }
        return options.isValid
    }

    var rendered: ExportFormat? { switch self { case .jpeg: .jpeg; case .tiff: .tiff; default: nil } }
    var original: OriginalConversion.Format? {
        switch self { case .dng: .dng; case .originalTIFF: .tiff; case .embeddedJPEG: .embeddedJPEG; default: nil }
    }
}

extension AssetLibrary {
    func conversionPaths(for asset: ImportedAsset, fileExtension: String) throws -> (source: URL, output: URL) {
        let source = asset.sourceURL(in: store.root)
        guard asset.isSigmaRAW else {
            throw EditStorageError("Original conversion requires an imported Sigma X3F or X3I.")
        }
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stem = URL(fileURLWithPath: asset.name).deletingPathExtension().lastPathComponent
        return (source, directory.appendingPathComponent("\(stem)-\(UUID().uuidString).\(fileExtension)"))
    }
}

extension AppModel {
    var canStartBatchExport: Bool {
        canWorkInForeground && !isExporting && !isImporting && !isBenchmarking && !selectionLoading && !isApplyingLook
            && adjustment == nil && !isCropping && !isTransferringRecipe && !isPreparingNoise
    }
}

@MainActor
final class BatchExportController: ObservableObject {
    struct Issue: Identifiable {
        let id: UUID
        let name: String
        let detail: String
    }
    @Published private(set) var task: Task<Void, Never>?
    @Published private(set) var cancelling = false
    @Published private(set) var cancelled = false
    @Published private(set) var current: String?
    @Published private(set) var total = 0
    @Published private(set) var outputs: [URL] = []
    @Published private(set) var failures: [Issue] = []
    @Published private(set) var warnings: [Issue] = []
    private var engine: (any ImageEngine)?
    private var resumePreviewAfterCancel = false
    var completed: Int { outputs.count + failures.count }

    func reset() {
        guard task == nil else { return }
        total = 0; cancelled = false; resumePreviewAfterCancel = false; outputs = []; failures = []; warnings = []
    }

    func start(model: AppModel, assets: [ImportedAsset], format: BatchFormat, options: RenderExportOptions,
               originalOptions: OriginalConversionOptions = OriginalConversionOptions()) {
        guard task == nil, model.canStartBatchExport, !assets.isEmpty, format.accepts(options, originalOptions) else { return }
        let ids = Set(assets.map(\.id))
        let items = model.assets.filter { ids.contains($0.id) }
        guard items.count == ids.count, BatchFormat.available(for: items).contains(format) else { return }
        reset()
        total = items.count
        model.isExporting = true
        engine = model.worker
        current = "Saving pending edits…"
        model.status = "Preparing export…"
        task = Task {
            defer {
                model.worker.releaseSession()
                if !model.canWorkInForeground { model.worker.setActive(false) }
                model.status = cancelled ? "Export cancelled. \(outputs.count) saved." : "Export finished. \(outputs.count) saved, \(failures.count) failed."
                model.isExporting = false
                engine = nil; current = nil; cancelling = false; task = nil
                if model.canWorkInForeground, !cancelled || resumePreviewAfterCancel { model.requestPreview() }
            }
            let unsaved = await model.prepareForBatchExport()
            // Original conversion decodes from the source, not from the editor's RAW session.
            if format.original != nil { await model.worker.releaseSessionAndWait() }
            for asset in items {
                if Task.isCancelled { cancelled = true; break }
                current = asset.name
                do {
                    let result: (url: URL, warnings: [String])
                    if let rendered = format.rendered {
                        guard !unsaved.contains(asset.id) else {
                            throw EditStorageError("Pending edits could not be saved. No older recipe was exported.")
                        }
                        let loaded = try await model.library.loadEdits(asset)
                        try Task.checkCancellation()
                        let info = try await model.worker.prepare(asset: asset)
                        guard info.canExportFullResolution else { throw EditStorageError("Full-resolution export is unavailable for this source.") }
                        var document = try loaded.document(for: info)
                        try Task.checkCancellation()
                        document.recipe = try await model.worker.normalize(document.recipe)
                        try Task.checkCancellation()
                        let valid = try await model.worker.validateDocument(asset: asset, json: document.json, previous: nil)
                        try Task.checkCancellation()
                        let exported = try await model.worker.export(asset: asset, settings: valid.recipe, format: rendered, options: options)
                        result = (exported.url, exported.warnings)
                    } else if let original = format.original {
                        let paths = try await model.library.conversionPaths(for: asset, fileExtension: original.fileExtension)
                        try Task.checkCancellation()
                        let notes = try await OriginalConversion.convert(source: paths.source, destination: paths.output, format: original,
                            options: originalOptions)
                        result = (paths.output, notes)
                    } else { throw EditStorageError("Unsupported export format.") }
                    // A cancellation racing with publication must not hide the finished file.
                    outputs.append(result.url)
                    if !result.warnings.isEmpty { warnings.append(Issue(id: asset.id, name: asset.name, detail: result.warnings.joined(separator: "\n"))) }
                } catch is CancellationError { cancelled = true; break }
                catch { failures.append(Issue(id: asset.id, name: asset.name, detail: error.localizedDescription)) }
            }
            if Task.isCancelled { cancelled = true }
        }
    }

    func cancel(resumePreview: Bool = false) {
        guard let task else { return }
        resumePreviewAfterCancel = resumePreview
        guard !cancelling else { return }
        cancelling = true
        task.cancel()
        engine?.cancel()
    }
}

struct BatchExportSheet: View {
    @ObservedObject var model: AppModel
    let assets: [ImportedAsset]
    private let formats: [BatchFormat]
    private let includesX3I: Bool
    @ObservedObject private var batch: BatchExportController
    @State private var format = BatchFormat.jpeg
    @State private var options = RenderExportOptions.load()
    @State private var originalOptions = OriginalConversionOptions.load()
    @State private var saveToFiles = false
    @State private var appeared = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, assets: [ImportedAsset]) {
        self.model = model
        self.assets = assets
        self.formats = BatchFormat.available(for: assets)
        self.includesX3I = assets.contains { $0.sourceName.lowercased().hasSuffix(".x3i") }
        self.batch = model.batchExport
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Output") {
                    LabeledContent("Images", value: "\(assets.count)")
                    Picker("Format", selection: $format) {
                        ForEach(formats, id: \.self) { Text($0.rawValue) }
                    }
                    if let rendered = format.rendered {
                        RenderExportOptionsView(format: rendered, options: $options)
                    } else if let original = format.original {
                        if original != .embeddedJPEG { OriginalConversionOptionsView(format: original, options: $originalOptions) }
                        Text("Original conversion does not apply edits.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if includesX3I {
                            Text("X3I original conversion uses only the middle exposure, regardless of the editor’s SFD setting.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Button("Export \(assets.count) \(assets.count == 1 ? "Image" : "Images")") {
                        if format.rendered != nil { options.save() }
                        else if format != .embeddedJPEG { originalOptions.save() }
                        batch.start(model: model, assets: assets, format: format, options: options, originalOptions: originalOptions)
                    }.disabled(!model.canStartBatchExport || !formats.contains(format) || !format.accepts(options, originalOptions))
                }.disabled(batch.task != nil)
                if batch.total > 0 {
                    Section("Progress") {
                        ProgressView(value: Double(batch.completed), total: Double(batch.total)) {
                            Text(batch.current ?? (batch.cancelled ? "Cancelled" : "Finished"))
                        } currentValueLabel: { Text("\(batch.completed) of \(batch.total)") }
                        if batch.task != nil {
                            Button(batch.cancelling ? "Cancelling…" : "Cancel Export", role: .destructive) { batch.cancel(resumePreview: true) }
                                .disabled(batch.cancelling)
                        }
                    }
                }
                if batch.task == nil, !batch.outputs.isEmpty {
                    Section("\(batch.outputs.count) saved in Documents/Exports") {
                        if batch.outputs.count == 1, let url = batch.outputs.first {
                            ExportActions(url: url)
                        } else {
                            ShareLink(items: batch.outputs) { Label("Share Files", systemImage: "square.and.arrow.up") }
                        }
                        Button { saveToFiles = true } label: { Label("Save to Files…", systemImage: "folder") }
                    }
                }
                issues("Failed", batch.failures)
                issues("Warnings", batch.warnings)
            }
            .navigationTitle("Export options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(batch.task != nil) }
        }
        .onAppear { if !appeared { appeared = true; batch.reset() } }
        .interactiveDismissDisabled(batch.task != nil)
        .sheet(isPresented: $saveToFiles) { BatchFilesPicker(urls: batch.outputs) }
    }

    @ViewBuilder private func issues(_ title: String, _ items: [BatchExportController.Issue]) -> some View {
        if !items.isEmpty {
            Section("\(title) (\(items.count))") {
                ForEach(items) { item in
                    VStack(alignment: .leading) { Text(item.name); Text(item.detail).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
}

private struct BatchFilesPicker: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: urls, asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
