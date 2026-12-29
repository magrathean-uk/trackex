import SwiftUI
import TrackexCore
import TrackexStore
import TrackexUI

/// Which part of page 7 shows (docs/design/DESIGN.md, "First run", page 7). The zones come first: a fresh
/// install waits for them (DEC-062), so "Places to leave out" (and its review of the zones) shows until they
/// are settled, and only then the Health offer. Without Health the page has nothing left to show once the zones
/// are settled and moves on.
enum OnboardingHealthStep: Equatable, Sendable {
    case places, zones, health, done

    static func step(zonesSettled: Bool, healthAvailable: Bool, reviewingZones: Bool) -> OnboardingHealthStep {
        if !zonesSettled { return reviewingZones ? .zones : .places }
        return healthAvailable ? .health : .done
    }
}

/// Page 7: places to leave out first (the zone gate, DEC-062), then the compact Health offer. Shown while Health
/// is available or the zones are unsettled; the flow does not move past it until the zones are settled. After "Set
/// Up Later" (`zonesOnly`) it asks for the places alone: that needs no hub, and nothing is recorded before it.
struct OnboardingHealthPage: View {
    let model: AppModel
    let zonesOnly: Bool
    let onContinue: @MainActor () async -> Void
    @State private var reviewingZones = false
    @State private var showZones = false
    @State private var zoneList: [Zone] = []
    @State private var startNote: String?
    @State private var backupStatus = ZoneRestore.backup?.status

    init(model: AppModel, zonesOnly: Bool = false, onContinue: @escaping @MainActor () async -> Void) {
        self.model = model
        self.zonesOnly = zonesOnly
        self.onContinue = onContinue
    }

    private var step: OnboardingHealthStep {
        OnboardingHealthStep.step(
            zonesSettled: model.zonesSettled, healthAvailable: model.healthAvailable && !zonesOnly,
            reviewingZones: reviewingZones)
    }

    /// Why the backup was not restored, said on every part of the page; nil while no merge is refused.
    private var refusalNote: String? {
        backupStatus?.refusal.map { ZoneRestoreText.refusalDetail($0, settled: model.zonesSettled) }
    }

    var body: some View {
        Group {
            switch step {
            case .places: places
            case .zones: zoneReview
            case .health: health
            case .done:
                ProgressView()
                    .padding(MagraSpace.xl)
                    .magraReadableColumn()
            }
        }
        // Settled with no Health to offer: nothing is left on this page.
        .task(id: step) { if step == .done { await onContinue() } }
        .task {
            for await list in model.environment.zones.updates() { zoneList = list }
        }
        .watchingZoneBackup($backupStatus)
        .navigationDestination(isPresented: $showZones) { FeatureHost.entry(ZonesFeature.self, model.environment) }
    }

    // MARK: Places to leave out

    /// "Places to leave out" (07-places.png): restore or add zones, or start without. The restore choices keep
    /// their `zones.restoring.*` identifiers. "No Zones to Restore" is not offered beside "Start Without Zones":
    /// both go on at once and adopt zones that arrive later, so the page offers that choice once.
    private var places: some View {
        OnboardingPage(
            symbol: "circle.dashed", title: "Places to leave out",
            message: refusalNote ?? "Nothing inside a zone, such as home or work, is recorded or imported.",
            primary: OnboardingAction(ZoneRestoreText.choosePlaces) { reviewingZones = true },
            secondary: OnboardingAction(ZoneRestoreText.startWithoutZones) {
                model.chooseWithoutZones(startWithoutZones: true)
            })
    }

    /// "Your excluded places" (onboarding-zones.png): the zones so far, then Done Adding Zones. Saving a zone
    /// alone never settles (N22 fix 3), so Done is offered once at least one zone exists.
    private var zoneReview: some View {
        OnboardingPage(
            symbol: "circle.dashed", title: "Zones", message: refusalNote,
            primary: zoneList.isEmpty
                ? OnboardingAction(ZoneRestoreText.addZone, identifier: "zones.restoring.add") { showZones = true }
                : OnboardingAction(ZoneRestoreText.doneAddingZones, identifier: "zones.restoring.done") {
                    model.doneAddingZones()
                },
            secondary: zoneList.isEmpty
                ? nil
                : OnboardingAction(ZoneRestoreText.editZones, identifier: "zones.restoring.add") { showZones = true },
            back: .action { reviewingZones = false }) {
                OnboardingFactGroup {
                    if zoneList.isEmpty {
                        OnboardingFactRow(symbol: nil, title: ZoneRestoreText.noZonesYet, tone: .pending)
                    } else {
                        ForEach(zoneList) { zone in
                            OnboardingFactRow(
                                symbol: nil, title: ZoneRestoreText.displayName(zone.name),
                                detail: ZoneRadiusText.short(zone.circle.radiusMetres))
                        }
                    }
                }
            }
    }

    // MARK: Health

    /// "Import from Health" (onboarding-health.png): the compact offer with Allow and Skip.
    private var health: some View {
        let importer = model.healthImport
        let running = importer.healthRunning
        return OnboardingPage(
            symbol: "heart.fill", title: "Import from Health",
            primary: OnboardingAction(Self.primaryTitle(running: running, asked: importer.healthAsked)) {
                if importer.healthRunning { await onContinue() } else { await allow(importer) }
            },
            secondary: OnboardingAction("Skip for Now", perform: onContinue)) {
                if let refusalNote {
                    Text(refusalNote).font(MagraType.footnote).foregroundStyle(MagraColor.warning)
                }
                HealthOfferContent(model: importer, compact: true)
                if !running {
                    Text(HealthImportStart.explanation).font(MagraType.footnote).foregroundStyle(MagraColor.text2)
                }
                if let startNote, !running {
                    Text(startNote).font(MagraType.footnote).foregroundStyle(MagraColor.text2)
                }
            }
    }

    static func primaryTitle(running: Bool, asked: Bool) -> String {
        if running { return "Continue" }
        return asked ? "Import Health Routes" : "Allow Health and Import"
    }

    /// Asks for Health access (once), previews, and starts the confirmed import in the background; the page
    /// continues as soon as it has started. A preview that is not ready (cancelled, locked, an error) leaves the
    /// model's note on the page with Skip for now still there.
    private func allow(_ importer: ImportModel) async {
        startNote = nil
        let outcome = await HealthImportStart.run(
            prepare: {
                guard importer.previews.health == nil else { return }
                if importer.healthAsked { await importer.previewHealth() } else { await importer.allowHealthAndImport() }
            },
            previewReady: { importer.previews.health != nil },
            confirm: { await importer.confirmHealthPreview() },
            importRunning: { importer.healthRunning })
        if outcome.movesOn {
            await onContinue()
        } else if let note = HealthImportStart.note(outcome) {
            // Slow or refused: stay here, say so, and keep Skip for Now. A slow start's Continue appears when it runs.
            startNote = note
        } else if outcome == .noPreview, importer.healthNote == nil, importer.errors.isEmpty {
            startNote = "The Health import did not start."
        }
    }
}
