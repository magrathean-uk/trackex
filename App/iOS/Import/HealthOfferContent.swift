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
            Text(note).font(MagraType.footnote).foregroundStyle(MagraColor.text2)
        }
    }

    @ViewBuilder private var offer: some View {
        if !model.healthAvailable {
            Text(Self.unavailableText)
                .font(MagraType.body)
                .foregroundStyle(MagraColor.text2)
        } else if !model.healthAsked {
            Text(Self.explanation)
                .font(MagraType.body)
                .foregroundStyle(MagraColor.text)
            Button("Allow Health and Import") { Task { await model.allowHealthAndImport() } }
                .buttonStyle(MagraSecondaryButtonStyle())
                .disabled(model.healthBlocked || !model.zonesSettled)
        } else {
            Button("Import Health Routes Now") { Task { await model.previewHealth() } }
                .buttonStyle(MagraSecondaryButtonStyle())
                .disabled(model.healthBlocked || !model.zonesSettled)
        }
    }

    @ViewBuilder private var liveState: some View {
        if model.previews.healthChecking {
            let progress = model.previews.healthProgress
            ImportProgressBlock(
                text: "Checking Health routes", done: progress?.done, total: progress?.total ?? 0,
                caption: progress.map { Self.checkingCaption(done: $0.done, total: $0.total) } ?? "",
                waiting: "Reading", note: nil, cancelTitle: "Cancel", cancelling: false,
                cancelHint: "Stops reading. Nothing is imported.", cancel: { model.cancelHealthPreview() })
        }
        if model.healthRunning {
            let progress = model.healthProgress
            ImportProgressBlock(
                text: "Importing Health routes", done: progress?.done, total: progress?.total ?? 0,
                caption: progress.map { Self.runningCaption(done: $0.done, total: $0.total, points: $0.pointsRead) } ?? "",
                waiting: "Reading", note: nil, cancelTitle: "Cancel", cancelling: false,
                cancelHint: "Stops reading. Nothing is imported.", cancel: nil)
        }
        ForEach(model.errors.indices, id: \.self) { index in
            Label(model.errors[index], magra: .triangleAlert)
                .font(MagraType.bodyEmphasized)
                .foregroundStyle(MagraColor.danger)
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

/// One import's progress: its title, a determinate meter with its caption (or a status word while the total
/// is not yet known), an optional note and an optional Cancel link. Shared by Health and Files, preview and run.
struct ImportProgressBlock: View {
    let text: String
    let done: Int?
    let total: Int
    let caption: String
    /// The status line while no total is known: "Reading" or "Preparing".
    let waiting: String
    let note: LocalizedStringKey?
    let cancelTitle: String
    let cancelling: Bool
    let cancelHint: String
    let cancel: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            Text(text).font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.text)
            if let done, total > 0 {
                MagraMeter(share: Double(done) / Double(total), label: "\(text) progress")
                    .accessibilityValue(caption)
                Text(caption)
                    .font(MagraType.caption.monospacedDigit())
                    .foregroundStyle(MagraColor.text2)
                    .accessibilityHidden(true)
            } else {
                Text(waiting)
                    .font(MagraType.subtitle)
                    .foregroundStyle(MagraColor.text2)
                    .accessibilityLabel("\(text) progress")
                    .accessibilityValue(waiting)
            }
            if let note {
                Text(note).font(MagraType.caption).foregroundStyle(MagraColor.text2)
            }
            if let cancel {
                Button(cancelling ? "Cancelling" : cancelTitle, action: cancel)
                    .buttonStyle(MagraLinkButtonStyle())
                    .font(MagraType.bodyEmphasized)
                    .frame(minHeight: MagraLayout.minimumTapTarget)
                    .disabled(cancelling)
                    .accessibilityLabel(cancelling ? "Cancelling import" : cancelTitle)
                    .accessibilityHint(cancelHint)
            }
        }
    }
}
