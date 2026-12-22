import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI
import UIKit

/// The system share sheet for one GPX file; `onFinish` runs when it closes, completed or not.
struct DayGPXShareSheet: UIViewControllerRepresentable {
    let file: GPXTempFile
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onFinish() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct DayGPXExportHost: ViewModifier {
    @Bindable var export: GPXExportJob
    let day: LocalDay
    let allowed: Bool
    let rulesRevision: Int64?

    func body(content: Content) -> some View {
        content
            // Leaving the screen or switching day abandons a pending export and deletes a finished one.
            .onDisappear { export.cancel() }
            .onChange(of: day) { export.cancel() }
            // A zone or deletion written since, as soon as the store announces it: a pending export or an open share
            // was made under the old rules (round 3 blocker 5).
            .onChange(of: rulesRevision) { _, now in export.rulesChanged(to: now) }
            .onChange(of: allowed) { _, now in
                // A deletion has started: dismiss any open share sheet and delete its file.
                if !now { export.close() }
            }
            .sheet(item: $export.file) { file in
                DayGPXShareSheet(file: file) { export.close() }
            }
            .alert(
                export.failure == .noEligibleGeometry ? "Nothing to export" : "No GPX file could be made",
                isPresented: $export.failed
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(export.failure == .noEligibleGeometry
                    ? "Your zones and deleted areas leave no route points to share for this day. The day itself is unchanged."
                    : "Something went wrong making the file. Nothing was shared. You can try again.")
            }
    }
}

extension View {
    func dayGPXExport(_ export: GPXExportJob, day: LocalDay, allowed: Bool, rulesRevision: Int64?) -> some View {
        modifier(DayGPXExportHost(export: export, day: day, allowed: allowed, rulesRevision: rulesRevision))
    }
}
