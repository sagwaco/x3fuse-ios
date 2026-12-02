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

enum BatchFormat: String, Codable, CaseIterable {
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

extension AppModel {
    var canStartBatchExport: Bool {
        batchExport.pending == nil && batchExport.unreadable == nil && canRunExport
    }

    var canRunExport: Bool {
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
    @Published private(set) var pending: ExportJob?
    @Published private(set) var unreadable: UnreadableExportJob?
    @Published var showsRecoveredOutputs = false
    @Published private(set) var pauseReason: String?
    private weak var owner: AppModel?
    private var activeItem: UUID?
    private var attempt: UUID?
    private var resumePreviewAfterCancel = false
    var completed: Int { outputs.count + failures.count }

    func reset() {
        guard task == nil, pending == nil else { return }
        total = 0; cancelled = false; pauseReason = nil; resumePreviewAfterCancel = false; showsRecoveredOutputs = false
        outputs = []; failures = []; warnings = []
    }

    func recover(model: AppModel) async throws {
        guard task == nil, pending == nil else { return }
        owner = model
        let discovered: ExportJob?
        do { discovered = try await model.jobStore.discover() }
        catch let problem as UnreadableExportJob { unreadable = problem; return }
        guard let job = discovered, task == nil else { return }
        pending = job; total = job.items.count; showsRecoveredOutputs = true
        pauseReason = "An interrupted export is ready to resume."
        try await restore(job, model: model)
    }

    func start(model: AppModel, assets: [ImportedAsset], format: BatchFormat, options: RenderExportOptions,
               originalOptions: OriginalConversionOptions = OriginalConversionOptions(), fromEditor: Bool = false) {
        guard task == nil, model.canStartBatchExport, !assets.isEmpty, format.accepts(options, originalOptions) else { return }
        let ids = Set(assets.map(\.id))
        let items = model.assets.filter { ids.contains($0.id) }
        guard items.count == ids.count, BatchFormat.available(for: items).contains(format) else { return }
        reset()
        var editor = fromEditor ? model.currentEdits : nil
        editor?.sourceDefaults = nil
        total = items.count
        launch(model) {
            let unsaved = await model.prepareForBatchExport()
            let job = try await model.jobStore.create(assets: items, format: format, options: options, originalOptions: originalOptions,
                sourceRoot: model.library.root, unsaved: unsaved, editor: editor, fromEditor: fromEditor)
            self.pending = job
            return job
        }
    }

    func resume(model: AppModel) {
        guard let job = pending, task == nil, model.canRunExport else { return }
        if model.selectedID != nil { showsRecoveredOutputs = false }
        launch(model) {
            _ = await model.prepareForBatchExport()
            return job
        }
    }

    private func launch(_ model: AppModel, prepare: @escaping () async throws -> ExportJob) {
        owner = model; model.isExporting = true; pauseReason = nil; cancelled = false
        current = "Preparing export…"; model.status = current!
        attempt = UUID()
        task = Task {
            do {
                let job = try await prepare()
                try Task.checkCancellation()
                if job.format.original != nil || job.items.first?.asset.isSigmaRAW == false { await model.worker.releaseSessionAndWait() }
                try await restore(job, model: model)
                for item in job.items {
                    try Task.checkCancellation()
                    if try await model.jobStore.outcome(job, item) != nil { continue }
                    activeItem = item.id
                    current = "Preparing \(item.asset.name)…"
                    do {
                        let (staged, notes) = try await render(job, item, model: model)
                        try Task.checkCancellation()
                        current = "Publishing \(item.asset.name)…"
                        let dest = try await model.jobStore.publish(job, item, staged: staged, warnings: notes)
                        append(.saved(notes), item, dest, job: job, model: model)
                    } catch {
                        if Task.isCancelled { throw CancellationError() }
                        if let pause = error as? ExportPaused ?? ExportPaused.forDisk(error) { throw pause }
                        if let finished = try await model.jobStore.outcome(job, item) {
                            append(finished, item, await model.jobStore.destination(job, item), job: job, model: model)
                        } else if try await model.jobStore.hasWork(job, item) {
                            throw ExportPaused(message: "\(item.asset.name): \(error.localizedDescription) Saved work was kept. Resume to retry, or cancel to discard it.")
                        } else {
                            let failure = ExportOutcome.failed(error.localizedDescription)
                            try await model.jobStore.record(failure, job, item)
                            append(failure, item, nil, job: job, model: model)
                        }
                    }
                    activeItem = nil
                }
                try Task.checkCancellation()
                try await model.jobStore.discard(job)
                pending = nil
            } catch {
                if cancelling { await discardPending(model) }
                else if let problem = error as? UnreadableExportJob { unreadable = problem }
                else if pauseReason == nil {
                    if pending != nil {
                        pauseReason = (error as? ExportPaused ?? ExportPaused.forDisk(error))?.message ?? error.localizedDescription
                    } else { model.message = error.localizedDescription }
                }
            }
            model.worker.releaseSession()
            if !model.canWorkInForeground { model.worker.setActive(false) }
            if pending == nil { pauseReason = nil }
            model.status = pauseReason.map { "Export paused. " + $0 } ?? (cancelled ? "Export cancelled. \(outputs.count) saved." :
                "Export finished. \(outputs.count) saved, \(failures.count) failed.")
            model.isExporting = false
            attempt = nil; activeItem = nil; current = nil; cancelling = false; task = nil
            if model.canWorkInForeground, pauseReason == nil, !cancelled || resumePreviewAfterCancel { model.requestPreview() }
        }
    }

    private func restore(_ job: ExportJob, model: AppModel) async throws {
        outputs = []; failures = []; warnings = []
        for item in job.items {
            if let result = try await model.jobStore.outcome(job, item) {
                append(result, item, await model.jobStore.destination(job, item), job: job, model: model)
            }
        }
    }

    private func append(_ result: ExportOutcome, _ item: ExportJob.Item, _ url: URL?, job: ExportJob, model: AppModel) {
        switch result {
        case .saved(let notes):
            if let url {
                outputs.append(url)
                if job.fromEditor, item.asset.id == model.selectedID { model.exportURL = url }
            }
            if !notes.isEmpty {
                let detail = notes.joined(separator: "\n")
                warnings.append(Issue(id: item.asset.id, name: item.asset.name, detail: detail))
                if job.fromEditor { model.message = detail }
            }
        case .failed(let detail):
            failures.append(Issue(id: item.asset.id, name: item.asset.name, detail: detail))
            if job.fromEditor { model.message = detail }
        }
    }

    private func render(_ job: ExportJob, _ item: ExportJob.Item, model: AppModel) async throws -> (URL, [String]) {
        let store = model.jobStore, asset = item.asset
        let input = try await store.input(job, item, sourceRoot: model.library.root)
        let output = try await store.stagedURL(job, item)
        try Task.checkCancellation()
        if let format = job.format.rendered {
            let info = try await model.worker.prepareForExport(asset: asset)
            if asset.isSigmaRAW {
                // Sigma may reuse a resident session. Verify today's bytes even on a sealed-file resume.
                try await store.validateOriginal(job, item, sourceRoot: model.library.root, expectedRevision: info.sourceRevision)
            }
            try Task.checkCancellation()
            guard info.canExportFullResolution else { throw EditStorageError("Full-resolution export is unavailable for this source.") }
            var document = try input.document(for: info)
            if let previous = try await store.snapshot(job, item) {
                guard previous.edits.assetID == asset.id, previous.edits.renderVersion == info.renderVersion else {
                    throw EditStorageError("The export renderer or source changed.")
                }
                // Empty and legacy requests have no saved timestamp. Keep their first validated snapshot's timestamp.
                switch input.content { case .empty, .legacy: document.updatedMs = previous.edits.document.updatedMs; case .current: break }
            }
            guard document.sourceRevision == info.sourceRevision else { throw EditStorageError("The export source changed.") }
            document.recipe = try await model.worker.normalize(document.recipe)
            let valid = try await model.worker.validateForExport(asset: asset, json: document.json)
            let snapshot = NativeEdits(assetID: asset.id, renderVersion: info.renderVersion, document: valid, decoderIdentity: info.decoderIdentity)
            try await store.bind(.init(edits: snapshot, width: info.width, height: info.height), job: job, item: item)
            try Task.checkCancellation()
            if let notes = try await store.verifiedStaged(job, item) { return (output, notes) }
            let token = attempt
            let context = ExportJobContext(id: item.id, directory: output.deletingLastPathComponent(), outputURL: output,
                sourceRevision: info.sourceRevision, decoderIdentity: info.decoderIdentity, renderVersion: info.renderVersion) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.attempt == token, self.activeItem == item.id, self.pauseReason == nil else { return }
                        self.current = "\(item.asset.name): \(progress)"
                    }
                }
            current = "Rendering \(asset.name)…"
            let result = try await model.worker.export(asset: asset, settings: valid.recipe, format: format, options: job.options, job: context)
            try await store.seal(job, item, staged: result.url, warnings: result.warnings)
            return (output, result.warnings)
        }
        guard let format = job.format.original else { throw EditStorageError("Unsupported export format.") }
        try await store.validateOriginal(job, item, sourceRoot: model.library.root)
        if let notes = try await store.verifiedStaged(job, item) { return (output, notes) }
        let notes = try await OriginalConversion.convert(source: asset.sourceURL(in: model.library.root), destination: output,
                                                        format: format, options: job.originalOptions)
        try await store.seal(job, item, staged: output, warnings: notes)
        return (output, notes)
    }

    func pause(reason: String) {
        guard let task, !cancelling, pauseReason == nil else { return }
        pauseReason = reason
        task.cancel()
        owner?.worker.cancel()
    }

    private func discardPending(_ model: AppModel) async {
        do {
            if let pending { try await model.jobStore.discard(pending) }
            pending = nil; pauseReason = nil; cancelled = true
        } catch { pauseReason = error.localizedDescription; model.message = pauseReason }
    }

    func discardUnreadable(_ id: UUID, model: AppModel) {
        guard task == nil, let problem = unreadable, problem.id == id else { return }
        cancelling = true
        task = Task {
            do { try await model.jobStore.discard(problem); model.status = "Interrupted export discarded." }
            catch { model.message = error.localizedDescription }
            unreadable = nil; cancelling = false; task = nil
            do { try await recover(model: model) } catch { model.message = error.localizedDescription }
        }
    }

    func cancel(resumePreview: Bool = false) {
        guard !cancelling else { return }
        resumePreviewAfterCancel = resumePreview
        if let task {
            cancelling = true; task.cancel(); owner?.worker.cancel()
        } else if pending != nil, let model = owner {
            cancelling = true
            task = Task {
                await discardPending(model)
                cancelling = false; task = nil
                model.status = pauseReason ?? "Export cancelled. \(outputs.count) saved."
            }
        }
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
                            Text(batch.pauseReason ?? batch.current ?? (batch.cancelled ? "Cancelled" : "Finished"))
                                .accessibilityIdentifier("export.job.progress")
                        } currentValueLabel: { Text("\(batch.completed) of \(batch.total)") }
                        ExportJobControls(batch: batch, model: model)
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
