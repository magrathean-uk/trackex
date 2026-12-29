import SwiftUI
import TrackexCore
import TrackexImport
import TrackexStore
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
    @State var model: ImportModel
    @State private var picking = false
    @State private var focused = false
    @State private var backupStatus = ZoneRestore.backup?.status
    @Environment(\.importFocus) private var focus
    @Environment(\.scenePhase) private var scenePhase

    init(model: ImportModel) {
        _model = State(initialValue: model)
    }

    private static let types: [UTType] = [UTType(filenameExtension: "gpx")].compactMap { $0 }

    /// The task the screen was opened for, if any.
    private var wantedTask: ImportScreenPlan.Task? {
        switch focus {
        case .health?: .health
        case .files?: .files
        case nil: nil
        }
    }

    static let gateID = "import.zoneGate"

    /// The identifier of a task's row. A scroll finds a row only by an equal value of the same type.
    static func rowID(_ task: ImportFocus) -> String { task.rawValue }

    static func scrollID(for target: ImportScreenPlan.Target) -> String {
        switch target {
        case .zoneGate: gateID
        case .health: ImportFocus.health.rawValue
        case .files: ImportFocus.files.rawValue
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to target: ImportScreenPlan.Target?) {
        guard let target else { return }
        let id = Self.scrollID(for: target)
        // One turn later, once the list has laid out its sections.
        Task { @MainActor in proxy.scrollTo(id, anchor: .top) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            list
                .onAppear {
                    guard focus != nil, !focused else { return }
                    focused = true
                    // A blocked task shows its reason first; the task itself is shown once the block clears.
                    scroll(proxy, to: ImportScreenPlan.scrollTarget(wants: wantedTask, zonesSettled: model.zonesSettled))
                }
                .onChange(of: model.zonesSettled) { was, now in
                    // Back from the zone editor with the zones settled: the task the screen was opened for.
                    scroll(proxy, to: ImportScreenPlan.returnTarget(wants: wantedTask, wasSettled: was, nowSettled: now))
                }
        }
    }

    /// What restarts the refresh loop: the scene, and whether work is in flight (so what it changed is read at
    /// once and the loop settles to the pace that fits).
    private struct RefreshKey: Hashable {
        var active: Bool
        var working: Bool
    }

    private var refreshKey: RefreshKey {
        RefreshKey(
            active: scenePhase == .active,
            working: ImportRefreshPolicy.isWorking(
                healthImporting: model.healthRunning, filesImporting: model.fileRunning, undoing: model.undoRunning,
                previews: model.previews))
    }

    private var list: some View {
        List {
            if !model.zonesSettled {
                zoneGateSection.id(Self.gateID)
            } else if let refusal = backupStatus?.refusal {
                refusedSection(refusal)
            }
            // The work in hand first: progress with its Cancel, then what a run ended with.
            runningSections
            previewSections
            errorsAndNotes
            latestResultSection
            healthSection
            filesSection
            filePreviewSections
            if !model.runs.isEmpty {
                ImportRunsSection(model: model)
            }
            earlierResultsSection
        }
        .task(id: refreshKey) {
            // The zone gate, read first: also on the way back from the zone editor, which starts this again, so
            // zones added there open it. Then Recent imports and where each undo stands with the hub; a cheap read
            // of the store. Quick while something can change under the screen, a slow look otherwise (so a change
            // made elsewhere still shows), and none while the app is not active.
            guard refreshKey.active else { return }
            while !Task.isCancelled {
                await model.refreshZoneGate()
                await model.refreshRuns()
                await model.refreshHealthDelivery()
                let seconds = ImportRefreshPolicy.seconds(
                    importActive: refreshKey.working, runs: model.runs, zonesSettled: model.zonesSettled)
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
        .watchingZoneBackup($backupStatus)
        .navigationTitle("Import")
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.types, allowsMultipleSelection: true) { result in
            model.startFileSelection(result)
        }
    }

    @ViewBuilder private var previewSections: some View {
        if model.previews.healthChecking {
            Section {
                checkingRow("Checking Health routes", fraction: healthCheckFraction) { model.cancelHealthPreview() }
            }
        }
        if let plan = model.previews.health {
            Section {
                if plan.routeIDs.isEmpty {
                    Text("No workout routes yet.")
                        .foregroundStyle(MagraColor.text)
                    confirmRow(
                        title: "Turn On", importHint: "Adds new workout routes automatically from now on.",
                        confirm: { Task { await model.confirmHealthPreview() } },
                        cancel: { model.cancelHealthPreview() })
                } else {
                    ledger(Self.previewLines(plan.preview, unit: "Workout routes"))
                    confirmRow(
                        importHint: "Imports these workout routes. New ones are then added automatically.",
                        confirm: { Task { await model.confirmHealthPreview() } },
                        cancel: { model.cancelHealthPreview() })
                }
            } header: {
                Text("Health import preview")
            } footer: {
                if let note = plan.preview.zoneNote { Text(note) }
            }
        }
    }

    @ViewBuilder private var filePreviewSections: some View {
        if let text = model.previews.fileChecking {
            Section { checkingRow(text, fraction: nil) { model.cancelFilePreview() } }
        }
        if !model.previews.files.isEmpty {
            ForEach(model.previews.files) { file in
                Section("Preview: \(file.title)") {
                    ledger(Self.previewLines(file.preview, unit: "Tracks"))
                }
            }
            if model.previews.fileChecking == nil {
                Section {
                    confirmRow(
                        importHint: model.previews.files.count == 1
                            ? "Imports this file." : "Imports these \(model.previews.files.count) files.",
                        confirm: { model.confirmFilePreview() },
                        cancel: { model.cancelFilePreview() })
                }
            }
        }
    }

    @ViewBuilder private var runningSections: some View {
        if model.healthRunning {
            Section {
                runningRow(
                    "Importing Health routes", fraction: healthFraction, cancelling: model.healthCancelling,
                    copy: (
                        note: "If Trackex is closed, it carries on next time.",
                        cancelHint: "Stops the Health import after the current route. What is already imported is kept."
                    )
                ) { model.cancelHealth() }
            }
        }
        if let text = model.fileText {
            Section {
                runningRow(
                    text, fraction: fileFraction, cancelling: model.fileCancelling,
                    copy: (
                        note: "If Trackex closes, choose the same GPX files again to finish the import.",
                        cancelHint: "Stops the file import after the points in hand. What is already imported is kept."
                    )
                ) { model.cancelFiles() }
            }
        }
    }

    @ViewBuilder private var errorsAndNotes: some View {
        if !model.errors.isEmpty || model.fileNote != nil {
            Section {
                ForEach(model.errors.indices, id: \.self) { index in
                    Label(model.errors[index], systemImage: "exclamationmark.triangle")
                        .foregroundStyle(MagraColor.danger)
                }
            } footer: {
                if let note = model.fileNote { Text(note) }
            }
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
            caption: HealthOfferContent.runningCaption(done: p.done, total: p.total, points: p.pointsRead))
    }

    private var healthCheckFraction: Fraction? {
        guard let p = model.previews.healthProgress, p.total > 0 else { return nil }
        return Fraction(done: p.done, total: p.total, caption: HealthOfferContent.checkingCaption(done: p.done, total: p.total))
    }

    private var fileFraction: Fraction? {
        guard let p = model.fileProgress, p.total > 0 else { return nil }
        return Fraction(done: p.done, total: p.total, caption: "\(p.done.formatted()) of \(p.total.formatted()) points")
    }

    private func runningRow(
        _ text: String, fraction: Fraction?, cancelling: Bool,
        copy: (note: LocalizedStringKey, cancelHint: String), cancel: @escaping () -> Void
    ) -> some View {
        ImportProgressBlock(
            text: text, done: fraction?.done, total: fraction?.total ?? 0, caption: fraction?.caption ?? "",
            waiting: "Preparing", note: copy.note, cancelTitle: "Cancel Import", cancelling: cancelling,
            cancelHint: copy.cancelHint, cancel: cancel)
    }

    var zoneGateSection: some View {
        Section("Zones not restored") {
            if model.zoneState == .restoring {
                Text(ZoneRestoreText.title).foregroundStyle(MagraColor.text)
            } else {
                zoneGateChoices
            }
        }
    }

    @ViewBuilder private var zoneGateChoices: some View {
        if let refusal = backupStatus?.refusal {
            Text(ZoneRestoreText.refusalDetail(refusal, settled: false))
                .foregroundStyle(MagraColor.text)
        }
        Text("An import now could add points from inside them.")
            .foregroundStyle(MagraColor.text)
        zonesLink(backupStatus?.refusal == nil ? ZoneRestoreText.addZones : ZoneRestoreText.reviewZones)
        Button(ZoneRestoreText.startWithoutZones) { Task { await model.startWithoutZones() } }
            .accessibilityHint("Tracking, watch zones and imports go on without zones. Zones that arrive later still apply.")
    }

    /// A settled phone whose backup is refused: imports stay on, so the screen says what they do not leave out.
    private func refusedSection(_ refusal: ZoneBackup.Refusal) -> some View {
        Section(ZoneRestoreText.refusedTitle) {
            Text(ZoneRestoreText.refusalDetail(refusal, settled: true))
                .foregroundStyle(MagraColor.text)
            Text("An import now could add points from inside zones that are only in the backup.")
                .foregroundStyle(MagraColor.warning)
            zonesLink(ZoneRestoreText.reviewZones)
        }
    }

    private func zonesLink(_ title: String) -> some View {
        NavigationLink(title) {
            FeatureHost.entry(ZonesFeature.self, model.runtime.environment)
        }
    }
}

/// One line of a count ledger: a label and its figure.
struct CountLine: Identifiable {
    let title: String
    let value: String
    var id: String { title }
}

/// The preview rows: shown before an import is committed.
extension ImportView {
    /// A preview is being read: nothing is written yet, so Cancel leaves nothing behind.
    fileprivate func checkingRow(_ text: String, fraction: Fraction?, cancel: @escaping () -> Void) -> some View {
        ImportProgressBlock(
            text: text, done: fraction?.done, total: fraction?.total ?? 0, caption: fraction?.caption ?? "",
            waiting: "Reading", note: "Nothing is imported until you confirm.", cancelTitle: "Cancel", cancelling: false,
            cancelHint: "Stops reading. Nothing is imported.", cancel: cancel)
    }

    /// What the import would do now: routes, points, dates and what would be dropped.
    fileprivate static func previewLines(_ p: ImportPreview, unit: String) -> [CountLine] {
        var lines = [CountLine(title: unit, value: p.routes.formatted()), CountLine(title: "Points", value: p.points.formatted())]
        if let first = p.firstDay, let last = p.lastDay {
            let value = first == last
                ? DaysText.shortDate(first) : "\(DaysText.shortDate(first)) to \(DaysText.shortDate(last))"
            lines.append(CountLine(title: "Dates", value: value))
        }
        lines += [
            CountLine(title: "Would be added", value: p.receipt.stored.formatted()),
            CountLine(title: "Dropped in zones", value: p.receipt.droppedInZone.formatted()),
            CountLine(title: "Dropped by deletions", value: p.receipt.droppedByTombstone.formatted()),
            CountLine(title: "Duplicates", value: p.receipt.duplicates.formatted())
        ]
        if p.overlapping > 0 {
            lines.append(CountLine(title: ImportResultSummary.overlappingTitle, value: p.overlapping.formatted()))
        }
        if p.unreadable > 0 { lines.append(CountLine(title: "Routes that could not be read", value: p.unreadable.formatted())) }
        if p.skipped > 0 { lines.append(CountLine(title: "Skipped (unusable or inaccurate)", value: p.skipped.formatted())) }
        return lines
    }

    @ViewBuilder func ledger(_ lines: [CountLine]) -> some View {
        ForEach(lines) { line in
            LabeledContent(line.title) { Text(line.value).monospacedDigit() }
        }
    }

    /// Import (or `title`) and Cancel as list button rows; the screen has no filled primary (N8).
    @ViewBuilder
    func confirmRow(
        title: String = "Import", importHint: String, confirm: @escaping () -> Void, cancel: @escaping () -> Void
    ) -> some View {
        Button(title, action: confirm)
            .accessibilityHint(importHint)
        Button("Cancel", role: .cancel, action: cancel)
            .accessibilityHint("Nothing is imported.")
    }
}

extension ImportView {
    private var healthSection: some View {
        Section {
            // The scroll target is a row: a list scrolls to rows, not to sections.
            HealthOfferContent(model: model).id(Self.rowID(.health))
        } header: {
            Text("Apple Health")
        } footer: {
            if let note = ImportScreenPlan.blockedNote(for: .health, zonesSettled: model.zonesSettled) {
                Text(note).accessibilityIdentifier("import.health.blocked")
            } else if model.healthAvailable, model.healthAsked {
                if let text = model.automatic.footer(worked: model.healthWorked) {
                    Text(text)
                } else if !model.healthWorked {
                    Text("Trackex cannot tell whether Health access was allowed. If no routes appear, check "
                        + "Settings > Health > Data Access & Devices > Trackex.")
                }
            }
        }
    }

    private var filesSection: some View {
        // N8: Files has the same shape and action style as Apple Health above it (an explanation, then one
        // secondary action), so the screen reads top to bottom with no competing primary.
        Section {
            Button("Choose GPX Files") { picking = true }
                .disabled(model.filesBlocked || !model.zonesSettled)
                .id(Self.rowID(.files))
        } header: {
            Text("Files")
        } footer: {
            if let note = ImportScreenPlan.blockedNote(for: .files, zonesSettled: model.zonesSettled) {
                Text(note).accessibilityIdentifier("import.files.blocked")
            } else {
                Text("Importing the same file twice adds nothing.")
            }
        }
    }
}
