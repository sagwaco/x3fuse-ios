import SwiftUI

struct AdjustmentSession: Identifiable {
    enum Kind: Hashable { case curves, hsl, grading, film, neutral }
    let id = UUID()
    let kind: Kind
    let asset: ImportedAsset
    let snapshot: NativeEdits

    func matches(_ current: NativeEdits?, selectedID: UUID?) -> Bool {
        guard selectedID == asset.id, snapshot.assetID == asset.id, let current, current.assetID == asset.id else { return false }
        let before = snapshot.document, now = current.document
        return current.renderVersion == snapshot.renderVersion && current.decoderIdentity == snapshot.decoderIdentity
            && now.decoderIdentity == before.decoderIdentity && now.sourceRevision == before.sourceRevision
            && now.revision == before.revision && now.updatedMs == before.updatedMs
            && (kind != .neutral || (asset.isSigmaRAW && current.decoderIdentity == nil && now.decoderIdentity == nil))
    }

    @MainActor func isCurrent(in model: AppModel) -> Bool {
        model.adjustment?.id == id && model.canWorkInForeground && model.selectedSaveError == nil
            && matches(model.currentEdits, selectedID: model.selectedID)
    }
}

struct InspectorPanel<Content: View>: View {
    let title: String
    let id: String
    let canApply: Bool
    let cancel: () -> Void
    let apply: () -> Void
    @ViewBuilder let content: Content
    @AccessibilityFocusState private var headingFocused: Bool

    init(_ title: String, id: String, canApply: Bool = true, cancel: @escaping () -> Void,
         apply: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title; self.id = id; self.canApply = canApply
        self.cancel = cancel; self.apply = apply; self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { cancelButton; Spacer(minLength: 4); heading; Spacer(minLength: 4); applyButton }
                VStack(spacing: 0) { heading; HStack { cancelButton; Spacer(); applyButton } }
            }.padding(.horizontal, 12).padding(.vertical, 2)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { content }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }.accessibilityIdentifier("\(id).scroll")
        }
        .accessibilityAction(.escape, cancel)
        .onAppear { headingFocused = true }
    }

    private var heading: some View {
        Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader).accessibilityFocused($headingFocused)
    }

    private var cancelButton: some View {
        Button(action: cancel) { Text("Cancel").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
            .accessibilityIdentifier("\(id).cancel")
    }

    private var applyButton: some View {
        Button("Apply", action: apply).buttonStyle(.borderedProminent).controlSize(.large).disabled(!canApply)
            .accessibilityIdentifier("\(id).apply")
    }
}
