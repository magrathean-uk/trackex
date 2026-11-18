import SwiftUI
import TrackexUI
import UniformTypeIdentifiers

struct ImportView: View {
    @State private var model: ImportModel
    @State private var picking = false

    init(model: ImportModel) {
        _model = State(initialValue: model)
    }

    private static let types: [UTType] = [UTType(filenameExtension: "gpx"), .json].compactMap { $0 }

    var body: some View {
        List {
            healthSection
            filesSection
            if case let .running(text) = model.phase {
                Section {
                    HStack(spacing: TTSpace.m) {
                        ProgressView().tint(Color.trackexAccent)
                        VStack(alignment: .leading, spacing: TTSpace.xs) {
                            Text(text).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                            if let p = model.timelineProgress {
                                Text("\(p.pointsRead) points read, \(p.stored) kept")
                                    .font(TTType.caption)
                                    .foregroundStyle(Color.textSecondary)
                            }
                            Text("Keep Trackex open. The screen stays on until this finishes.")
                                .font(TTType.caption)
                                .foregroundStyle(Color.textSecondary)
                        }
                    }
                }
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
            ForEach(model.report) { line in
                Section { reportRows(line) } header: { TTListSectionHeader(line.title) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.surfaceBase)
        .navigationTitle("Import")
        .toolbarBackground(Color.surfaceBase, for: .navigationBar)
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.types, allowsMultipleSelection: true) { result in
            Task { await model.fileSelection(result) }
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
            accentButton("Choose GPX or Timeline files") { picking = true }
        } header: {
            TTListSectionHeader("Files")
        } footer: {
            Text("GPX tracks and Google Timeline exports (Records.json or the on-device export). Importing a file twice adds nothing.")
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
