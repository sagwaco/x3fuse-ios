import SwiftUI

struct ExportJobControls: View {
    @ObservedObject var batch: BatchExportController
    @ObservedObject var model: AppModel

    var body: some View {
        if batch.task != nil || batch.pending != nil {
            HStack {
                if batch.task == nil {
                    Button("Resume Export") { batch.resume(model: model) }.disabled(!model.canRunExport)
                        .accessibilityIdentifier("export.job.resume")
                } else if batch.pauseReason == nil {
                    Button("Pause Export") { batch.pause(reason: "Paused by you.") }
                        .accessibilityIdentifier("export.job.pause")
                }
                Button(batch.cancelling ? "Cancelling…" : "Cancel Export", role: .destructive) { batch.cancel(resumePreview: true) }
            }
            .buttonStyle(.bordered)
            .disabled(batch.cancelling)
        }
    }
}

struct ExportJobBanner: View {
    @ObservedObject var batch: BatchExportController
    @ObservedObject var model: AppModel

    @State private var confirmDiscard = false

    var body: some View {
        if let problem = batch.unreadable {
            VStack(alignment: .leading) {
                Text(problem.localizedDescription)
                Button("Discard Interrupted Export…", role: .destructive) { confirmDiscard = true }
                    .disabled(batch.cancelling)
                    .confirmationDialog("Discard this unreadable job?", isPresented: $confirmDiscard) {
                        Button("Discard Job", role: .destructive) { batch.discardUnreadable(problem.id, model: model) }
                    } message: { Text("Only this job’s private files will be removed. Originals and published exports are kept.") }
            }.padding(8).background(.regularMaterial)
        } else if batch.task != nil || batch.pending != nil {
            VStack(alignment: .leading, spacing: 4) {
                Text(batch.pauseReason.map { "Export paused: " + $0 } ?? batch.current ?? "Preparing export…")
                    .font(.subheadline).accessibilityIdentifier("export.job.progress")
                Text("\(batch.completed) of \(batch.total) completed").font(.caption)
                ExportJobControls(batch: batch, model: model)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(.regularMaterial)
        } else if batch.showsRecoveredOutputs && model.selectedID == nil && !batch.outputs.isEmpty {
            HStack {
                ShareLink(items: batch.outputs) { Label("Share \(batch.outputs.count) saved", systemImage: "square.and.arrow.up") }
                Spacer()
                Button("Done") { batch.showsRecoveredOutputs = false }
            }.padding(8).background(.regularMaterial)
        }
    }
}
