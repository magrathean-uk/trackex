import Foundation
import SwiftUI
import TrackexCore
import TrackexTracking
import TrackexUI
import TrackexWatchSync

/// The watch link on the phone. `launch` runs from `didFinishLaunching` on every launch, including the
/// background launch iOS makes to hand over a queued watch transfer: it builds the receiver before the
/// WatchConnectivity session activates, so no delivery is missed, republishes the stored zones and
/// `acked_seq`, then commits each batch through the environment's `PointSink` before acknowledging it.
enum WatchFeature: FeatureEntry {
    @MainActor private static var runtime: WatchRuntime?
    @MainActor private static var phoneFix: (@Sendable () async -> Point?)?

    @MainActor static func launch(_ environment: AppEnvironment) {
        guard runtime == nil else { return }
        runtime = WatchRuntime.start(environment, settings: AppModel.shared.settingsStore)
        if let phoneFix { runtime?.link.setPhoneFixProvider(phoneFix) }
        let engine: PhoneTrackingEngine = AppModel.shared.services.engine
        let hasLiveFix = AppModel.shared.services.hasLiveFix
        // A still period or a zone sleep that this process has itself seen a fix in: the phone has not moved
        // since its last fix. A state only restored at relaunch does not count, the phone may be moving.
        runtime?.link.setPhoneStillProvider {
            guard await hasLiveFix() else { return false }
            return await MainActor.run {
                engine.isRunning && ((engine.stay != nil && engine.stay?.movingSince == nil) || engine.isZoneSleeping)
            }
        }
    }

    /// The phone's last recorded point, which the answer to a watch presence ping carries so the watch can
    /// tell whether the phone is near. May be set before or after `launch`.
    @MainActor static func setPhoneFixProvider(_ provider: @escaping @Sendable () async -> Point?) {
        phoneFix = provider
        runtime?.link.setPhoneFixProvider(provider)
    }

    @MainActor static func entry(_ environment: AppEnvironment) -> some View {
        WatchStatusScreen(environment: environment)
    }

    @MainActor static func settingsChanged() { runtime?.context.settingsChanged() }

    @MainActor static func requestLogs() async throws {
        guard let runtime else { throw PilotLogRequests.Failure.unavailable }
        _ = try await runtime.link.requestLogs()
    }
}

/// Settings > Watch: a read-only status screen from the last context the phone received from the watch (the
/// words and times are `WatchPhoneStatus`). It refreshes when a new context or anything else from the watch
/// arrives.
struct WatchStatusScreen: View {
    let environment: AppEnvironment
    private let store: ReceivedWatchContextStore
    @State private var status: WatchPhoneStatus?
    @State private var reloads = LatestReload()

    init(environment: AppEnvironment, store: ReceivedWatchContextStore = ReceivedWatchContextStore()) {
        self.environment = environment
        self.store = store
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                if let status {
                    readings(status)
                    if let line = status.staleLine() {
                        notice(line, symbol: "clock.badge.exclamationmark", tint: MagraColor.warning)
                    }
                    if status.needsReArm {
                        notice(WatchPhoneStatus.needsReArmLine, symbol: status.glyph, tint: MagraColor.danger)
                    }
                } else {
                    MagraCard {
                        Text(WatchPhoneStatus.noContact)
                            .font(MagraType.body)
                            .foregroundStyle(MagraColor.text2)
                    }
                }
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .navigationTitle("Watch")
        .toolbarBackground(MagraColor.ground, for: .navigationBar)
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: ReceivedWatchContextStore.didChange)) { _ in
            Task { @MainActor in await reload() }
        }
    }

    private func readings(_ status: WatchPhoneStatus) -> some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            SettingsSection("Watch") {
                StatusValueRow(title: "State", value: status.stateText())
                SettingsDivider()
                StatusValueRow(title: WatchPhoneStatus.reportTitle, value: status.reportText())
                SettingsDivider()
                StatusValueRow(title: WatchPhoneStatus.heardTitle, value: status.heardText())
                SettingsDivider()
                StatusValueRow(title: WatchPhoneStatus.batchesTitle, value: status.batchesText)
            }
            Text(WatchPhoneStatus.batchesNote)
                .font(MagraType.footnote)
                .foregroundStyle(MagraColor.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func notice(_ text: String, symbol: String, tint: Color) -> some View {
        MagraCard {
            Label {
                Text(text)
                    .font(MagraType.body)
                    .foregroundStyle(MagraColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
            }
        }
    }

    /// The saved context, with the phone's acknowledged sequence for that watch install (nil when the phone's
    /// store cannot be read, which the row says as Unknown rather than as a count).
    /// Only the latest reload publishes, so one suspended at the await never overwrites a newer saved state.
    private func reload() async {
        let store = store, sink = environment.pointSink
        await reloads.run({ () async -> WatchPhoneStatus? in
            guard let context = store.load() else { return nil }
            let acked = try? await sink.ackedSeq(installID: context.installID)
            return WatchPhoneStatus(context, ackedSeq: acked)
        }, publish: { status = $0 })
    }
}

/// The phone's persisted current watch install, so every launch republishes its stored `acked_seq`.
struct UserDefaultsWatchInstallStore: WatchInstallStoring, @unchecked Sendable {
    static let key = "watch.currentInstallID"
    let defaults: UserDefaults

    func load() -> UUID? { defaults.string(forKey: Self.key).flatMap(UUID.init(uuidString:)) }
    func save(_ id: UUID) { defaults.set(id.uuidString, forKey: Self.key) }
}

/// Refuses to send the watch an empty zone list the zone store has not confirmed. A zone read that failed at
/// launch leaves the publisher holding its initial `[]`; sent, that would wake the watch's GPS inside a zone
/// (F3). The refused context's acknowledgement stays held, and the next publish (the heartbeat) asks again.
final class EmptyZoneGate: @unchecked Sendable {
    struct Unconfirmed: Error {}

    private let store: any ZoneStoring
    private let lock = NSLock()
    private var confirmedEmpty = false

    init(store: any ZoneStoring) { self.store = store }

    func check(_ context: PhoneContext) async throws {
        guard context.zones.isEmpty, !lock.withLock({ confirmedEmpty }) else { return }
        guard let stored = try? await store.zones(), stored.isEmpty else { throw Unconfirmed() }
        lock.withLock { confirmedEmpty = true }
    }
}

/// The objects that live for the whole process.
@MainActor
struct WatchRuntime {
    let link: WatchConnectivityLink
    let context: ContextPublisher
    let receiver: PhoneWatchReceiver
    let run: Task<Void, Never>

    static func start(
        _ environment: AppEnvironment, settings: PilotSettingsStore, defaults: UserDefaults = .standard
    ) -> WatchRuntime {
        let link = WatchConnectivityLink(watchLogDirectory: AppServices.watchLogDirectory())
        let context = ContextPublisher(
            zoneStore: environment.zones, settings: settings, restored: { await ZoneRestore.settled() },
            send: { [gate = EmptyZoneGate(store: environment.zones)] in
                try await gate.check($0)
                try link.send($0)
            })
        let receiver = PhoneWatchReceiver(
            sink: environment.pointSink, publisher: context.publisher,
            installs: UserDefaultsWatchInstallStore(defaults: defaults), diagnostics: environment.diagnostics,
            holdTime: { body in try? await BackgroundTimeGrant.run(named: "trackex.presence", body) })
        // The last watch context (its floor) is applied after the launch context and before newer deliveries.
        receiver.deliverStored(ReceivedWatchContextStore(defaults: defaults).load())
        link.attach(receiver)
        let zones = environment.zones, publisher = context.publisher
        // Each snapshot carries the zone generation read before it, so a zone edit published meanwhile wins.
        // A context sent before activation fails; once activated, the launch context goes out again.
        link.setOnActivated {
            Task {
                await ZoneRestore.settled()
                let asOf = await publisher.zonesGeneration
                let stored = try? await zones.zones().map(\.circle)
                _ = try? await receiver.launch(zones: stored, zonesAsOf: asOf)
            }
        }
        link.activate()
        // The launch context (stored zones and acked_seq) goes out before any batch is handled, so no
        // acknowledgement is ever published without the zones; zone edits and the heartbeat follow.
        let run = Task {
            await ZoneRestore.settled()
            let asOf = await publisher.zonesGeneration
            let stored = try? await zones.zones().map(\.circle)
            await receiver.run(zones: stored, zonesAsOf: asOf)
        }
        context.launch(ack: nil)
        return WatchRuntime(link: link, context: context, receiver: receiver, run: run)
    }
}
