import SwiftUI
import TrackexUI
import UniformTypeIdentifiers

struct ImportView: View {
    @State private var model: ImportModel
    @State private var picking = false

    init(model: ImportModel) {
        _model = State(initialValue: model)
    }

    private static let types: [UTType] = [UTType(filenameExtension: "gpx")].compactMap { $0 }

    var body: some View {
        List {
            healthSection
            filesSection
            if let text = runningText {
                Section { runningRow(text) }
                    .listRowBackground(Color.surfaceRaised)
            }
            if !model.errors.isEmpty {
                Section {
                    ForEach(model.errors.indices, id: \.self) { index in
                        Label(model.errors[index], systemImage: "exclamationmark.triangle")
                            .font(TTType.rowTitle)
                            .foregroundStyle(Color.statusError)
                    }
                }
                .listRowBackground(Color.surfaceRaised)
            }
            if let note = model.fileNote {
                Section {
                    Text(note).font(TTType.footnote).foregroundStyle(Color.textSecondary)
                }
                .listRowBackground(Color.surfaceRaised)
            }
            ForEach(model.report) { line in
                Section { reportRows(line) } header: { TTListSectionHeader(line.title) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.surfaceBase)
        .navigationTitle("Import")
        .toolbarBackground(Color.surfaceBase, for: .navigationBar)
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.types, allowsMultipleSelection: true) { result in
            model.startFileSelection(result)
        }
    }

    /// What is running: a manual import, or a Health run started by launch or background delivery.
    private var runningText: String? {
        if case let .running(text) = model.phase { return text }
        return model.healthProgress == nil ? nil : "Importing Health routes"
    }

    /// Done of total and its caption for the import in flight: Health routes, or the points of a GPX file.
    /// Nil while the total is not yet known.
    private struct Fraction {
        var done: Int
        var total: Int
        var caption: String
    }

    private var determinate: Fraction? {
        if let p = model.healthProgress, p.total > 0 {
            return Fraction(
                done: p.done, total: p.total,
                caption: "\(p.done.formatted()) of \(p.total.formatted()) workouts, \(p.pointsRead.formatted()) points")
        }
        if let p = model.fileProgress, p.total > 0 {
            return Fraction(
                done: p.done, total: p.total, caption: "\(p.done.formatted()) of \(p.total.formatted()) points")
        }
        return nil
    }

    private func runningRow(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(text).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
            if let p = determinate {
                ProgressView(value: Double(p.done), total: Double(p.total))
                    .tint(Color.trackexAccent)
                    .accessibilityLabel("Import progress")
                    .accessibilityValue(p.caption)
                Text(p.caption)
                    .font(TTType.caption.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
            } else {
                ProgressView().tint(Color.trackexAccent)
                    .accessibilityLabel("Import progress")
                    .accessibilityValue("Preparing")
            }
            Text("You can use the app meanwhile. If Trackex is closed, it carries on from where it stopped next time.")
                .font(TTType.caption)
                .foregroundStyle(Color.textSecondary)
            Button(model.cancelRequested ? "Cancelling..." : "Cancel import") { model.cancel() }
                .buttonStyle(.borderless)
                .font(TTType.rowTitle)
                .foregroundStyle(model.cancelRequested ? Color.textTertiary : Color.trackexAccent)
                .disabled(model.cancelRequested)
                .accessibilityLabel(model.cancelRequested ? "Cancelling import" : "Cancel import")
                .accessibilityHint("Stops after the current route or track. What is already imported is kept.")
        }
    }

    private var healthSection: some View {
        Section {
            if !model.healthAvailable {
                Text("Health is not available on this device.")
                    .font(TTType.rowTitle)
                    .foregroundStyle(Color.textSecondary)
            } else if !model.healthAsked {
                Text("Trackex can add the routes of your Health workouts to your history. It only reads them.")
                    .font(TTType.rowTitle)
                    .foregroundStyle(Color.textPrimary)
                Button("Allow Health and import") { Task { await model.allowHealthAndImport() } }
                    .buttonStyle(CapsuleButtonStyle())
                    .disabled(model.isRunning)
            } else {
                accentButton("Import Health routes now") { Task { await model.importHealth() } }
            }
            if let note = model.healthNote {
                Text(note).font(TTType.footnote).foregroundStyle(Color.textSecondary)
            }
        } header: {
            TTListSectionHeader("Apple Health")
        } footer: {
            if model.healthAvailable, model.healthAsked {
                if model.healthWorked {
                    Text("New workout routes are added automatically in the background.").font(TTType.footnote)
                } else {
                    Text("Trackex cannot tell whether Health access was allowed. If no routes appear, check "
                        + "Settings > Health > Data Access & Devices > Trackex.")
                        .font(TTType.footnote)
                }
            }
        }
        .listRowBackground(Color.surfaceRaised)
    }

    private var filesSection: some View {
        Section {
            accentButton("Choose GPX files") { picking = true }
        } header: {
            TTListSectionHeader("Files")
        } footer: {
            Text("GPX tracks from Files. Importing a file twice adds nothing.")
                .font(TTType.footnote)
        }
        .listRowBackground(Color.surfaceRaised)
    }

    /// A plain accent text button, dimmed while an import runs.
    private func accentButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(TTType.rowTitle)
            .foregroundStyle(model.isRunning ? Color.textTertiary : Color.trackexAccent)
            .disabled(model.isRunning)
    }

    @ViewBuilder
    private func reportRows(_ line: ImportReportLine) -> some View {
        if let note = line.cancelledNote {
            Text(note).font(TTType.footnote).foregroundStyle(Color.textSecondary)
        }
        row("Read (\(line.readUnit))", line.read)
        row("Kept", line.kept)
        row("Dropped in zones", line.droppedInZone)
        row("Dropped by deletions", line.droppedByTombstone)
        row("Duplicates", line.duplicates)
        if line.skipped > 0 { row("Skipped (unusable or inaccurate)", line.skipped) }
    }

    private func row(_ title: String, _ value: Int) -> some View {
        LabeledContent {
            Text(value, format: .number)
                .font(TTType.rowTitle.monospacedDigit())
                .foregroundStyle(Color.textSecondary)
        } label: {
            Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
        }
        .listRowBackground(Color.surfaceRaised)
    }
}
