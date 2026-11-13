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
                    HStack(spacing: 12) {
                        ProgressView()
                        VStack(alignment: .leading) {
                            Text(text)
                            if let p = model.timelineProgress {
                                Text("\(p.pointsRead) points read, \(p.stored) kept")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if let error = model.error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Color.statusError) }
            }
            ForEach(model.report) { line in
                Section(line.title) { reportRows(line) }
            }
        }
        .navigationTitle("Import")
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.types, allowsMultipleSelection: true) { result in
            Task { await model.fileSelection(result) }
        }
    }

    private var healthSection: some View {
        Section {
            if !model.healthAvailable {
                Text("Health is not available on this device.").foregroundStyle(.secondary)
            } else if !model.healthAsked {
                Text("Trackex can add the routes of your Health workouts to your history. It only reads them.")
                Button("Allow Health and import") { Task { await model.allowHealthAndImport() } }
                    .disabled(model.isRunning)
            } else {
                Button("Import Health routes now") { Task { await model.importHealth() } }
                    .disabled(model.isRunning)
                Text("New workout routes are added automatically in the background.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let note = model.healthNote { Text(note).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Apple Health")
        }
    }

    private var filesSection: some View {
        Section {
            Button("Choose GPX or Timeline files") { picking = true }.disabled(model.isRunning)
        } header: {
            Text("Files")
        } footer: {
            Text("GPX tracks and Google Timeline exports (Records.json or the on-device export). Importing a file twice adds nothing.")
        }
    }

    @ViewBuilder
    private func reportRows(_ line: ImportReportLine) -> some View {
        row("Read (\(line.readUnit))", line.read)
        row("Kept", line.kept)
        row("Dropped in zones", line.droppedInZone)
        row("Dropped by deletions", line.droppedByTombstone)
        row("Duplicates", line.duplicates)
    }

    private func row(_ title: String, _ value: Int) -> some View {
        LabeledContent(title) { Text(value, format: .number) }
    }
}
