import SwiftUI
import os

/// The X3I Super Fine Detail source. Merging starts only when enough app memory is available.
struct X3ISourceControl: View {
    @ObservedObject var model: AppModel
    private var merged: Bool { model.settings.fields["x3iSource"] == .string("merge") }

    var body: some View {
        if let asset = model.selectedAsset, URL(fileURLWithPath: asset.sourceName).pathExtension.lowercased() == "x3i" {
            let required = model.imageInfo?.sfdRequiredBytes
            StudioGroup(title: "Super Fine Detail", detail: merged ? "Merged exposures" : "Middle exposure") {
                Picker("Render source", selection: Binding(get: { merged }, set: select)) {
                    Text("Middle").tag(false); Text("Merge").tag(true)
                }.studioSegmented().disabled(!merged && required == nil).accessibilityIdentifier("editor.sfdPicker")
                Group {
                    if let required {
                        let threshold = ByteCountFormatter.string(fromByteCount: Int64(required), countStyle: .memory)
                        Text(!merged && UInt64(os_proc_available_memory()) < required
                             ? "Not enough available app memory right now. Merging needs \(threshold). You can keep editing the middle exposure."
                             : "Merging needs \(threshold) of available app memory. Choose Middle to stop a merge.")
                    } else {
                        Text("Merging is unavailable for this capture. The editor uses its middle exposure.")
                    }
                }.font(.footnote).foregroundStyle(.secondary)
            }.accessibilityElement(children: .contain).accessibilityIdentifier("editor.sfdSource")
        }
    }

    private func select(_ merge: Bool) {
        guard merge else { model.changeSettings { $0.fields["x3iSource"] = .string("middle_exposure") }; return }
        guard let required = model.imageInfo?.sfdRequiredBytes, UInt64(os_proc_available_memory()) >= required else {
            model.message = "Not enough available app memory to merge these exposures. The middle exposure is unchanged."
            return
        }
        model.changeSettings { $0.fields["x3iSource"] = .string("merge") }
    }
}
