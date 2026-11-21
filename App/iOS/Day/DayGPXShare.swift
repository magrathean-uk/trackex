import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI
import UIKit

/// A GPX file written to its own temporary directory, removed by `remove()` when the share sheet closes.
struct DayGPXFile: Identifiable {
    let id = UUID()
    let url: URL

    static func write(_ data: Data, named name: String) throws -> DayGPXFile {
        DayGPXFile(url: try GPXExporter.writeFile(data, named: name, in: FileManager.default.temporaryDirectory))
    }

    /// The day's GPX written to a temporary file, built off the main actor; nil when there is nothing to
    /// export or the write fails.
    static func make(day: LocalDay, points: [Point], clipCircles: [ZoneCircle]) async -> DayGPXFile? {
        await Task.detached(priority: .userInitiated) {
            guard let data = GPXExporter.data(for: day, points: points, clipCircles: clipCircles) else { return nil }
            return try? write(data, named: GPXExporter.fileName(for: day))
        }.value
    }

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

/// The system share sheet for one GPX file; `onFinish` runs when it closes, completed or not.
struct DayGPXShareSheet: UIViewControllerRepresentable {
    let file: DayGPXFile
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onFinish() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// One day's GPX export: built off the main actor when Export is tapped, shared through the sheet.
@MainActor @Observable
final class DayGPXExport {
    private(set) var busy = false
    var file: DayGPXFile?
    var failed = false

    func start(_ model: DayModel) {
        guard model.canExport, !busy else { return }
        busy = true
        let (day, points, circles) = (model.day, model.points, model.clipCircles)
        Task {
            let made = await DayGPXFile.make(day: day, points: points, clipCircles: circles)
            busy = false
            guard let made else {
                failed = true
                return
            }
            // A deletion may have started while the file was being made: share nothing then.
            if model.canExport { file = made } else { made.remove() }
        }
    }

    /// Closes the share sheet and deletes its file.
    func close() {
        file?.remove()
        file = nil
    }
}

private struct DayGPXExportHost: ViewModifier {
    @Bindable var export: DayGPXExport
    let allowed: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: allowed) { _, now in
                // A deletion has started: dismiss any open share sheet and delete its file.
                if !now { export.close() }
            }
            .sheet(item: $export.file) { file in
                DayGPXShareSheet(file: file) { export.close() }
            }
            .alert("No GPX file could be made for this day", isPresented: $export.failed) {
                Button("OK", role: .cancel) {}
            }
    }
}

extension View {
    func dayGPXExport(_ export: DayGPXExport, allowed: Bool) -> some View {
        modifier(DayGPXExportHost(export: export, allowed: allowed))
    }
}
