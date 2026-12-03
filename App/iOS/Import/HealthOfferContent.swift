import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI

/// The Health offer, shared by the Import screen and page 7 of first run. On the Import screen (`compact` false)
/// it is the rows of the Apple Health section: what Trackex does, "Allow Health and import" or "Import Health
/// routes now", and the latest note. On first run (`compact` true) the page owns the explanation and the pinned
/// Allow and Skip actions, so this shows only the live state: the preview being read, the import running, any
/// error and the note.
struct HealthOfferContent: View {
    let model: ImportModel
    var compact = false

    var body: some View {
        if compact { liveState } else { offer }
        if let note = model.healthNote {
            Text(note).font(TrackexType.footnote).foregroundStyle(Color.textSecondary)
        }
    }

    @ViewBuilder private var offer: some View {
        if !model.healthAvailable {
            Text(Self.unavailableText)
                .font(TrackexType.rowTitle)
                .foregroundStyle(Color.textSecondary)
        } else if !model.healthAsked {
            Text(Self.explanation)
                .font(TrackexType.rowTitle)
                .foregroundStyle(Color.textPrimary)
            Button("Allow Health and import") { Task { await model.allowHealthAndImport() } }
                .buttonStyle(CapsuleButtonStyle())
                .disabled(model.healthBlocked || !model.zonesSettled)
        } else {
            let busy = model.healthBlocked || !model.zonesSettled
            Button("Import Health routes now") { Task { await model.previewHealth() } }
                .font(TrackexType.rowTitle)
                .foregroundStyle(busy ? Color.textTertiary : Color.trackexAccent)
                .disabled(busy)
        }
    }

    @ViewBuilder private var liveState: some View {
        if model.previews.healthChecking {
            progressBlock(
                "Checking Health routes", done: model.previews.healthProgress.map { ($0.done, $0.total) },
                caption: { Self.checkingCaption(done: $0, total: $1) }, cancel: { model.cancelHealthPreview() })
        }
        if model.healthRunning {
            progressBlock(
                "Importing Health routes", done: model.healthProgress.map { ($0.done, $0.total) },
                caption: { Self.runningCaption(done: $0, total: $1, points: model.healthProgress?.pointsRead ?? 0) },
                cancel: nil)
        }
        ForEach(model.errors.indices, id: \.self) { index in
            Label(model.errors[index], systemImage: "exclamationmark.triangle")
                .font(TrackexType.rowTitle)
                .foregroundStyle(Color.statusError)
        }
    }

    private func progressBlock(
        _ text: String, done: (Int, Int)?, caption: (Int, Int) -> String, cancel: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            Text(text).font(TrackexType.rowTitle).foregroundStyle(Color.textPrimary)
            if let done, done.1 > 0 {
                let words = caption(done.0, done.1)
                ProgressView(value: Double(done.0), total: Double(done.1))
                    .tint(Color.trackexAccent)
                    .accessibilityLabel("\(text) progress")
                    .accessibilityValue(words)
                Text(words)
                    .font(TrackexType.caption.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
            } else {
                ProgressView().tint(Color.trackexAccent)
                    .accessibilityLabel("\(text) progress")
                    .accessibilityValue("Reading")
            }
            if let cancel {
                Button("Cancel", action: cancel)
                    .buttonStyle(.borderless)
                    .font(TrackexType.rowTitle)
                    .foregroundStyle(Color.trackexAccent)
                    .accessibilityHint("Stops reading. Nothing is imported.")
            }
        }
    }

    static let unavailableText = "Health is not available on this device."
    static let explanation = "Trackex can add the routes of your Health workouts to your history. It only reads them."

    /// "120 of 640 workouts, 48,200 points": a Health import's progress line.
    static func runningCaption(done: Int, total: Int, points: Int) -> String {
        "\(done.formatted()) of \(total.formatted()) workouts, \(points.formatted()) points"
    }

    /// "12 of 40 routes read": the preview's progress line.
    static func checkingCaption(done: Int, total: Int) -> String {
        "\(done.formatted()) of \(total.formatted()) routes read"
    }
}
