import SwiftUI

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

struct NeutralSampleCanvas: View {
    let frame: PixelFrame
    @Binding var point: CGPoint

    var body: some View {
        GeometryReader { geo in
            let fit = NeutralPickGeometry(image: CGSize(width: frame.width, height: frame.height), view: geo.size)
            ZStack(alignment: .topLeading) {
                PixelView(frame: frame, sourceID: frame.id)
                    .allowsHitTesting(false).accessibilityHidden(true)
                Image(systemName: "scope").font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white).shadow(color: .black, radius: 1)
                    .position(fit.displayed(point))
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .onTapGesture { location in
                if let sampled = fit.normalized(location) { point = sampled }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Neutral sample on photo")
            .accessibilityValue("Horizontal \(Int((point.x * 100).rounded()))%, vertical \(Int((point.y * 100).rounded()))%")
            .accessibilityHint("Use the horizontal and vertical position sliders to move the sample.")
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("editor.neutralPicker.canvas")
        }
    }
}

struct WhiteBalancePicker: View {
    @ObservedObject var model: AppModel
    let session: AdjustmentSession
    @Binding var point: CGPoint
    @Environment(\.scenePhase) private var phase
    @State private var errorText: String?
    @State private var applyTask: Task<Void, Never>?

    private var available: Bool {
        session.isCurrent(in: model) && phase == .active && model.canWorkInForeground && !model.selectionLoading
            && !model.isImporting && !model.isExporting && !model.isTransferringRecipe && !model.isCropping
            && !model.isApplyingLook && !model.isBenchmarking && model.selectedSaveError == nil
    }

    var body: some View {
        InspectorPanel("Sample a neutral area", id: "editor.neutralPicker",
                       canApply: available && model.adjustmentPreview != nil && applyTask == nil, cancel: close, apply: apply) {
            Text("Tap a neutral midtone in the photo, or use the sliders to move the crosshair. Avoid clipped highlights and deep shadows.")
                .font(.footnote).foregroundStyle(.secondary)
            Group {
                axis("Horizontal position", \.x)
                axis("Vertical position", \.y)
            }.disabled(model.adjustmentPreview == nil || applyTask != nil)
            if let errorText { Text(errorText).font(.footnote).accessibilityLabel("White balance: \(errorText)") }
            if applyTask != nil { ProgressView("Sampling camera layers…") }
        }
        .onChange(of: point) { errorText = nil; applyTask?.cancel() }
        .onChange(of: available) { _, allowed in if !allowed { close() } }
        .onDisappear { applyTask?.cancel() }
    }

    private func axis(_ title: String, _ coordinate: WritableKeyPath<CGPoint, CGFloat>) -> some View {
        let percent = "\(Int((point[keyPath: coordinate] * 100).rounded()))%"
        return VStack(alignment: .leading, spacing: 0) {
            LabeledContent(title, value: percent).font(.footnote.monospacedDigit())
            Slider(value: Binding(get: { point[keyPath: coordinate] }, set: { point[keyPath: coordinate] = $0 }), in: 0...1, step: 0.01)
                .accessibilityLabel(title).accessibilityValue(percent)
        }
    }

    private func close() {
        applyTask?.cancel()
        model.endAdjustment(session)
    }

    private func apply() {
        guard available, applyTask == nil, let preview = model.adjustmentPreview else { return }
        let p = point, old = session.snapshot.document
        errorText = nil
        applyTask = Task { @MainActor in
            defer { applyTask = nil }
            @MainActor func stillCurrent() -> Bool {
                available && !Task.isCancelled && point == p && model.adjustmentPreview?.frame.id == preview.frame.id
            }
            guard stillCurrent() else { return }
            do {
                let picked = try await model.worker.pickWhiteBalance(asset: session.asset, settings: preview.recipe,
                    sourceRevision: old.sourceRevision, x: Float(p.x), y: Float(p.y))
                guard stillCurrent() else { return }
                var next = old
                next.setRecipe(picked)
                let validated = try await model.worker.validateDocument(asset: session.asset, json: next.json, previous: old)
                guard stillCurrent() else { return }
                model.applyAdjustment(session) { $0 = validated.recipe }
            } catch { if stillCurrent() { errorText = error.localizedDescription } }
        }
    }
}
