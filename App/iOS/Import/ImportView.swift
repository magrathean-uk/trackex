import SwiftUI
import TrackexCore
import TrackexImport
import TrackexUI
import UniformTypeIdentifiers

/// The section Settings > Data opened the Import view at (docs/design/DESIGN.md, "Settings inventory").
/// Opening it starts no import.
enum ImportFocus: String, Hashable, Sendable {
    case health = "import.health"
    case files = "import.files"
}

extension EnvironmentValues {
    /// Set by Settings on the Import entry: the view scrolls to that section once when it appears.
    @Entry var importFocus: ImportFocus?
}

struct ImportView: View {
    @State private var model: ImportModel
    @State private var picking = false
    @State private var focused = false
    @Environment(\.importFocus) private var focus

    init(model: ImportModel) {
        _model = State(initialValue: model)
    }

    private static let types: [UTType] = [UTType(filenameExtension: "gpx")].compactMap { $0 }

    var body: some View {
        ScrollViewReader { proxy in
            list
                .onAppear {
                    guard let focus, !focused else { return }
                    focused = true
                    // One turn later, once the list has laid out its sections.
                    Task { @MainActor in proxy.scrollTo(focus, anchor: .top) }
                }
        }
    }

    private var list: some View {
        List {
            if !model.zonesSettled { zoneGateSection }
            healthSection.id(ImportFocus.health)
            if model.previews.healthChecking {
                Section {
                    checkingRow("Checking Health routes", fraction: healthCheckFraction) { model.cancelHealthPreview() }
                }
                .listRowBackground(Color.surfaceRaised)
            }
            if let plan = model.previews.health {
                Section {
                    if plan.routeIDs.isEmpty {
                        Text("No workout routes yet. Turn on background import to add new ones as Health records them.")
                            .font(TTType.rowTitle)
                            .foregroundStyle(Color.textPrimary)
                        confirmRow(
                            title: "Turn on", importHint: "Adds new workout routes automatically from now on.",
                            confirm: { Task { await model.confirmHealthPreview() } },
                            cancel: { model.cancelHealthPreview() })
                    } else {
                        previewRows(plan.preview, unit: "Workout routes")
                        confirmRow(
                            importHint: "Imports these workout routes. New ones are then added automatically.",
                            confirm: { Task { await model.confirmHealthPreview() } },
                            cancel: { model.cancelHealthPreview() })
                    }
                } header: {
                    TTListSectionHeader("Health import preview")
                }
                .listRowBackground(Color.surfaceRaised)
            }
            filesSection.id(ImportFocus.files)
            if let text = model.previews.fileChecking {
                Section { checkingRow(text, fraction: nil) { model.cancelFilePreview() } }
                    .listRowBackground(Color.surfaceRaised)
            }
            if !model.previews.files.isEmpty {
                ForEach(model.previews.files) { file in
                    Section {
                        previewRows(file.preview, unit: "Tracks")
                    } header: {
                        TTListSectionHeader("Preview: \(file.title)")
                    }
                    .listRowBackground(Color.surfaceRaised)
                }
                if model.previews.fileChecking == nil {
                    Section {
                        confirmRow(
                            importHint: model.previews.files.count == 1
                                ? "Imports this file." : "Imports these \(model.previews.files.count) files.",
                            confirm: { model.confirmFilePreview() },
                            cancel: { model.cancelFilePreview() })
                    }
                    .listRowBackground(Color.surfaceRaised)
                }
            }
            if model.healthRunning {
                Section {
                    runningRow(
                        "Importing Health routes", fraction: healthFraction, cancelling: model.healthCancelling,
                        hint: "Stops the Health import after the current route. What is already imported is kept."
                    ) { model.cancelHealth() }
                }
                .listRowBackground(Color.surfaceRaised)
            }
            if let text = model.fileText {
                Section {
                    runningRow(
                        text, fraction: fileFraction, cancelling: model.fileCancelling,
                        hint: "Stops the file import after the current track. What is already imported is kept."
                    ) { model.cancelFiles() }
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
            if let note = model.fileNote {
                Section {
                    Text(note).font(TTType.footnote).foregroundStyle(Color.textSecondary)
                }
                .listRowBackground(Color.surfaceRaised)
            }
            ForEach(model.report) { line in
                Section { reportRows(line) } header: { TTListSectionHeader(line.title) }
            }
            if !model.runs.isEmpty || model.undoNote != nil {
                ImportRunsSection(model: model)
            }
        }
        .onAppear {
            // Also on the way back from the zone editor, so zones added there open the gate.
            Task { await model.refreshZoneGate() }
        }
        .task {
            // Recent imports and where each undo stands with the hub; a cheap read of the store.
            while !Task.isCancelled {
                await model.refreshRuns()
                await model.refreshZoneGate()
                try? await Task.sleep(for: .seconds(5))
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

    /// Done of total and its caption for one import in flight. Nil while the total is not yet known.
    fileprivate struct Fraction {
        var done: Int
        var total: Int
        var caption: String
    }

    private var healthFraction: Fraction? {
        guard let p = model.healthProgress, p.total > 0 else { return nil }
        return Fraction(
            done: p.done, total: p.total,
            caption: "\(p.done.formatted()) of \(p.total.formatted()) workouts, \(p.pointsRead.formatted()) points")
    }

    private var healthCheckFraction: Fraction? {
        guard let p = model.previews.healthProgress, p.total > 0 else { return nil }
        return Fraction(done: p.done, total: p.total, caption: "\(p.done.formatted()) of \(p.total.formatted()) routes read")
    }

    private var fileFraction: Fraction? {
        guard let p = model.fileProgress, p.total > 0 else { return nil }
        return Fraction(done: p.done, total: p.total, caption: "\(p.done.formatted()) of \(p.total.formatted()) points")
    }

    private func runningRow(
        _ text: String, fraction: Fraction?, cancelling: Bool, hint: String, cancel: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(text).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
            if let p = fraction {
                ProgressView(value: Double(p.done), total: Double(p.total))
                    .tint(Color.trackexAccent)
                    .accessibilityLabel("\(text) progress")
                    .accessibilityValue(p.caption)
                Text(p.caption)
                    .font(TTType.caption.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
            } else {
                ProgressView().tint(Color.trackexAccent)
                    .accessibilityLabel("\(text) progress")
                    .accessibilityValue("Preparing")
            }
            Text("You can use the app meanwhile. If Trackex is closed, it carries on from where it stopped next time.")
                .font(TTType.caption)
                .foregroundStyle(Color.textSecondary)
            Button(cancelling ? "Cancelling..." : "Cancel import", action: cancel)
                .buttonStyle(.borderless)
                .font(TTType.rowTitle)
                .foregroundStyle(cancelling ? Color.textTertiary : Color.trackexAccent)
                .disabled(cancelling)
                .accessibilityLabel(cancelling ? "Cancelling import" : "Cancel import")
                .accessibilityHint(hint)
        }
    }

    fileprivate var zoneGateSection: some View {
        Section {
            if model.zoneState == .restoring {
                Text("\(ZoneRestoreText.title)...").font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
            } else {
                Text("Your zones are not restored yet, so an import now could add points from inside them. Add your "
                    + "zones first, or start without them.")
                    .font(TTType.rowTitle)
                    .foregroundStyle(Color.textPrimary)
                NavigationLink {
                    FeatureHost.entry(ZonesFeature.self, model.runtime.environment)
                } label: {
                    Text(ZoneRestoreText.addZones).font(TTType.rowTitle).foregroundStyle(Color.trackexAccent)
                }
                accentButton(ZoneRestoreText.startWithoutZones, busy: false) { Task { await model.startWithoutZones() } }
                    .accessibilityHint("Tracking, watch zones and imports go on without zones. Zones that arrive later still apply.")
                accentButton(ZoneRestoreText.noZonesToRestore, busy: false) { Task { await model.noZonesToRestore() } }
                    .accessibilityHint("You have no zones to bring back. Tracking and imports go on without asking again.")
            }
        } header: {
            TTListSectionHeader("Zones not restored")
        }
        .listRowBackground(Color.surfaceRaised)
    }
}

/// The preview rows: shown before an import is committed.
extension ImportView {
    /// A preview is being read: nothing is written yet, so Cancel leaves nothing behind.
    fileprivate func checkingRow(_ text: String, fraction: Fraction?, cancel: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(text).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
            if let p = fraction {
                ProgressView(value: Double(p.done), total: Double(p.total))
                    .tint(Color.trackexAccent)
                    .accessibilityLabel("\(text) progress")
                    .accessibilityValue(p.caption)
                Text(p.caption)
                    .font(TTType.caption.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
            } else {
                ProgressView().tint(Color.trackexAccent)
                    .accessibilityLabel("\(text) progress")
                    .accessibilityValue("Reading")
            }
            Text("Nothing is imported until you confirm.")
                .font(TTType.caption)
                .foregroundStyle(Color.textSecondary)
            Button("Cancel", action: cancel)
                .buttonStyle(.borderless)
                .font(TTType.rowTitle)
                .foregroundStyle(Color.trackexAccent)
                .accessibilityHint("Stops reading. Nothing is imported.")
        }
    }

    /// What the import would do now: routes, points, dates and what would be dropped.
    @ViewBuilder
    func previewRows(_ p: ImportPreview, unit: String) -> some View {
        row(unit, p.routes)
        row("Points", p.points)
        if let first = p.firstDay, let last = p.lastDay {
            LabeledContent {
                Text(first == last ? first.description : "\(first.description) to \(last.description)")
                    .font(TTType.rowTitle.monospacedDigit())
                    .foregroundStyle(Color.textSecondary)
            } label: {
                Text("Dates").font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
            }
        }
        row("Would be added", p.receipt.stored)
        row("Dropped in zones", p.receipt.droppedInZone)
        row("Dropped by deletions", p.receipt.droppedByTombstone)
        row("Duplicates", p.receipt.duplicates)
        if p.skipped > 0 { row("Skipped (unusable or inaccurate)", p.skipped) }
    }

    func confirmRow(
        title: String = "Import", importHint: String, confirm: @escaping () -> Void, cancel: @escaping () -> Void
    ) -> some View {
        HStack(spacing: TTSpace.m) {
            Button(title, action: confirm)
                .buttonStyle(CapsuleButtonStyle())
                .accessibilityHint(importHint)
            Spacer()
            Button("Cancel", action: cancel)
                .buttonStyle(.borderless)
                .font(TTType.rowTitle)
                .foregroundStyle(Color.trackexAccent)
                .accessibilityHint("Nothing is imported.")
        }
    }
}

extension ImportView {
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
                    .disabled(model.healthBlocked || !model.zonesSettled)
            } else {
                accentButton("Import Health routes now", busy: model.healthBlocked || !model.zonesSettled) {
                    Task { await model.previewHealth() }
                }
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
            accentButton("Choose GPX files", busy: model.filesBlocked || !model.zonesSettled) { picking = true }
        } header: {
            TTListSectionHeader("Files")
        } footer: {
            Text("GPX tracks from Files. You see what a file adds before it is imported; importing it twice adds nothing.")
                .font(TTType.footnote)
        }
        .listRowBackground(Color.surfaceRaised)
    }

    /// A plain accent text button, dimmed while its import runs.
    private func accentButton(_ title: String, busy: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(TTType.rowTitle)
            .foregroundStyle(busy ? Color.textTertiary : Color.trackexAccent)
            .disabled(busy)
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

/// The zone gate: shown instead of imports until the zones are settled.
extension ImportView {
    /// Imports wait for the zones on a fresh install (DEC-055, DEC-062): they come back from the Keychain backup,
    /// or the owner adds them, starts without them or says there are none.
}
