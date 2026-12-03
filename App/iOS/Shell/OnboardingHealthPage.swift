import SwiftUI
import TrackexCore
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

/// "Allow Health and import" on page 7: ask and preview, then confirm the import in the background and carry on.
/// The Loading page must never wait for a long Health import, so the confirmed import is only kicked off here;
/// the page waits (a short, bounded time) just until it has started or the preview was taken.
enum OnboardingHealthStart {
    /// How long the page waits for the import to take its preview before moving on regardless.
    static let startTimeout: Duration = .seconds(2)
    static let pollInterval: Duration = .milliseconds(50)

    /// Returns true when a preview was ready and its import was started; false (nothing started) otherwise, so the
    /// page stays on the note or error the model set.
    @MainActor
    static func run(
        prepare: @MainActor () async -> Void, previewReady: @MainActor () -> Bool,
        confirm: @escaping @MainActor () async -> Void, importRunning: @MainActor () -> Bool,
        timeout: Duration = startTimeout, poll: Duration = pollInterval
    ) async -> Bool {
        await prepare()
        guard previewReady() else { return false }
        Task { await confirm() }
        // The confirm takes the preview and sets the running flag before its first suspension, but only after
        // it has re-read the zone gate; a short run may also be over by the time this looks.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while importRunning() == false, previewReady(), clock.now < deadline {
            try? await Task.sleep(for: poll)
        }
        return true
    }
}

/// Page 7: places to leave out first (the zone gate, DEC-062), then the compact Health offer. Shown while Health
/// is available or the zones are unsettled; the flow does not move past it until the zones are settled.
struct OnboardingHealthPage: View {
    let model: AppModel
    let onContinue: @MainActor () async -> Void
    @State private var reviewingZones = false
    @State private var showZones = false
    @State private var zoneList: [Zone] = []
    @State private var startNote: String?

    init(model: AppModel, onContinue: @escaping @MainActor () async -> Void) {
        self.model = model
        self.onContinue = onContinue
    }

    private var step: OnboardingHealthStep {
        OnboardingHealthStep.step(
            zonesSettled: model.zonesSettled, healthAvailable: model.healthAvailable, reviewingZones: reviewingZones)
    }

    var body: some View {
        Group {
            switch step {
            case .places: places
            case .zones: zoneReview
            case .health: health
            case .done:
                MagraLoadingSwap(isLoading: true, height: MagraLayout.heroVisualHeight) { EmptyView() }
                    .padding(MagraSpace.xl)
                    .magraReadableColumn()
            }
        }
        // Settled with no Health to offer: nothing is left on this page.
        .task(id: step) { if step == .done { await onContinue() } }
        .task {
            for await list in model.environment.zones.updates() { zoneList = list }
        }
        .navigationDestination(isPresented: $showZones) { FeatureHost.entry(ZonesFeature.self, model.environment) }
    }

    // MARK: Places to leave out

    /// "Places to leave out" (07-places.png): restore or add zones, or start without. The restore choices keep
    /// their `zones.restoring.*` identifiers; "No zones to restore" is the inline text action.
    private var places: some View {
        OnboardingPage(
            symbol: "circle.dashed", title: "Places to leave out",
            message: "Choose places such as home or work before you import. Points inside those zones are left out.",
            primary: OnboardingAction(ZoneRestoreText.choosePlaces) { reviewingZones = true },
            secondary: OnboardingAction(ZoneRestoreText.startWithoutZones) {
                model.chooseWithoutZones(startWithoutZones: true)
            }) {
                OnboardingFactGroup {
                    OnboardingFactRow(
                        symbol: "circle.dashed", title: "Excluded zones",
                        detail: "Restore your saved zones or add one on the map.")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("zones.restoring")
                OnboardingTextButton(ZoneRestoreText.noZonesToRestore, identifier: "zones.restoring.none") {
                    model.chooseWithoutZones(startWithoutZones: false)
                }
            }
    }

    /// "Your excluded places" (onboarding-zones.png): the zones so far, then Done adding zones. Saving a zone
    /// alone never settles (N22 fix 3), so Done is offered once at least one zone exists.
    private var zoneReview: some View {
        OnboardingPage(
            symbol: "circle.dashed", title: "Your excluded places",
            message: "Review the zones to use for this import.",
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
                        OnboardingFactRow(
                            symbol: "circle.dashed", title: ZoneRestoreText.noZonesYet,
                            detail: ZoneRestoreText.noZonesYetDetail, tone: .pending)
                    } else {
                        ForEach(zoneList) { zone in
                            OnboardingFactRow(
                                symbol: "circle.dashed", title: ZoneRestoreText.displayName(zone.name),
                                detail: ZoneRestoreText.radius(zone.circle.radiusMetres))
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
            message: "Add workout routes you already have in Apple Health to your map.",
            primary: OnboardingAction(primaryTitle(running: running, asked: importer.healthAsked)) {
                if importer.healthRunning { await onContinue() } else { await allow(importer) }
            },
            secondary: OnboardingAction("Skip for Now", perform: onContinue)) {
                OnboardingFactGroup {
                    OnboardingFactRow(
                        symbol: "heart.fill", title: "Workout routes",
                        detail: "Choose which Health data Trackex can read.")
                    OnboardingFactRow(
                        symbol: "circle.dashed", title: "Excluded places stay hidden",
                        detail: "Zone exclusions also apply to imported routes.")
                }
                HealthOfferContent(model: importer, compact: true)
                if let startNote {
                    Text(startNote).font(MagraType.footnote).foregroundStyle(MagraColor.text2)
                }
            }
    }

    private func primaryTitle(running: Bool, asked: Bool) -> String {
        if running { return "Continue" }
        return asked ? "Import Health routes" : "Allow Health and import"
    }

    /// Asks for Health access (once), previews, and starts the confirmed import in the background; the page
    /// continues as soon as it has started. A preview that is not ready (cancelled, locked, an error) leaves the
    /// model's note on the page with Skip for now still there.
    private func allow(_ importer: ImportModel) async {
        startNote = nil
        let started = await OnboardingHealthStart.run(
            prepare: {
                guard importer.previews.health == nil else { return }
                if importer.healthAsked { await importer.previewHealth() } else { await importer.allowHealthAndImport() }
            },
            previewReady: { importer.previews.health != nil },
            confirm: { await importer.confirmHealthPreview() },
            importRunning: { importer.healthRunning })
        if started {
            await onContinue()
        } else if importer.healthNote == nil, importer.errors.isEmpty {
            startNote = "Health did not start. Try again, or skip for now."
        }
    }
}
