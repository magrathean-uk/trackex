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
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                if !model.zonesSettled { zoneGateSection }
                healthSection.id(ImportFocus.health)
                previewSections
                filesSection.id(ImportFocus.files)
                filePreviewSections
                runningSections
                errorsAndNotes
                ForEach(model.report) { line in
                    MagraSection(line.title) { reportContent(line) }
                }
                if !model.runs.isEmpty || model.undoNote != nil {
                    ImportRunsSection(model: model)
                }
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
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
        .navigationTitle("Import")
        .toolbarBackground(MagraColor.ground, for: .navigationBar)
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.types, allowsMultipleSelection: true) { result in
            model.startFileSelection(result)
        }
    }

    @ViewBuilder private var previewSections: some View {
        if model.previews.healthChecking {
            MagraCard {
                checkingRow("Checking Health routes", fraction: healthCheckFraction) { model.cancelHealthPreview() }
            }
        }
        if let plan = model.previews.health {
            MagraSection("Health import preview") {
                if plan.routeIDs.isEmpty {
                    MagraCard {
                        Text("No workout routes yet. Turn on background import to add new ones as Health records them.")
                            .font(MagraType.body)
                            .foregroundStyle(MagraColor.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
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
            }
        }
    }

    @ViewBuilder private var filePreviewSections: some View {
        if let text = model.previews.fileChecking {
            MagraCard { checkingRow(text, fraction: nil) { model.cancelFilePreview() } }
        }
        if !model.previews.files.isEmpty {
            ForEach(model.previews.files) { file in
                MagraSection("Preview: \(file.title)") {
                    ledger(Self.previewLines(file.preview, unit: "Tracks"))
                }
            }
            if model.previews.fileChecking == nil {
                confirmRow(
                    importHint: model.previews.files.count == 1
                        ? "Imports this file." : "Imports these \(model.previews.files.count) files.",
                    confirm: { model.confirmFilePreview() },
                    cancel: { model.cancelFilePreview() })
            }
        }
    }

    @ViewBuilder private var runningSections: some View {
        if model.healthRunning {
            MagraCard {
                runningRow(
                    "Importing Health routes", fraction: healthFraction, cancelling: model.healthCancelling,
                    copy: (
                        note: "You can use the app meanwhile. If Trackex is closed, it carries on from where it stopped next time.",
                        cancelHint: "Stops the Health import after the current route. What is already imported is kept."
                    )
                ) { model.cancelHealth() }
            }
        }
        if let text = model.fileText {
            MagraCard {
                runningRow(
                    text, fraction: fileFraction, cancelling: model.fileCancelling,
                    copy: (
                        note: "If Trackex closes, choose the same GPX files again to finish the import.",
                        cancelHint: "Stops the file import after the current track. What is already imported is kept."
                    )
                ) { model.cancelFiles() }
            }
        }
    }

    @ViewBuilder private var errorsAndNotes: some View {
        ForEach(model.errors.indices, id: \.self) { index in
            MagraCard {
                Label(model.errors[index], magra: .triangleAlert)
                    .font(MagraType.bodyEmphasized)
                    .foregroundStyle(MagraColor.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        if let note = model.fileNote {
            Text(note).font(MagraType.footnote).foregroundStyle(MagraColor.text2)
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

    fileprivate var zoneGateSection: some View {
        MagraSection("Zones not restored") {
            MagraCard {
                VStack(alignment: .leading, spacing: MagraSpace.m) {
                    if model.zoneState == .restoring {
                        Text(ZoneRestoreText.title).font(MagraType.body).foregroundStyle(MagraColor.text)
                    } else {
                        zoneGateChoices
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var zoneGateChoices: some View {
        Text("Your zones are not restored yet, so an import now could add points from inside them. Add your "
            + "zones first, or start without them.")
            .font(MagraType.body)
            .foregroundStyle(MagraColor.text)
        NavigationLink {
            FeatureHost.entry(ZonesFeature.self, model.runtime.environment)
        } label: {
            Text(ZoneRestoreText.addZones).font(MagraType.bodyEmphasized)
        }
        .buttonStyle(MagraLinkButtonStyle())
        .frame(minHeight: MagraLayout.minimumTapTarget)
        Button(ZoneRestoreText.startWithoutZones) { Task { await model.startWithoutZones() } }
            .buttonStyle(MagraSecondaryButtonStyle())
            .accessibilityHint("Tracking, watch zones and imports go on without zones. Zones that arrive later still apply.")
        Button(ZoneRestoreText.noZonesToRestore) { Task { await model.noZonesToRestore() } }
            .buttonStyle(MagraSecondaryButtonStyle())
            .accessibilityHint("You have no zones to bring back. Tracking and imports go on without asking again.")
    }
}

/// One line of a count ledger: a label and its figure.
private struct CountLine: Identifiable {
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
        if p.skipped > 0 { lines.append(CountLine(title: "Skipped (unusable or inaccurate)", value: p.skipped.formatted())) }
        return lines
    }

    fileprivate func ledger(_ lines: [CountLine]) -> some View {
        MagraRows(lines) { MagraRow($0.title, value: $0.value) }
    }

    /// Import (or `title`) and Cancel: secondary like the screen's other actions; the screen has no filled primary (N8).
    func confirmRow(
        title: String = "Import", importHint: String, confirm: @escaping () -> Void, cancel: @escaping () -> Void
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: MagraSpace.m) { confirmButtons(title, importHint, confirm, cancel) }
            VStack(alignment: .leading, spacing: MagraSpace.s) { confirmButtons(title, importHint, confirm, cancel) }
        }
    }

    @ViewBuilder
    private func confirmButtons(
        _ title: String, _ hint: String, _ confirm: @escaping () -> Void, _ cancel: @escaping () -> Void
    ) -> some View {
        Button(title, action: confirm)
            .buttonStyle(MagraSecondaryButtonStyle())
            .accessibilityHint(hint)
        Button("Cancel", action: cancel)
            .buttonStyle(MagraLinkButtonStyle())
            .font(MagraType.bodyEmphasized)
            .frame(minHeight: MagraLayout.minimumTapTarget)
            .accessibilityHint("Nothing is imported.")
    }
}

extension ImportView {
    private var healthSection: some View {
        MagraSection("Apple Health") {
            MagraCard {
                VStack(alignment: .leading, spacing: MagraSpace.m) {
                    HealthOfferContent(model: model)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.healthAvailable, model.healthAsked {
                if model.healthWorked {
                    footnote("New workout routes are added automatically in the background.")
                } else {
                    footnote("Trackex cannot tell whether Health access was allowed. If no routes appear, check "
                        + "Settings > Health > Data Access & Devices > Trackex.")
                }
            }
        }
    }

    private var filesSection: some View {
        // N8: Files has the same shape and action style as Apple Health above it (an explanation, then one
        // secondary action), so the screen reads top to bottom with no competing primary.
        MagraSection("Files") {
            MagraCard {
                VStack(alignment: .leading, spacing: MagraSpace.m) {
                    Text("Trackex can add GPX tracks from Files. You see what a file adds before it is imported; "
                        + "importing it twice adds nothing.")
                        .font(MagraType.body)
                        .foregroundStyle(MagraColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Choose GPX Files") { picking = true }
                        .buttonStyle(MagraSecondaryButtonStyle())
                        .disabled(model.filesBlocked || !model.zonesSettled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(MagraType.footnote).foregroundStyle(MagraColor.text2)
    }

    @ViewBuilder
    private func reportContent(_ line: ImportReportLine) -> some View {
        if let note = line.cancelledNote {
            footnote(note)
        }
        ledger(reportLines(line))
    }

    private func reportLines(_ line: ImportReportLine) -> [CountLine] {
        var lines = [
            CountLine(title: "Read (\(line.readUnit))", value: line.read.formatted()),
            CountLine(title: "Kept", value: line.kept.formatted()),
            CountLine(title: "Dropped in zones", value: line.droppedInZone.formatted()),
            CountLine(title: "Dropped by deletions", value: line.droppedByTombstone.formatted()),
            CountLine(title: "Duplicates", value: line.duplicates.formatted())
        ]
        if line.skipped > 0 { lines.append(CountLine(title: "Skipped (unusable or inaccurate)", value: line.skipped.formatted())) }
        return lines
    }
}
