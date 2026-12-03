import SwiftUI
import TrackexCore
import TrackexImport
import TrackexStore
import TrackexUI

/// "Recent imports": each GPX file or Health run that stored points, with "Undo import" (IMP-12). Undo asks
/// first, removes the import's points from the phone at once and tells the hub through the outbox.
struct ImportRunsSection: View {
    let model: ImportModel
    @State private var pendingUndo: ImportRun?

    var body: some View {
        MagraSection("Recent imports") {
            if let note = model.undoNote {
                Text(note).font(MagraType.footnote).foregroundStyle(MagraColor.text2)
            }
            if !model.runs.isEmpty {
                MagraRows(model.runs) { run in runRow(run) }
            }
            Text("Undo removes only the points that import added. Importing the same file again later adds nothing.")
                .font(MagraType.footnote)
                .foregroundStyle(MagraColor.text2)
        }
        .confirmationDialog(
            "Undo \(pendingUndo?.title ?? "this import")?", isPresented: undoBinding, titleVisibility: .visible,
            presenting: pendingUndo
        ) { run in
            Button("Undo Import", role: .destructive) { Task { await model.undo(run) } }
            Button("Cancel", role: .cancel) {}
        } message: { run in
            Text("Removes the \(run.pointCount.formatted()) points it added, from this iPhone and from the hub.")
        }
    }

    private var undoBinding: Binding<Bool> {
        Binding(get: { pendingUndo != nil }, set: { if !$0 { pendingUndo = nil } })
    }

    private func runRow(_ run: ImportRun) -> some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: MagraSpace.m) {
                    runTitle(run)
                    Spacer(minLength: MagraSpace.s)
                    runCount(run)
                }
                VStack(alignment: .leading, spacing: MagraSpace.stack) {
                    runTitle(run)
                    runCount(run)
                }
            }
            Text(detail(run)).font(MagraType.caption).foregroundStyle(MagraColor.text2)
            if let state = undoState(run) {
                MagraStatus(state.word, tone: state.tone)
                Text(state.text).font(MagraType.caption).foregroundStyle(MagraColor.text2)
            }
            if run.undone == nil {
                Button("Undo Import") { pendingUndo = run }
                    .buttonStyle(MagraSecondaryButtonStyle())
                    .disabled(model.undoBlocked)
                    .accessibilityHint("Asks first, then removes the points this import added.")
            }
        }
        .padding(.vertical, MagraSpace.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func runTitle(_ run: ImportRun) -> some View {
        Text(run.title).font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.text)
    }

    private func runCount(_ run: ImportRun) -> some View {
        MagraValueText(
            value: run.pointCount.formatted(), numericValue: Double(run.pointCount), unit: "points",
            font: MagraType.bodyEmphasized)
    }

    private func detail(_ run: ImportRun) -> String {
        let days = run.firstDay == run.lastDay
            ? DaysText.shortDate(run.firstDay) : "\(DaysText.shortDate(run.firstDay)) to \(DaysText.shortDate(run.lastDay))"
        let created = run.created.formatted(.dateTime.day().month(.abbreviated).year().hour().minute())
        return "\(days). Imported \(created)"
    }

    static func keptText(_ count: Int) -> String {
        count == 1
            ? "1 point also belongs to an earlier import and was kept on the hub."
            : "\(count.formatted()) points also belong to an earlier import and were kept on the hub."
    }

    private struct UndoState {
        let word: String
        let tone: MagraStatus.Tone
        let text: String
    }

    private func undoState(_ run: ImportRun) -> UndoState? {
        switch run.hubUndo {
        case nil: nil
        case .pending?: UndoState(word: "Pending", tone: .warning, text: "Undone on this iPhone. Waiting to remove it from the hub.")
        case .done? where run.hubKept > 0: UndoState(word: "Undone", tone: .success, text: Self.keptText(run.hubKept))
        case .done?: UndoState(word: "Undone", tone: .success, text: "Removed from this iPhone and the hub.")
        case .refused(let code)?:
            UndoState(word: "Failed", tone: .danger, text: "Undone on this iPhone. The hub refused the removal (\(code)).")
        }
    }
}
