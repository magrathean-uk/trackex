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
            if let note = model.undoNote {
                Text(note).font(TrackexType.footnote).foregroundStyle(Color.textSecondary)
            }
            ForEach(model.runs) { run in
                runRow(run)
            }
        } header: {
            TrackexListSectionHeader("Recent imports")
        } footer: {
            Text("Undo removes only the points that import added. Importing the same file again later adds nothing.")
                .font(TrackexType.footnote)
        }
        .listRowBackground(Color.surfaceRaised)
        .confirmationDialog(
            "Undo \(pendingUndo?.title ?? "this import")?", isPresented: undoBinding, titleVisibility: .visible,
            presenting: pendingUndo
        ) { run in
            Button("Undo import", role: .destructive) { Task { await model.undo(run) } }
            Button("Cancel", role: .cancel) {}
        } message: { run in
            Text("Removes the \(run.pointCount.formatted()) points it added, from this iPhone and from the hub.")
        }
    }

    private var undoBinding: Binding<Bool> {
        Binding(get: { pendingUndo != nil }, set: { if !$0 { pendingUndo = nil } })
    }

    private func runRow(_ run: ImportRun) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: MagraSpace.m) {
            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                Text(run.title).font(TrackexType.rowTitle).foregroundStyle(Color.textPrimary)
                Text(detail(run))
                    .font(TrackexType.caption.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
                if let state = undoState(run) {
                    Text(state.text).font(TrackexType.caption).foregroundStyle(state.colour)
                }
            }
            Spacer()
            if run.undone == nil {
                Button("Undo import") { pendingUndo = run }
                    .buttonStyle(.borderless)
                    .font(TrackexType.rowTitle)
                    .foregroundStyle(model.undoBlocked ? Color.textTertiary : Color.trackexAccent)
                    .disabled(model.undoBlocked)
                    .accessibilityHint("Asks first, then removes the points this import added.")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ run: ImportRun) -> String {
        let days = run.firstDay == run.lastDay
            ? run.firstDay.description : "\(run.firstDay.description) to \(run.lastDay.description)"
        let created = run.created.formatted(date: .abbreviated, time: .shortened)
        return "\(run.pointCount.formatted()) points, \(days). Imported \(created)."
    }

    static func keptText(_ count: Int) -> String {
        count == 1
            ? "1 point also belongs to an earlier import and was kept on the hub."
            : "\(count.formatted()) points also belong to an earlier import and were kept on the hub."
    }

    private func undoState(_ run: ImportRun) -> (text: String, colour: Color)? {
        switch run.hubUndo {
        case nil: nil
        case .pending?: ("Undone on this iPhone. Waiting to remove it from the hub.", Color.statusPending)
        case .done? where run.hubKept > 0:
            ("Undone. \(Self.keptText(run.hubKept))", Color.statusOK)
        case .done?: ("Undone.", Color.statusOK)
        case .refused(let code)?: ("Undone on this iPhone. The hub refused the removal (\(code)).", Color.statusError)
        }
    }
}
