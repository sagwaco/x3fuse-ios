import SwiftUI

struct NeutralPickSession: Identifiable {
    let id = UUID()
    let asset: ImportedAsset
    let snapshot: NativeEdits

    func matches(_ current: NativeEdits?, selectedID: UUID?) -> Bool {
        guard asset.isSigmaRAW, selectedID == asset.id, snapshot.assetID == asset.id, let current else { return false }
        return current.assetID == asset.id && current.renderVersion == snapshot.renderVersion
            && current.decoderIdentity == nil && snapshot.decoderIdentity == nil
            && current.document.decoderIdentity == nil && snapshot.document.decoderIdentity == nil
            && current.document.sourceRevision == snapshot.document.sourceRevision
            && current.document.revision == snapshot.document.revision && current.document.updatedMs == snapshot.document.updatedMs
    }
}

struct NeutralPickGeometry {
    let rect: CGRect

    init(image: CGSize, view: CGSize) {
        guard image.width > 0, image.height > 0, view.width > 0, view.height > 0 else { rect = .zero; return }
        let scale = min(view.width / image.width, view.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        rect = CGRect(x: (view.width - size.width) / 2, y: (view.height - size.height) / 2, width: size.width, height: size.height)
    }

    func normalized(_ p: CGPoint) -> CGPoint? {
        guard rect.width > 0, rect.height > 0, (rect.minX...rect.maxX).contains(p.x), (rect.minY...rect.maxY).contains(p.y) else { return nil }
        return CGPoint(x: (p.x - rect.minX) / rect.width, y: (p.y - rect.minY) / rect.height)
    }

    func displayed(_ p: CGPoint) -> CGPoint { CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height) }
}

struct WhiteBalancePicker: View {
    @ObservedObject var model: AppModel
    let session: NeutralPickSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var image: CGImage?
    @State private var renderedRecipe: EditSettings?
    @State private var point = CGPoint(x: 0.5, y: 0.5)
    @State private var errorText: String?
    @State private var applyTask: Task<Void, Never>?
    @State private var abandoned = false

    private var available: Bool {
        session.matches(model.currentEdits, selectedID: model.selectedID) && model.canWorkInForeground && !model.selectionLoading
            && !model.isImporting && !model.isExporting && !model.isTransferringRecipe && !model.isCropping && !model.isApplyingLook && !model.isBenchmarking
    }

    var body: some View {
        NavigationStack {
            VStack {
                if let image {
                    GeometryReader { geo in
                        let fit = NeutralPickGeometry(image: CGSize(width: image.width, height: image.height), view: geo.size)
                        ZStack(alignment: .topLeading) {
                            Color.black
                            Image(decorative: image, scale: 1).resizable().frame(width: fit.rect.width, height: fit.rect.height)
                                .position(x: fit.rect.midX, y: fit.rect.midY)
                            Circle().strokeBorder(.black, lineWidth: 4).overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                                .frame(width: 20, height: 20).position(fit.displayed(point))
                        }
                        .contentShape(Rectangle()).onTapGesture { location in
                            if let p = fit.normalized(location) { point = p; errorText = nil }
                        }.accessibilityHidden(true)
                    }
                    Text("Choose a neutral midtone in the photo, then apply. Avoid clipped highlights and deep shadows.")
                        .font(.footnote).foregroundStyle(.secondary)
                    axis("Horizontal position", \.x)
                    axis("Vertical position", \.y)
                } else if errorText == nil { ProgressView("Rendering this recipe…").frame(maxWidth: .infinity, maxHeight: .infinity) }
                if let errorText { Text(errorText).font(.footnote).accessibilityLabel("White balance: \(errorText)") }
                if applyTask != nil { ProgressView("Sampling camera layers…") }
            }
            .padding().disabled(applyTask != nil)
            .navigationTitle("Neutral white balance").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply", action: apply).disabled(!available || renderedRecipe == nil || applyTask != nil)
                        .accessibilityIdentifier("editor.neutralPicker.apply")
                }
            }
            .task { await loadPreview() }
            .onChange(of: phase) { _, next in if next != .active { close() } }
            .onChange(of: available) { _, allowed in if !allowed { close() } }
            .onDisappear { abandoned = true; applyTask?.cancel() }
        }
    }

    private func axis(_ title: String, _ coordinate: WritableKeyPath<CGPoint, CGFloat>) -> some View {
        let percent = "\(Int((point[keyPath: coordinate] * 100).rounded()))%"
        return VStack(alignment: .leading, spacing: 0) {
            LabeledContent(title, value: percent).font(.footnote.monospacedDigit())
            Slider(value: Binding(get: { point[keyPath: coordinate] }, set: { point[keyPath: coordinate] = $0; errorText = nil }), in: 0...1, step: 0.01)
                .accessibilityLabel(title).accessibilityValue(percent)
        }
    }

    private func close() { abandoned = true; applyTask?.cancel(); dismiss() }

    private func loadPreview() async {
        guard available, phase == .active else { close(); return }
        do {
            // Never sample the editor's last frame: a newer crop, rotation or preparation may still be rendering.
            let preview = try await model.worker.render(asset: session.asset, settings: session.snapshot.document.recipe)
            guard available, !abandoned, !Task.isCancelled, phase == .active else { return }
            guard preview.sourceRevision == session.snapshot.document.sourceRevision,
                  preview.renderVersion == session.snapshot.renderVersion else { throw EditStorageError("The RAW source changed. Reopen the photo.") }
            image = try ImageSourcePreview.cgImage(preview.frame)
            renderedRecipe = preview.recipe
        } catch { if !abandoned { errorText = error.localizedDescription } }
    }

    private func apply() {
        guard available, !abandoned, phase == .active, applyTask == nil, let renderedRecipe else { return }
        let p = point, old = session.snapshot.document
        errorText = nil
        applyTask = Task { @MainActor in
            defer { applyTask = nil }
            do {
                let picked = try await model.worker.pickWhiteBalance(asset: session.asset, settings: renderedRecipe,
                    sourceRevision: old.sourceRevision, x: Float(p.x), y: Float(p.y))
                guard available, !abandoned, !Task.isCancelled else { return }
                var next = old
                next.setRecipe(picked)
                let validated = try await model.worker.validateDocument(asset: session.asset, json: next.json, previous: old)
                guard available, !abandoned, !Task.isCancelled, phase == .active else { return }
                model.changeSettings { $0 = validated.recipe }
                close()
            } catch { if !abandoned, !Task.isCancelled { errorText = error.localizedDescription } }
        }
    }
}
