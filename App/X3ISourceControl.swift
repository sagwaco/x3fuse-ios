import SwiftUI
import os

struct X3ISourceControl: View {
    @ObservedObject var model: AppModel
    private var merged: Bool { model.settings.fields["x3iSource"] == .string("merge") }

    var body: some View {
        if let asset = model.selectedAsset, URL(fileURLWithPath: asset.sourceName).pathExtension.lowercased() == "x3i" {
            DisclosureGroup("Super Fine Detail") {
                LabeledContent("Render source", value: merged ? "Merged exposures" : "Middle exposure")
                if merged {
                    Button("Use middle exposure") { model.changeSettings { $0.fields["x3iSource"] = .string("middle_exposure") } }
                } else if let required = model.imageInfo?.sfdRequiredBytes {
                    Button("Merge exposures") {
                        guard UInt64(os_proc_available_memory()) >= required else {
                            model.message = "Not enough available app memory to merge these exposures. The middle exposure is unchanged."
                            return
                        }
                        model.changeSettings { $0.fields["x3iSource"] = .string("merge") }
                    }
                    let threshold = ByteCountFormatter.string(fromByteCount: Int64(required), countStyle: .memory)
                    Text(UInt64(os_proc_available_memory()) < required
                         ? "Not enough available app memory right now. Merging needs \(threshold); you can keep editing the middle exposure."
                         : "Merging needs \(threshold) of available app memory. Choose Middle exposure to stop a merge.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Merging is unavailable for this capture. The editor uses its middle exposure.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }.accessibilityIdentifier("editor.sfdSource")
        }
    }
}
