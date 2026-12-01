import SwiftUI

extension View {
    @ViewBuilder @MainActor func studioDraftSheet() -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        } else {
            // A medium iPad form sheet leaves too little height for the wheel or curves graph.
            self
        }
    }
}

private struct DraftPreviewRequest: Identifiable {
    let id = UUID()
    let asset: ImportedAsset
    let snapshot: NativeEdits
    let recipe: EditSettings
}

struct DraftPreviewButton: View {
    @ObservedObject var model: AppModel
    let sourceID: UUID
    let apply: (inout EditSettings) -> Void
    @State private var request: DraftPreviewRequest?

    var body: some View {
        Button {
            guard model.selectedID == sourceID, let asset = model.selectedAsset,
                  let snapshot = model.currentEdits, snapshot.assetID == sourceID else { return }
            var recipe = model.settings
            apply(&recipe)
            request = DraftPreviewRequest(asset: asset, snapshot: snapshot, recipe: recipe)
        } label: { Label("Preview Draft", systemImage: "eye") }
        .disabled(!model.canStartBatchExport || model.isRendering || model.currentEdits == nil || model.selectedSaveError != nil || model.selectedID != sourceID)
        .accessibilityHint("Render these changes without applying them.").accessibilityIdentifier("draft.preview")
        .fullScreenCover(item: $request) { DraftPreview(model: model, request: $0) }
    }
}

private struct DraftPreview: View {
    @ObservedObject var model: AppModel
    let request: DraftPreviewRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var frame: PixelFrame?
    @State private var failure: String?
    @State private var rendering = false

    private var current: Bool {
        model.selectedID == request.asset.id && model.currentEdits?.document.revision == request.snapshot.document.revision
            && model.currentEdits?.decoderIdentity == request.snapshot.decoderIdentity && model.selectedSaveError == nil
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let frame {
                    PixelView(frame: frame, sourceID: request.asset.id)
                        .accessibilityLabel("Unsaved draft preview").accessibilityIdentifier("draft.pixels")
                } else if let failure {
                    ContentUnavailableView("Preview unavailable", systemImage: "photo", description: Text(failure))
                } else { ProgressView("Rendering draft…") }
            }
            .navigationTitle("Draft Preview").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Back to Draft") { dismiss() }.accessibilityIdentifier("draft.back")
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await render() }
        .onChange(of: current) { _, valid in if !valid { dismiss() } }
        .onChange(of: phase) { _, phase in if phase != .active { dismiss() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in dismiss() }
        .onDisappear {
            // Only cancel work we started on the idle shared worker, not a newer selection or export.
            if rendering, current, model.canStartBatchExport, !model.isRendering { model.worker.cancel() }
        }
    }

    private func render() async {
        guard current, phase == .active, model.canStartBatchExport, !model.isRendering else {
            failure = "Wait for the current edit to finish, then preview again."
            return
        }
        rendering = true
        defer { rendering = false }
        do {
            let result = try await model.worker.render(asset: request.asset, settings: request.recipe)
            guard !Task.isCancelled, current, phase == .active else { return }
            guard result.sourceRevision == request.snapshot.document.sourceRevision, result.renderVersion == request.snapshot.renderVersion else {
                throw EditStorageError("The source changed. Reopen this image before previewing edits.")
            }
            frame = result.frame
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}
