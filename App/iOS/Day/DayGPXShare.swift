import SwiftUI
import UIKit

/// A GPX file written to its own temporary directory, removed by `remove()` when the share sheet closes.
struct DayGPXFile: Identifiable {
    let id = UUID()
    let url: URL

    static func write(_ data: Data, named name: String) throws -> DayGPXFile {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-gpx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        return DayGPXFile(url: url)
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
