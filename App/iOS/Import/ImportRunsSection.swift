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
        Section {
            ForEach(model.listedRuns) { run in
                // Each row asks for its own run, so exactly one dialog presents.
                runRow(run)
                    .confirmationDialog(
                        ImportUndoText.confirmationTitle(run), isPresented: undoBinding(run), titleVisibility: .visible, presenting: run
                    ) { run in
                        Button("Undo Import", role: .destructive) {
                            guard !model.undoGuard.isUndoing(run.id) else { return }
                            Task { await model.undo(run) }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: { run in
                        Text(ImportUndoText.confirmationMessage(run))
                    }
            }
            if model.hasOlderRuns {
                Button("Show More") { Task { await model.showMoreRuns() } }
                    .accessibilityHint("Lists older imports.")
                    .accessibilityIdentifier("import.showAllRuns")
                if model.history.olderFailed {
                    Text("Older imports could not be read. Choose Show More to try again.")
                        .font(MagraType.caption).foregroundStyle(MagraColor.warning)
                }
            }
        } header: {
            Text("Recent imports")
        } footer: {
            Text("Undo removes only the points that import added. It removes them from this iPhone first, then asks the hub.")
        }
    }

    private func undoBinding(_ run: ImportRun) -> Binding<Bool> {
        Binding(get: { pendingUndo?.id == run.id }, set: { if !$0 { pendingUndo = nil } })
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
            if let state = ImportUndoText.state(for: run, inFlight: model.undoGuard.isUndoing(run.id)) {
                MagraStatus(state.word, tone: tone(state.tone))
                Text(state.text).font(MagraType.caption).foregroundStyle(MagraColor.text2)
            }
            if let text = ImportUndoText.incompleteText(for: run, importing: model.fileRunning || model.healthRunning) {
                Text(text).font(MagraType.caption).foregroundStyle(MagraColor.warning)
            }
            if let note = model.undoGuard.note(for: run.id) {
                Text(note).font(MagraType.caption).foregroundStyle(MagraColor.text2)
            }
            if run.undone == nil {
                Button("Undo Import") { pendingUndo = run }
                    .trackexSecondaryAction()
                    .disabled(model.undoBlocked || model.undoGuard.isUndoing(run.id))
                    .accessibilityHint("Removes the points this import added.")
            }
        }
        .padding(.vertical, MagraSpace.xs)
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

    private func tone(_ tone: ImportUndoText.Tone) -> MagraStatus.Tone {
        switch tone {
        case .neutral: .neutral
        case .warning: .warning
        case .success: .success
        case .danger: .danger
        }
    }
}
