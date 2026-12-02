import SwiftUI
import UIKit
import os

@MainActor
final class AppModel: ObservableObject {
    @Published var assets: [ImportedAsset] = []
    @Published private(set) var editedAssetIDs = Set<UUID>()
    @Published var selectedID: UUID?
    @Published var settings = EditSettings()
    @Published var frame: PixelFrame?
    @Published var isRendering = false
    @Published private(set) var isImporting = false
    @Published private(set) var importProgress = ""
    private var importTask: Task<Void, Never>?
    private var incomingDocuments: [URL] = []
    @Published var isExporting = false
    @Published var isBenchmarking = false
    @Published var message: String?
    @Published var exportURL: URL?
    @Published var status = ""
    @Published var asShotTemperature = 6500.0
    @Published private(set) var imageInfo: ImageInfo?
    @Published private(set) var currentEdits: NativeEdits?
    @Published private(set) var isApplyingLook = false
    @Published var isTransferringRecipe = false
    @Published var cropSession: CropSession?
    @Published private(set) var adjustment: AdjustmentSession?
    @Published private(set) var adjustmentPreview: PreviewResult?
    @Published private(set) var adjustmentStatus: String?
    private var adjustmentRequests = LatestRequest<EditSettings>()
    private var adjustmentRecipe: EditSettings?
    private var renderedAdjustmentTicket: UInt64?
    @Published private var activeCropID: UUID?
    var isCropping: Bool { activeCropID != nil }
    @Published private(set) var isPreparingNoise = false
    private var preparedNoise: DenoiseSettings?
    private var renderingNoise: DenoiseSettings?
    let batchExport = BatchExportController()
    var canWorkInForeground: Bool { active }
    @Published private var history = EditHistory()
    var canUndo: Bool { canEdit && history.canUndo }
    var canRedo: Bool { canEdit && history.canRedo }
    private var canEdit: Bool {
        adjustment == nil && currentEdits != nil && selectedSaveError == nil && !selectionLoading && !isImporting && !isExporting && !isTransferringRecipe && !isBenchmarking
    }
    private var selectionRevision: UInt64 = 0
    private var disabledFilm: [String: JSONValue]?
    private var benchmarkCancellationEvents: [String] = []

    let library: AssetLibrary
    let worker: any ImageEngine
    let jobStore: ExportJobStore
    private var requests = LatestRequest<(ImportedAsset, EditSettings)>()
    private var displayedPreviewTicket: UInt64?
    private var pumping = false
    private var active = true
    private var loaded = false
    private var editedIDsChangedDuringScan: Set<UUID>?
    @Published private(set) var selectionLoading = false
    @Published private var recoverableOpenFailure = false
    var canRecoverCopy: Bool { recoverableOpenFailure || selectedSaveError != nil }
    var selectedSaveError: String? { selectedID.flatMap { saveErrors[$0] } }
    private var saveTask: Task<Void, Never>?
    private let edits = EditSaveQueue()
    @Published private var saveErrors: [UUID: String] = [:]

    init(library: AssetLibrary = AssetLibrary(), worker: any ImageEngine = EngineWorker(), jobStore: ExportJobStore = .application) {
        self.jobStore = jobStore
        self.library = library
        self.worker = worker
    }

    var selectedAsset: ImportedAsset? { assets.first { $0.id == selectedID } }

    func start() async {
        guard !loaded else { return }
        loaded = true
        editedIDsChangedDuringScan = []
        defer { editedIDsChangedDuringScan = nil }
        do {
            do { try await batchExport.recover(model: self) } catch { message = error.localizedDescription }
            let stored = try await library.list()
            let known = Set(assets.map(\.id))
            assets.append(contentsOf: stored.filter { !known.contains($0.id) })
            try await library.prepareDocuments()
            if ProcessInfo.processInfo.arguments.contains("--benchmark") {
                await runBenchmark()
                return
            }
            for start in stride(from: 0, to: stored.count, by: 16) {
                let batch = stored[start..<min(start + 16, stored.count)]
                let edited = await library.editedIDs(in: batch).subtracting(editedIDsChangedDuringScan ?? [])
                if !edited.isSubset(of: editedAssetIDs) { editedAssetIDs.formUnion(edited) }
                await Task.yield()
            }
        } catch { message = error.localizedDescription }
    }

    func select(_ id: UUID?) {
        guard !isExporting, !isTransferringRecipe, !isBenchmarking,
              selectedID != id || frame == nil else { return }
        clearCrop()
        clearAdjustment()
        if selectedID != id { history = EditHistory() }
        flushEdits()
        selectedID = id
        selectionRevision &+= 1
        let selection = selectionRevision
        frame = nil
        exportURL = nil
        settings = EditSettings()
        imageInfo = nil
        currentEdits = nil
        recoverableOpenFailure = false
        disabledFilm = nil
        preparedNoise = nil
        requests.cancel()
        worker.cancel()
        guard let asset = selectedAsset else {
            selectionLoading = false
            worker.releaseSession()
            return
        }
        selectionLoading = true
        status = "Opening \(asset.name)…"
        Task {
            defer { if selectionRevision == selection { selectionLoading = false } }
            var recoverable = false
            do {
                await savePendingEdits()
                guard selectionRevision == selection else { return }
                guard edits.pending[asset.id] == nil else {
                    recoverable = true
                    throw EditStorageError("There are unsaved edits in conflict with the stored recipe. Neither has been replaced.")
                }
                let loaded: LoadedEdits
                do { loaded = try await library.loadEdits(asset) }
                catch { recoverable = true; updateEditedID(asset.id, edited: false); throw error }
                let metadata = try await worker.prepare(asset: asset)
                guard selectionRevision == selection else { return }
                recoverable = loaded.data != nil
                var document = try loaded.document(for: metadata)
                document.recipe = try await worker.normalize(document.recipe)
                let validated = try await worker.validateDocument(asset: asset, json: document.json, previous: nil)
                guard selectionRevision == selection, selectedID == asset.id, edits.pending[asset.id] == nil else { return }
                let snapshot = NativeEdits(assetID: asset.id, renderVersion: metadata.renderVersion, document: validated,
                                           decoderIdentity: metadata.decoderIdentity, sourceDefaults: metadata.defaultRecipe)
                // Only a successful legacy migration writes on open. Viewing a current recipe must not rewrite it.
                let migrating: Bool
                if case .legacy = loaded.content { migrating = true } else { migrating = false }
                let edited = try await library.acceptEdits(snapshot, asset: asset, replacing: loaded.data, persist: migrating)
                updateEditedID(asset.id, edited: edited)
                guard selectionRevision == selection else { return }
                imageInfo = metadata
                preparedNoise = DenoiseSettings(recipe: metadata.defaultRecipe)
                asShotTemperature = metadata.asShotTemperature
                currentEdits = snapshot
                settings = validated.recipe
                selectionLoading = false
                requestPreview()
            } catch is CancellationError {
                guard selectionRevision == selection else { return }
                status = "Opening paused. Tap Reload to continue."
            } catch {
                guard selectionRevision == selection else { return }
                recoverableOpenFailure = recoverable
                if recoverable && edits.pending[asset.id] == nil { updateEditedID(asset.id, edited: false) }
                status = "Could not open this image. The original and saved edits are unchanged."
                message = error.localizedDescription
            }
        }
    }

    static func canPrepare(_ recipe: EditSettings, required: UInt64?, available: UInt64) -> Bool {
        guard recipe.fields["x3iSource"] == .string("merge") else { return true }
        return required.map { available >= $0 } ?? false
    }

    func recoverAsNewCopy() {
        guard canRecoverCopy, let asset = selectedAsset else { return }
        runImport {
            let pending = self.edits.pending[asset.id]?.1
            let copy = try await self.library.duplicateOriginal(asset)
            self.assets.insert(copy, at: 0)
            if let pending {
                do {
                    var document = pending.document
                    document.recipe = try await self.worker.normalize(document.recipe)
                    document = try await self.worker.validateDocument(asset: copy, json: document.json, previous: nil)
                    let recovered = NativeEdits(assetID: copy.id, renderVersion: pending.renderVersion,
                                                document: document, decoderIdentity: pending.decoderIdentity,
                                                sourceDefaults: pending.sourceDefaults)
                    let edited = try await self.library.acceptEdits(recovered, asset: copy, replacing: nil)
                    self.updateEditedID(copy.id, edited: edited)
                } catch {
                    throw EditStorageError("The original was copied, but its pending edits could not be recovered. They remain in memory. \(error.localizedDescription)")
                }
                if self.edits.pending[asset.id]?.1 == pending {
                    self.edits.pending[asset.id] = nil
                    self.saveErrors[asset.id] = nil
                }
            }
            self.select(copy.id)
        }
    }

    func hasPendingEdits(for id: UUID) -> Bool { edits.saving || edits.pending[id] != nil }

    func retrySave() {
        guard let id = selectedID, saveErrors[id] != nil else { return }
        Task {
            await savePendingEdits()
            if id == selectedID, saveErrors[id] == nil, currentEdits == nil { select(id) }
        }
    }

    func discardUnsavedEdits() {
        guard let id = selectedID, saveErrors[id] != nil, !isImporting else { return }
        guard !edits.saving else { message = "Wait for the current save to finish, then try again."; return }
        edits.pending[id] = nil
        saveErrors[id] = nil
        history = EditHistory()
        frame = nil
        select(id)
    }

    func changeSettings(_ update: (inout EditSettings) -> Void) {
        guard canEdit else { return }
        var changed = settings
        update(&changed)
        commitSettings(changed)
    }

    private func commitSettings(_ changed: EditSettings, preview: PreviewResult? = nil) {
        guard canEdit, changed.fields != settings.fields else { return }
        history.record(settings)
        applySettings(preview?.recipe ?? changed, preview: preview)
    }

    func groupSliderEdits(_ editing: Bool) { history.groupSliderEdits(editing) }

    func undoEdit() {
        guard canUndo, let previous = history.undo(current: settings) else { return }
        applySettings(previous)
    }

    func redoEdit() {
        guard canRedo, let next = history.redo(current: settings) else { return }
        applySettings(next)
    }

    private func applySettings(_ value: EditSettings, preview: PreviewResult? = nil) {
        guard let asset = selectedAsset, var snapshot = currentEdits else { return }
        if settings.fields["x3iSource"] != value.fields["x3iSource"] { worker.cancel() }
        settings = value
        snapshot.document.setRecipe(value)
        currentEdits = snapshot
        edits.pending[asset.id] = (asset, snapshot)
        saveTask?.cancel()
        saveTask = Task {
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            await savePendingEdits()
        }
        if let preview {
            requests.cancel()
            display(preview)
        } else { requestPreview() }
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        if !value {
            if adjustment?.kind == .neutral { clearAdjustment() } else { adjustmentRequests.cancel() }
            flushEdits()
            requests.cancel()
            if !isExporting && !isBenchmarking { worker.setActive(false) }
            status = "Paused while the app is inactive."
        } else {
            worker.setActive(true)
            if !isBenchmarking && !isExporting && !isTransferringRecipe && batchExport.pending == nil {
                if currentEdits == nil, selectedID != nil { select(selectedID) }
                else {
                    if let adjustmentRecipe { adjustmentRequests.submit(adjustmentRecipe) }
                    requestPreview()
                }
            }
        }
    }

    func enterBackground() {
        batchExport.pause(reason: "The app entered the background.")
        cancelImport()
        if isBenchmarking { benchmarkCancellationEvents.append("background") }
        setActive(false)
        flushEdits()
        requests.cancel()
        worker.setActive(false)
    }

    func memoryWarning() {
        batchExport.pause(reason: "iOS requested more memory.")
        if isBenchmarking { benchmarkCancellationEvents.append("memoryWarning") }
        clearCrop()
        clearAdjustment()
        requests.cancel()
        worker.releaseSession()
        frame = nil
        status = "Image memory released. Tap Reload to continue."
    }

    func requestPreview() {
        guard let asset = selectedAsset, !selectionLoading, currentEdits != nil else { return }
        if frame == nil, settings.fields["x3iSource"] == .string("merge"),
           !Self.canPrepare(settings, required: imageInfo?.sfdRequiredBytes, available: UInt64(os_proc_available_memory())) {
            requests.cancel()
            status = "The SFD merge needs more memory. Choose Use middle exposure to edit."
            return
        }
        requests.submit((asset, settings))
        startPreviewPump()
    }

    private func startPreviewPump() {
        guard active, !isExporting, !isBenchmarking, !isTransferringRecipe, !isCropping else { return }
        guard !pumping else { return }
        pumping = true
        Task { await drainPreviews() }
    }

    private func drainPreviews() async {
        isRendering = true
        defer { pumping = false; isRendering = false; isPreparingNoise = false; renderingNoise = nil }
        while active, !isExporting, !isBenchmarking, !isTransferringRecipe, !isCropping {
            guard let (revision, request) = requests.take() else {
                guard let session = adjustment, let (ticket, recipe) = adjustmentRequests.take() else { break }
                await renderAdjustment(session, recipe: recipe, ticket: ticket)
                continue
            }
            renderingNoise = DenoiseSettings(recipe: request.1)
            isPreparingNoise = renderingNoise != preparedNoise
            status = isPreparingNoise ? "Applying noise reduction…" : "Rendering…"
            do {
                let result = try await worker.render(asset: request.0, settings: request.1)
                if selectedID == request.0.id { preparedNoise = DenoiseSettings(recipe: result.recipe) }
                guard active, requests.revision == revision, selectedID == request.0.id else { continue }
                display(result)
            } catch is CancellationError {
                if isPreparingNoise { preparedNoise = nil }
                continue
            } catch {
                guard active, requests.revision == revision, selectedID == request.0.id else { continue }
                if request.1.fields["x3iSource"] == .string("merge"),
                   !Self.canPrepare(request.1, required: imageInfo?.sfdRequiredBytes, available: UInt64(os_proc_available_memory())) {
                    frame = nil
                    status = error.localizedDescription
                } else {
                    status = "Could not render this image."
                    message = error.localizedDescription
                }
            }
        }
    }

    private func display(_ result: PreviewResult) {
        displayedPreviewTicket = requests.revision
        frame = result.frame
        settings = result.recipe
        currentEdits?.document.recipe = result.recipe
        asShotTemperature = result.asShotTemperature
        status = "\(result.frame.width) × \(result.frame.height) preview · \(Int(result.renderMilliseconds)) ms render"
    }

    private func detailRecipe(for frameID: UUID) -> EditSettings? {
        guard active, !selectionLoading, !isBenchmarking, !isExporting, !isTransferringRecipe, !isImporting,
              !isApplyingLook, !isCropping, currentEdits != nil, selectedSaveError == nil else { return nil }
        if let adjustment {
            guard adjustment.kind != .neutral, adjustment.isCurrent(in: self) else { return nil }
            if adjustmentRecipe != nil {
                guard renderedAdjustmentTicket == adjustmentRequests.revision,
                      let preview = adjustmentPreview, preview.frame.id == frameID else { return nil }
                return preview.recipe
            }
        }
        guard frame?.id == frameID, displayedPreviewTicket == requests.revision else { return nil }
        return settings
    }

    func detailProvider(for frameID: UUID) -> PixelDetailProvider? {
        guard let recipe = detailRecipe(for: frameID), let asset = selectedAsset, let info = imageInfo else { return nil }
        let selection = selectionRevision, draft = adjustment?.id
        return { [weak self] region, maxEdge in
            guard let self else { return nil }
            @MainActor func current() -> Bool {
                !Task.isCancelled && selectionRevision == selection && adjustment?.id == draft && detailRecipe(for: frameID) == recipe
            }
            guard current() else { return nil }
            // A tile is display-only. It never becomes the saved recipe, base preview, histogram, or undo state.
            let detail = try? await worker.renderDetail(asset: asset, settings: recipe, source: info, region: region, maxEdge: maxEdge)
            return current() ? detail : nil
        }
    }

    var canBeginAdjustment: Bool { canEdit && canStartBatchExport && frame != nil }

    func beginAdjustment(_ kind: AdjustmentSession.Kind) {
        guard canBeginAdjustment, let asset = selectedAsset, let snapshot = currentEdits,
              kind != .film || settings.film != nil else { return }
        let session = AdjustmentSession(kind: kind, asset: asset, snapshot: snapshot)
        guard session.matches(snapshot, selectedID: selectedID) else { return }
        adjustment = session
        // The neutral sampler needs the normalized recipe and its exact fitted frame, even before a control moves.
        if kind == .neutral { previewAdjustment(session) { _ in } }
    }

    func previewAdjustment(_ session: AdjustmentSession, change: (inout EditSettings) -> Void) {
        guard session.isCurrent(in: self) else { return }
        var recipe = session.snapshot.document.recipe
        change(&recipe)
        adjustmentRecipe = recipe
        adjustmentRequests.submit(recipe)
        adjustmentStatus = "Rendering draft…"
        startPreviewPump()
    }

    private func renderAdjustment(_ session: AdjustmentSession, recipe: EditSettings, ticket: UInt64) async {
        func current() -> Bool { session.isCurrent(in: self) && adjustmentRequests.revision == ticket }
        guard current() else { return }
        do {
            let result = try await worker.render(asset: session.asset, settings: recipe)
            guard current() else { return }
            guard result.sourceRevision == session.snapshot.document.sourceRevision, result.renderVersion == session.snapshot.renderVersion else {
                endAdjustment(session)
                message = "The source changed. Reopen this photo before editing it."
                return
            }
            // Never publish a draft to settings, the committed frame, history, or the save queue.
            adjustmentPreview = result
            renderedAdjustmentTicket = ticket
            adjustmentStatus = session.kind == .neutral ? "Choose a neutral midtone." : "Unsaved draft · \(Int(result.renderMilliseconds)) ms render"
        } catch {
            guard current() else { return }
            adjustmentPreview = nil
            adjustmentStatus = "Draft preview unavailable: \(error.localizedDescription)"
        }
    }

    func applyAdjustment(_ session: AdjustmentSession, change: (inout EditSettings) -> Void) {
        guard session.isCurrent(in: self) else { return }
        var committed = settings
        change(&committed)
        // Use already-rendered pixels only for this exact input, never an earlier slider value.
        let preview = renderedAdjustmentTicket == adjustmentRequests.revision && committed.fields == adjustmentRecipe?.fields ? adjustmentPreview : nil
        clearAdjustment()
        commitSettings(committed, preview: preview)
    }

    func endAdjustment(_ session: AdjustmentSession) {
        if adjustment?.id == session.id { clearAdjustment() }
    }

    private func clearAdjustment() {
        guard adjustment != nil else { return }
        adjustmentRequests.cancel()
        adjustment = nil
        adjustmentPreview = nil
        adjustmentStatus = nil
        adjustmentRecipe = nil
        renderedAdjustmentTicket = nil
    }

    func openDocument(_ url: URL) {
        guard ImageSourceTypes.supports(url) else {
            message = "This file format is not supported."
            return
        }
        guard adjustment == nil, !isExporting, !isTransferringRecipe, !isBenchmarking else {
            message = "Finish the current edit or operation, then open the image again."
            return
        }
        incomingDocuments.append(url)
        importIncomingDocuments()
    }

    private func importIncomingDocuments() {
        guard !isImporting, !incomingDocuments.isEmpty else { return }
        let urls = incomingDocuments
        incomingDocuments.removeAll()
        importFiles(urls)
    }

    func importFiles(_ urls: [URL]) {
        importItems(urls, name: { $0.lastPathComponent }, copy: { try await $1.importFile($0) })
    }

    func importItems<Item>(_ items: [Item], name: @escaping (Item) -> String,
                           copy: @escaping (Item, AssetLibrary) async throws -> ImportedAsset) {
        guard !items.isEmpty else { return }
        runImport { await self.copyImportItems(items, name: name, copy: copy) }
    }

    func runImport(_ operation: @escaping @MainActor () async throws -> Void) {
        guard adjustment == nil, !isImporting, !isExporting, !isTransferringRecipe, !isBenchmarking else { return }
        isImporting = true
        importProgress = "Preparing import…"
        importTask = Task {
            defer {
                isImporting = false
                importProgress = ""
                importTask = nil
                importIncomingDocuments()
            }
            do { try await operation() }
            catch is CancellationError { }
            catch { message = error.localizedDescription }
        }
    }

    func copyImportItems<Item>(_ items: [Item], name: @escaping (Item) -> String,
                               copy: @escaping (Item, AssetLibrary) async throws -> ImportedAsset) async {
        var first: UUID?
        var failures: [String] = []
        var failureCount = 0
        var known = Set(assets.map(\.id))
        for (offset, item) in items.enumerated() {
            guard !Task.isCancelled else { break }
            importProgress = "Importing \(offset + 1) of \(items.count)"
            do {
                let interval = AppMetrics.signposter.beginInterval("Import")
                defer { AppMetrics.signposter.endInterval("Import", interval) }
                let asset = try await copy(item, library)
                // The initial library list may have arrived while a Photos original was resolving.
                if known.count != assets.count { known = Set(assets.map(\.id)) }
                if known.insert(asset.id).inserted { assets.insert(asset, at: 0) }
                first = first ?? asset.id
            } catch is CancellationError { break }
            catch {
                failureCount += 1
                if failures.count < 5 { failures.append("\(name(item)): \(error.localizedDescription)") }
            }
        }
        if let first, !Task.isCancelled { select(first) }
        if failureCount > failures.count { failures.append("And \(failureCount - failures.count) more.") }
        if !failures.isEmpty { message = failures.joined(separator: "\n") }
    }

    func cancelImport() {
        incomingDocuments.removeAll()
        importTask?.cancel()
    }

    func prepareForBatchExport() async -> Set<UUID> {
        requests.cancel()
        worker.cancel()
        saveTask?.cancel()
        await savePendingEdits()
        if isExporting { frame = nil }
        return Set(edits.pending.keys)
    }

    func export(_ format: ExportFormat = .jpeg) {
        if format != .dng {
            guard let asset = selectedAsset, selectedSaveError == nil, canStartBatchExport else { return }
            exportURL = nil
            batchExport.start(model: self, assets: [asset], format: format == .jpeg ? .jpeg : .tiff,
                              options: RenderExportOptions(), fromEditor: true)
            return
        }
        exportResult(format.title) { asset, recipe in
            try await self.worker.export(asset: asset, settings: recipe, format: format)
        }
    }

    func exportPreviewJPEG() {
        guard let info = imageInfo, info.isProxy else { return }
        exportResult("preview JPEG") { asset, recipe in
            try await self.worker.exportPreview(asset: asset, settings: recipe, source: info)
        }
    }

    private func exportResult(_ title: String, work: @escaping (ImportedAsset, EditSettings) async throws -> ExportResult) {
        guard let asset = selectedAsset, canEdit, !isImporting, active else { return }
        let snapshot = settings
        flushEdits()
        requests.cancel()
        worker.cancel()
        isExporting = true
        exportURL = nil
        status = "Exporting \(title)…"
        Task {
            do {
                let result = try await work(asset, snapshot)
                exportURL = result.url
                status = "Saved \(title) to Documents/Exports."
                if !result.warnings.isEmpty { message = result.warnings.joined(separator: "\n") }
            } catch is CancellationError {
                status = "Export cancelled."
            } catch { message = error.localizedDescription; status = "Export failed." }
            isExporting = false
            if active { requestPreview() }
            else { worker.setActive(false) }
        }
    }

    func resetEdits() {
        guard let defaults = imageInfo?.defaultRecipe else { return }
        disabledFilm = nil
        changeSettings { $0 = defaults }
    }

    func rotate(_ quarterTurns: Int) {
        changeSettings { recipe in
            recipe.fields["rotation"] = .integer(Int64((Int(recipe["rotation"]) + quarterTurns + 4) % 4))
        }
    }

    func beginCrop() {
        guard canStartBatchExport, canEdit, let asset = selectedAsset, let info = imageInfo,
              info.width > 0, info.height > 0, let revision = currentEdits?.document.revision,
              CropDraft(recipe: settings).isValid else { return }
        requests.cancel()
        if !edits.saving { worker.cancel() }
        let session = CropSession(asset: asset, recipe: settings, cameraCrop: CropRect(recipe: info.defaultRecipe),
                                  imageSize: CGSize(width: info.width, height: info.height), selection: selectionRevision, revision: revision)
        activeCropID = session.id
        cropSession = session
    }

    func cropPreview(_ session: CropSession, draft: CropDraft) async throws -> PixelFrame {
        try Task.checkCancellation()
        guard active, canEdit, !isApplyingLook, session.selection == selectionRevision, session.isCurrent(in: self),
              draft.isValid else { throw CancellationError() }
        // Supersede an old crop render, but never cancel another asset's save validation on the shared worker.
        if session.rendering != nil, !edits.saving { worker.cancel() }
        let ticket = UUID()
        session.rendering = ticket
        defer { if session.rendering == ticket { session.rendering = nil } }
        var recipe = session.recipe
        draft.apply(to: &recipe)
        let result = try await withTaskCancellationHandler {
            try await worker.render(asset: session.asset, settings: recipe)
        } onCancel: {
            Task { @MainActor in
                guard session.rendering == ticket, session.selection == self.selectionRevision, session.isCurrent(in: self),
                      self.active, self.canEdit, !self.isApplyingLook, !self.edits.saving else { return }
                self.worker.cancel()
            }
        }
        try Task.checkCancellation()
        guard session.rendering == ticket, active, canEdit, !isApplyingLook,
              session.selection == selectionRevision, session.isCurrent(in: self) else { throw CancellationError() }
        guard result.sourceRevision == imageInfo?.sourceRevision, result.renderVersion == imageInfo?.renderVersion else {
            throw EditStorageError("The source changed. Reopen this image before cropping.")
        }
        return result.frame
    }

    func applyCrop(_ draft: CropDraft, session: CropSession) -> Bool {
        guard active, canEdit, !isApplyingLook, session.selection == selectionRevision, session.isCurrent(in: self), draft.isValid else { return false }
        changeSettings { draft.apply(to: &$0) }
        return true
    }

    func endCrop(_ session: CropSession) {
        // SwiftUI may already have cleared the presentation item when onDisappear runs.
        guard activeCropID == session.id else { return }
        if session.selection == selectionRevision, selectedID == session.asset.id, canEdit, !isApplyingLook, !edits.saving { worker.cancel() }
        clearCrop()
        if active { requestPreview() }
    }

    private func clearCrop() {
        guard isCropping else { return }
        activeCropID = nil
        cropSession = nil
    }

    func applyDenoise(_ noise: DenoiseSettings) {
        guard selectedAsset?.isSigmaRAW == true else { return }
        if isPreparingNoise, renderingNoise != noise { worker.cancel() }
        changeSettings { noise.apply(to: &$0) }
    }

    func setFilmEnabled(_ enabled: Bool) {
        if enabled {
            guard let film = disabledFilm ?? imageInfo?.catalog.defaultFilm,
                  let index = film["film"]?.number.map(Int.init),
                  let stock = imageInfo?.catalog.films.first(where: { $0.index == index }) else { return }
            let filter = settings.fields["monochrome"]?.object?["filter"] ?? .string("neutral")
            let filmFilters: [JSONValue] = ["neutral", "yellow", "orange", "red", "green"].map(JSONValue.string)
            changeSettings {
                $0.film = film
                $0.fields["cameraProfile"] = .null
                $0.fields["rawColor"] = .null
                $0.fields["monochrome"] = stock.monochrome == true
                    ? .object(["filter": filmFilters.contains(filter) ? filter : .string("neutral")]) : .null
            }
        } else {
            disabledFilm = settings.film
            changeSettings {
                $0.film = nil
                if selectedAsset?.isSigmaRAW == false { $0.fields["monochrome"] = .null }
            }
        }
    }

    func selectFilm(_ index: Int) {
        guard let stock = imageInfo?.catalog.films.first(where: { $0.index == index }) else { return }
        applyLook(stock.key)
    }

    func selectCameraProfile(_ id: String) {
        guard selectedAsset?.isSigmaRAW == true else { return }
        guard imageInfo?.cameraProfiles.contains(where: { $0.id == id }) == true else { return }
        applyLook(id)
    }

    private func applyLook(_ id: String) {
        guard !isApplyingLook, !isExporting, !isTransferringRecipe, !isBenchmarking, !selectionLoading,
              let revision = currentEdits?.document.revision else { return }
        let selection = selectionRevision
        let original = settings
        let source = selectedAsset
        let sourceDocument = currentEdits?.document
        isApplyingLook = true
        Task {
            defer { isApplyingLook = false }
            do {
                if let source, !source.isSigmaRAW, var document = sourceDocument {
                    document.recipe = try await worker.normalize(original)
                    _ = try await worker.validateDocument(asset: source, json: document.json, previous: nil)
                }
                let applied = try await worker.applyLook(id, to: original)
                if let source, !source.isSigmaRAW, var document = sourceDocument {
                    document.recipe = applied
                    _ = try await worker.validateDocument(asset: source, json: document.json, previous: nil)
                }
                guard selectionRevision == selection, currentEdits?.document.revision == revision else { return }
                if let film = original.film { disabledFilm = film }
                changeSettings { $0 = applied }
            } catch {
                if selectionRevision == selection { message = error.localizedDescription }
            }
        }
    }

    func importSidecar(_ url: URL) {
        guard let asset = selectedAsset, let snapshot = currentEdits, canEdit, !isImporting else { return }
        guard asset.isSigmaRAW else { message = "Desktop sidecars require a Sigma RAW original."; return }
        requests.cancel()
        worker.cancel()
        isTransferringRecipe = true
        status = "Validating desktop sidecar…"
        Task {
            defer { isTransferringRecipe = false; if active { requestPreview() } }
            do {
                await savePendingEdits()
                guard edits.pending[asset.id] == nil else { throw EditStorageError("The current edits could not be saved.") }
                let json = try await library.readSidecar(url)
                let validated = try await worker.validateDocument(asset: asset, json: json, previous: nil)
                guard Self.canPrepare(validated.recipe, required: imageInfo?.sfdRequiredBytes, available: UInt64(os_proc_available_memory())) else {
                    throw EditStorageError("There is not enough available app memory for this sidecar’s SFD merge.")
                }
                let document = try snapshot.document.replacing(with: validated)
                guard selectedID == asset.id else { return }
                let imported = NativeEdits(assetID: asset.id, renderVersion: snapshot.renderVersion, document: document,
                                           sourceDefaults: snapshot.sourceDefaults)
                let edited = try await library.saveEdits(imported, asset: asset)
                updateEditedID(asset.id, edited: edited)
                history.record(settings)
                currentEdits = imported
                settings = document.recipe
                disabledFilm = nil
                edits.pending.removeValue(forKey: asset.id)
                status = "Desktop edits imported."
            } catch {
                message = "The sidecar was not imported. Existing edits are unchanged. \(error.localizedDescription)"
            }
        }
    }

    func exportSidecar() {
        guard let asset = selectedAsset, let snapshot = currentEdits, !isTransferringRecipe else { return }
        guard asset.isSigmaRAW else { message = "Desktop sidecars require a Sigma RAW original."; return }
        requests.cancel()
        worker.cancel()
        isTransferringRecipe = true
        Task {
            defer { isTransferringRecipe = false; if active { requestPreview() } }
            do {
                await savePendingEdits()
                exportURL = try await worker.exportSidecar(asset: asset, document: snapshot.document)
                status = "Desktop sidecar saved to Documents/Exports."
            } catch { message = error.localizedDescription }
        }
    }

    private func flushEdits() {
        saveTask?.cancel()
        guard !edits.pending.isEmpty || edits.saving else { return }
        var background = UIBackgroundTaskIdentifier.invalid
        let endBackground: @MainActor @Sendable () -> Void = {
            guard background != .invalid else { return }
            let identifier = background
            background = .invalid
            UIApplication.shared.endBackgroundTask(identifier)
        }
        background = UIApplication.shared.beginBackgroundTask(withName: "Save edits", expirationHandler: endBackground)
        Task {
            await savePendingEdits()
            endBackground()
        }
    }

    private func savePendingEdits() async {
        await edits.save(using: { pending, asset in
            var normalized = pending
            normalized.document.recipe = try await self.worker.normalize(pending.document.recipe)
            if !asset.isSigmaRAW {
                if self.isExporting && self.active {
                    normalized.document = try await self.worker.validateForExport(asset: asset, json: normalized.document.json)
                } else {
                    normalized.document = try await self.worker.validateDocument(asset: asset, json: normalized.document.json, previous: nil)
                }
            }
            let edited = try await self.library.saveEdits(normalized, asset: asset)
            self.updateEditedID(asset.id, edited: edited)
            if self.saveErrors[asset.id] != nil { self.saveErrors[asset.id] = nil }
        }, onError: { error, asset in self.showSaveError(error, asset: asset) })
    }

    func updateEditedID(_ id: UUID, edited: Bool) {
        editedIDsChangedDuringScan?.insert(id)
        guard edited != editedAssetIDs.contains(id) else { return }
        if edited { editedAssetIDs.insert(id) } else { editedAssetIDs.remove(id) }
    }

    private func showSaveError(_ error: Error, asset: ImportedAsset) {
        let first = saveErrors[asset.id] == nil
        if adjustment?.asset.id == asset.id { clearAdjustment() }
        saveErrors[asset.id] = error.localizedDescription
        if first { message = "Edits for \(asset.name) could not be saved. Your current edits remain in memory. \(error.localizedDescription)" }
    }

    private func runBenchmark() async {
        benchmarkCancellationEvents = []
        isBenchmarking = true
        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled }
        let sampler = MemorySampler()
        sampler.start()
        var report: [String: Any] = ["schemaVersion": 1, "startedAt": ISO8601DateFormatter().string(from: Date()),
                                     "device": UIDevice.current.model, "systemVersion": UIDevice.current.systemVersion,
                                     "previewMaxEdge": 1536, "filmEnabled": false,
                                     "memorySampleIntervalMilliseconds": 50,
                                     "timingScope": "Pipeline wall time; UI latency is not measured"]
        do {
            let fixture = try await library.benchmarkFixture(arguments: ProcessInfo.processInfo.arguments)
            report["fixture"] = fixture.lastPathComponent
            let start = ContinuousClock.now
            let asset = try await library.importFile(fixture)
            report["importMilliseconds"] = start.millisecondsToNow
            assets.insert(asset, at: 0)
            selectedID = asset.id
            report["memoryAfterImportBytes"] = MemorySampler.footprint()
            status = "Benchmark: preparing and rendering…"
            let metadata = try await worker.prepare(asset: asset)
            imageInfo = metadata
            settings = metadata.defaultRecipe
            asShotTemperature = metadata.asShotTemperature
            let document = RecipeDocument(sourceRevision: metadata.sourceRevision, recipe: settings)
            let snapshot = NativeEdits(assetID: asset.id, renderVersion: metadata.renderVersion, document: document,
                                       sourceDefaults: metadata.defaultRecipe)
            try await library.acceptEdits(snapshot, asset: asset, replacing: nil, persist: false)
            currentEdits = snapshot
            let result = try await worker.render(asset: asset, settings: settings)
            frame = result.frame
            report["prepareMilliseconds"] = metadata.prepareMilliseconds
            report["renderMilliseconds"] = result.renderMilliseconds
            report["sourceRevision"] = result.sourceRevision
            report["renderVersion"] = result.renderVersion
            report["previewWidth"] = result.frame.width
            report["previewHeight"] = result.frame.height
            report["memoryAfterRenderBytes"] = MemorySampler.footprint()
            // Measure color before exports increase memory pressure.
            status = "Benchmark: HSL and color grading…"
            var colorRecipe = settings
            if colorRecipe.hasMonochromeColorSource {
                colorRecipe.fields["cameraProfile"] = .string("Standard")
                colorRecipe.fields["monochrome"] = .null
            }
            var hsl = HSLDraft(recipe: colorRecipe)
            hsl.bands[HSLBand.red.rawValue].hue = 20
            hsl.bands[HSLBand.blue.rawValue].saturation = 30
            hsl.bands[HSLBand.green.rawValue].luminance = 15
            hsl.apply(to: &colorRecipe)
            var grading = GradingDraft(recipe: colorRecipe)
            grading.wheels[.shadows]?.setHue(220)
            grading.wheels[.shadows]?.setStrength(15)
            grading.wheels[.highlights]?.setHue(40)
            grading.wheels[.highlights]?.setStrength(10)
            grading.blending = 65; grading.balance = -10
            grading.apply(to: &colorRecipe)
            let colorStart = ContinuousClock.now
            let color = try await worker.render(asset: asset, settings: colorRecipe)
            report["colorRenderMilliseconds"] = colorStart.millisecondsToNow
            report["colorRenderTimingScope"] = "Recipe normalization and preview render wall time; source-default denoise unchanged"
            report["colorRecipeJSON"] = color.recipe.canonicalJSON
            report["colorPreviewWidth"] = color.frame.width
            report["colorPreviewHeight"] = color.frame.height
            report["memoryAfterColorBytes"] = MemorySampler.footprint()
            status = "Benchmark: advanced film, grain and halation…"
            var advancedFilmRecipe = settings
            if advancedFilmRecipe.hasMonochromeColorSource {
                advancedFilmRecipe.fields["cameraProfile"] = .string("Standard")
                advancedFilmRecipe.fields["monochrome"] = .null
            }
            advancedFilmRecipe.film = metadata.catalog.defaultFilm
            var advancedFilm = FilmDraft(recipe: advancedFilmRecipe, defaults: metadata.catalog.defaultFilm)
            advancedFilm.set("evFilm", .number(0.5))
            advancedFilm.set("evPaper", .number(-0.25))
            advancedFilm.set("couplers", .number(0.4))
            advancedFilm.set("gammaFilm", .number(1.05))
            advancedFilm.set("gammaPaper", .number(0.95))
            advancedFilm.set("tuneM", .number(0.03))
            advancedFilm.set("tuneY", .number(-0.04))
            advancedFilm.set("grain", .bool(true))
            advancedFilm.setGrainBase(6, monochrome: false)
            advancedFilm.set("halation", .bool(true))
            advancedFilm.set("halationAmount", .number(1.2), group: "halationParams")
            advancedFilm.set("boostEv", .number(0.5), group: "halationParams")
            advancedFilm.apply(to: &advancedFilmRecipe)
            let advancedFilmStart = ContinuousClock.now
            let advanced = try await worker.render(asset: asset, settings: advancedFilmRecipe)
            report["advancedFilmRenderMilliseconds"] = advancedFilmStart.millisecondsToNow
            report["advancedFilmRenderTimingScope"] = "Recipe normalization and preview render wall time; source-default denoise unchanged"
            report["advancedFilmRecipeJSON"] = advanced.recipe.canonicalJSON
            report["advancedFilmPreviewWidth"] = advanced.frame.width
            report["advancedFilmPreviewHeight"] = advanced.frame.height
            report["memoryAfterAdvancedFilmBytes"] = MemorySampler.footprint()
            status = "Benchmark: exporting…"
            for format in ExportFormat.allCases {
                let exported = try await worker.export(asset: asset, settings: settings, format: format)
                exportURL = exported.url
                report["\(format.rawValue)ExportMilliseconds"] = exported.milliseconds
                report["\(format.rawValue)ExportFilename"] = exported.url.lastPathComponent
                report["\(format.rawValue)Warnings"] = exported.warnings
                if format == .jpeg {
                    report["exportMilliseconds"] = exported.milliseconds
                    report["exportFilename"] = exported.url.lastPathComponent
                    report["availableMemoryBeforeExportBytes"] = exported.availableMemoryBefore
                    report["memoryAfterExportBytes"] = MemorySampler.footprint()
                }
            }
            let sidecarStart = ContinuousClock.now
            let sidecar = try await worker.exportSidecar(asset: asset, document: document)
            let sidecarJSON = try await library.readSidecar(sidecar)
            let roundTrip = try await worker.validateDocument(asset: asset, json: sidecarJSON, previous: document)
            report["sidecarRoundTripMilliseconds"] = sidecarStart.millisecondsToNow
            report["sidecarFilename"] = sidecar.deletingLastPathComponent().lastPathComponent + "/" + sidecar.lastPathComponent
            report["sidecarRoundTripMatches"] = roundTrip.recipe.canonicalJSON == settings.canonicalJSON
            guard roundTrip.recipe.canonicalJSON == settings.canonicalJSON else {
                throw EditStorageError("The sidecar round trip changed the canonical recipe.")
            }
            var filmRecipe = settings
            filmRecipe.film = metadata.catalog.defaultFilm
            let film = try await worker.render(asset: asset, settings: filmRecipe)
            report["filmRenderMilliseconds"] = film.renderMilliseconds
            report["filmStockIndex"] = film.recipe.filmStock
            report["filmStockKey"] = metadata.catalog.films.first { $0.index == film.recipe.filmStock }?.key
            report["filmRecipeJSON"] = film.recipe.canonicalJSON
            report["memoryAfterFilmBytes"] = MemorySampler.footprint()
            status = "Benchmark: crop, rotation, curves and noise reduction…"
            var editingRecipe = settings
            editingRecipe.fields["crop"] = CropRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8).json
            editingRecipe.fields["rotation"] = .integer(1)
            var curve = CurveDraft(recipe: editingRecipe)
            _ = curve.add(channel: .master, point: CurvePoint(x: 0.5, y: 0.6))
            curve.apply(to: &editingRecipe)
            var noise = DenoiseSettings(recipe: editingRecipe)
            noise.intensity = 6
            noise.apply(to: &editingRecipe)
            let editingStart = ContinuousClock.now
            let editing = try await worker.render(asset: asset, settings: editingRecipe)
            report["editingRenderMilliseconds"] = editingStart.millisecondsToNow
            report["editingRenderTimingScope"] = "Recipe normalization, RAW reprepare and preview render wall time"
            report["editingRecipeJSON"] = editing.recipe.canonicalJSON
            report["editingPreviewWidth"] = editing.frame.width
            report["editingPreviewHeight"] = editing.frame.height
            report["memoryAfterEditingBytes"] = MemorySampler.footprint()
            report["status"] = "ok"
            status = "Benchmark complete. See Documents/Benchmarks/report.json."
        } catch {
            report["status"] = "error"
            report["error"] = error.localizedDescription
            status = "Benchmark failed. See Documents/Benchmarks/report.json."
            message = error.localizedDescription
        }
        report["benchmarkCancellationEvents"] = benchmarkCancellationEvents
        report["sampledPeakPhysicalFootprintBytes"] = sampler.stop()
        report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
        do { try await library.writeBenchmarkReport(report) }
        catch { message = "Could not write benchmark report: \(error.localizedDescription)" }
        isBenchmarking = false
    }
}
