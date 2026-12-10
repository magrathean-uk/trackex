import SwiftUI
import UIKit
import TrackexCore
import TrackexUI

/// The pure all-time map (docs/design/DESIGN.md, "Pure Map"), the root of the Map tab's `NavigationStack`:
/// every clipped, speed-coloured route edge to edge under the status area and the tab bar, with no bar,
/// filter, strip or speed switch. The route speed key (`MapSpeedLegend`) is anchored
/// bottom-leading inside the safe area above the tab bar, with a row left free below it for MapKit's logo and
/// Legal link; it shows in every state, loading and empty included. A tapped route pushes the `DayFeature`
/// entry for its day; coming back reads the history again, so a day deleted there is gone. Loading, failure
/// and emptiness are spoken as the map's accessibility value. Paired history states appear above the map. The overlay
/// draws with `GlowRenderCore` itself rather than
/// `environment.renderer`, which the shell still fills with a stand-in that draws nothing.
struct MapRoot: View {
    let environment: AppEnvironment
    @State private var model: MapModel
    @Environment(\.mapShellStatus) private var shellStatus
    @Environment(\.reportHistoryFreshness) private var reportFreshness
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(environment: AppEnvironment) {
        self.environment = environment
        _model = State(initialValue: MapModel(
            history: DaysUITest.history(environment.history), zones: SampleReaderZones.of(environment),
            tiles: DaysUITest.mode == nil ? environment.routeTiles : nil))
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            GlowMapView(model: model, renderer: GlowRenderCore(), spokenState: accessibilityValue)
                .ignoresSafeArea()
            MapSpeedLegend()
                .padding(.horizontal, TrackexLayout.mapEdgeInset)
                .padding(.top, TrackexLayout.mapEdgeInset)
                .padding(.bottom, TrackexLayout.mapAttributionClearance + MagraSpace.xs)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            if showsRoutesReturn {
                ShowMyRoutesButton { model.showMyRoutes() }
                    .padding(.horizontal, TrackexLayout.mapEdgeInset)
                    .padding(.bottom, TrackexLayout.mapAttributionClearance + MagraSpace.xs)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
            }
        }
        .animation(TrackexMotion.contentSwap(reduceMotion: reduceMotion), value: showsRoutesReturn)
        .overlay(alignment: .topLeading) {
            if DemoMode.isOnNow {
                SampleDataChip()
            } else {
                VStack(alignment: .leading, spacing: MagraSpace.s) {
                    if model.recoveryHold != nil || (shellStatus.isPaired && shellStatus.pairingLoss == nil) {
                        historyNotice
                    }
                    if shellStatus.recordingHeld {
                        // U-F6: recording waits for the zones; Settings carries the badge and the way to settle them.
                        notice("Recording is on hold until your zones are set up. Settings has the details.",
                               identifier: "map.recordingHeld")
                    }
                }
                .padding(.horizontal, MagraSpace.screenPadding)
                .padding(.top, MagraSpace.s)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $model.openedDay) { day in
            FeatureHost.entry(DayFeature.self, environment)
                .environment(\.openedDay, day)
                .toolbar(.hidden, for: .tabBar)
        }
        .onChange(of: model.openedDay) { previous, current in
            // A day may have been deleted there: every mounted reader (this map and Days) reads again at
            // once through `HistoryChanges`. One reload runs at a time, so this and the foreground
            // refresh below never double the requests.
            if previous != nil, current == nil { HistoryChanges.post() }
        }
        .task { await model.load() }
        .task { await model.followZones() }
        .onAppear { Task { await model.reloadIfStale() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.trimForBackground() }
            guard phase == .active else { return }
            Task { await model.reloadIfStale() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            model.trimForBackground()
        }
        .onReceive(NotificationCenter.default.publisher(for: HistoryChanges.didChange)) { _ in
            // Days pulled to refresh or a day was deleted from another tab: read the geometry again.
            Task { await model.reloadIfStale(maxAge: 0) }
        }
        .onChange(of: shellStatus.outbox?.lastUploadAt) {
            // New points reached the hub: show them, without waiting for the next foreground.
            guard scenePhase == .active else { return }
            Task { await model.refreshAfterUpload() }
        }
        .onChange(of: ImportRuntime.shared(for: environment).model.finishedRuns) {
            // Any finished import run (Health from launch, background delivery or the button, or a file)
            // reads the history once; its upload ticks are coalesced above.
            Task { await model.refreshAfterImport() }
        }
        .onChange(of: model.displayedFreshness, initial: true) { _, value in reportFreshness(value) }
    }

    /// A2: no route in view of a history that has some, while nothing more pressing is shown.
    private var showsRoutesReturn: Bool {
        guard model.routesOutOfView, model.recoveryHold == nil, model.recordedDayCount > 0 else { return false }
        if case .ready = model.phase { return true }
        return false
    }

    @ViewBuilder private var historyNotice: some View {
        switch model.phase {
        case .loading:
            EmptyView()
        case .failed(let message) where model.recoveryHold != nil:
            notice(model.recoveryHold?.mapCaption ?? message, identifier: "map.historyHeld", retry: true)
        case .failed:
            notice(NetworkPath.shared.isOffline ? "Offline. Check your connection and try again." : "Map history could not be loaded.",
                   identifier: "map.historyUnavailable", retry: true)
        case .ready where model.isStale:
            notice(model.staleNotice.caption, identifier: model.staleNotice.retry ? "map.historyUnavailable" : "map.historySaved",
                   retry: model.staleNotice.retry)
        case .ready where model.routesHeldForTiles:
            // M1: above the local budget the history is drawn from tiles only; while they are held back (a
            // deletion the hub has not confirmed) the map says so instead of stroking every line itself.
            notice("Your routes come back once the hub confirms the latest change.", identifier: "map.routesHeld")
        case .ready where model.recordedDayCount == 0:
            notice("Your first recorded day will appear here.", identifier: "map.historyEmpty")
        case .ready:
            EmptyView()
        }
    }

    private func notice(_ message: String, identifier: String, retry: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: MagraSpace.xs) {
            Text(message)
                .font(MagraType.body)
                .foregroundStyle(MagraColor.text)
                .fixedSize(horizontal: false, vertical: true)
            if retry {
                Button("Try Again") { Task { await model.reload() } }
                    .buttonStyle(MagraSecondaryButtonStyle(tint: .danger))
                    .accessibilityLabel("Try loading map history again")
                    .accessibilityIdentifier("map.historyRetry")
            }
        }
        .padding(MagraSpace.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        // The map is always dark, so the notice floating on it is too.
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    /// Loading, failed, empty, saved history or the number of recorded days, for VoiceOver and the UI tests.
    private var accessibilityValue: String {
        switch model.phase {
        case .loading: return "Loading history"
        case .failed:
            if let reason = model.recoveryHold { return "History held. \(reason.mapCaption)" }
            return "History could not be loaded"
        case .ready:
            if model.loadFailed { return String(model.staleNotice.caption.dropLast()) }
            let count = model.recordedDayCount
            if count == 0 { return "No recorded days" }
            let days = count == 1 ? "1 recorded day" : "\(count) recorded days"
            return model.isStale ? "\(days), saved history" : days
        }
    }
}

/// Posted when a view changed or retried the history (Days refresh, back from a Day) and after every local
/// deletion (`BroadcastingDeletions`, with its target), so every mounted reader of the history reads it again
/// and a deleted day leaves at once, offline included.
enum HistoryChanges {
    static let didChange = Notification.Name("trackex.historyDidChange")
    static let deletionKey = "deletion"

    /// `sender` is the reader that already read again itself; it skips its own notice.
    @MainActor static func post(deletion: DeletionTarget? = nil, sender: AnyObject? = nil) {
        NotificationCenter.default.post(
            name: didChange, object: sender, userInfo: deletion.map { [deletionKey: $0] })
    }

    /// Whether `reader` should read again for this notice: always, unless it sent it itself.
    static func concerns(_ notification: Notification, reader: AnyObject) -> Bool {
        (notification.object as AnyObject?) !== reader
    }

    /// The local deletion a notification reports, if any.
    static func deletion(in notification: Notification) -> DeletionTarget? {
        notification.userInfo?[deletionKey] as? DeletionTarget
    }
}

/// The app's `DeletionCoordinator`: every local deletion the store accepted is announced through
/// `HistoryChanges`, whichever screen made it, so Map and Days drop the day or area at once.
struct BroadcastingDeletions: DeletionCoordinator {
    let base: any DeletionCoordinator

    func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        let ticket = try await base.delete(target)
        await MainActor.run { HistoryChanges.post(deletion: target) }
        return ticket
    }

    func state(of id: DeletionID) async throws -> DeletionState { try await base.state(of: id) }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> { base.updates(for: id) }
    func pending() async throws -> [DeletionTicket] { try await base.pending() }
}

/// The "Sample data" label every screen showing the sample carries (item 12G, docs/design/mockups/tabs.js
/// "sample"): the map, Days and a Day. One style: the same caption in a capsule. On the always-dark map and
/// a Day's map it floats on its own dark surface (`onMap`); on Days it is a plain toolbar label, because the
/// toolbar already draws the capsule (a second one would be a pill inside a pill).
struct SampleDataLabel: View {
    var onMap = true

    var body: some View {
        if onMap {
            label
                .padding(.vertical, MagraSpace.s)
                .padding(.horizontal, MagraSpace.m)
                .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
                .environment(\.colorScheme, .dark)
        } else {
            label
        }
    }

    private var label: some View {
        Text(DemoText.chip)
            .font(TrackexType.caption)
            .foregroundStyle(MagraColor.text)
            .accessibilityIdentifier("sampleData.label")
    }
}

/// The map's placement of the label.
struct SampleDataChip: View {
    var body: some View {
        SampleDataLabel()
            .padding(.top, TrackexLayout.mapChromeTop)
            .padding(.leading, TrackexLayout.mapEdgeInset)
            .accessibilityIdentifier("map.sampleChip")
    }
}

/// A Day's placement of the label: top leading as on the map, just under the day bar.
struct SampleDataDayChip: View {
    let barHeight: CGFloat

    var body: some View {
        SampleDataLabel()
            .padding(.top, TrackexLayout.mapChromeTop + barHeight + MagraSpace.s)
            .padding(.leading, TrackexLayout.mapEdgeInset)
            .accessibilityIdentifier("day.sampleChip")
    }
}

/// A2's way back to the routes (`map.showRoutes`): a small floating capsule at bottom trailing, level with the
/// speed key, that frames the whole history. It is not a locate-me control: it never shows the owner's position.
struct ShowMyRoutesButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Show My Routes", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                .font(TrackexType.mapPill)
                .foregroundStyle(MagraColor.text)
                .padding(.horizontal, MagraSpace.m)
                .frame(minHeight: MagraLayout.minimumTapTarget)
                .trackexFloatingSurface(Capsule())
        }
        .buttonStyle(.plain)
        // The map is always dark, so the control floating on it is too.
        .environment(\.colorScheme, .dark)
        .accessibilityHint("Shows all of your routes on the map")
        .accessibilityIdentifier("map.showRoutes")
    }
}
