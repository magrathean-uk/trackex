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

    /// Detached at the start of reset so a queued batch cannot repopulate the store or its defaults.
    @MainActor static func detachForErase() -> WatchRuntime? {
        let previous = runtime
        runtime = nil
        phoneFix = nil
        previous?.link.retire()
        previous?.context.stop()
        previous?.run.cancel()
        previous?.receiver.finishInbox()
        return previous
    }

    @MainActor static func requestLogs() async throws {
        guard let runtime else { throw WatchLogRequests.Failure.unavailable }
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
        // The minute tick lets a silent tracking watch turn into a last known one while the page stays open.
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            List {
                if let status {
                    readings(status, now: timeline.date)
                    if let line = status.staleLine(now: timeline.date) {
                        notice(line, symbol: "clock.badge.exclamationmark", tint: MagraColor.warning)
                    }
                    if status.needsReArm {
                        notice(WatchPhoneStatus.needsReArmLine, symbol: status.glyph, tint: MagraColor.danger)
                    }
                } else {
                    Text(WatchPhoneStatus.noContact)
                        .foregroundStyle(MagraColor.text2)
                }
            }
        }
        .navigationTitle("Watch")
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: ReceivedWatchContextStore.didChange)) { _ in
            Task { @MainActor in await reload() }
        }
        // A committed batch moves the acknowledged sequence without a new watch context.
        .onReceive(NotificationCenter.default.publisher(for: PhoneWatchReceiver.didAcknowledge)) { _ in
            Task { @MainActor in await reload() }
        }
    }

    private func readings(_ status: WatchPhoneStatus, now: Date) -> some View {
        // No "Watch" header under the screen's own "Watch" title.
        Section {
            StatusValueRow(title: "State", value: status.stateText(now: now))
            StatusValueRow(title: WatchPhoneStatus.reportTitle, value: status.reportText())
            StatusValueRow(title: WatchPhoneStatus.heardTitle, value: status.heardText())
            StatusValueRow(title: WatchPhoneStatus.batchesTitle, value: status.batchesText)
        } footer: {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                Text(WatchPhoneStatus.batchesNote)
                // A5: the page always says what the watch does and why its icon shows on the watch face while armed.
                Text(WatchPhoneStatus.about)
            }
        }
    }

    private func notice(_ text: String, symbol: String, tint: Color) -> some View {
        Label {
            Text(text)
                .foregroundStyle(MagraColor.text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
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

/// The objects that live for the whole process.
@MainActor
struct WatchRuntime {
    let link: WatchConnectivityLink
    let context: ContextPublisher
    let receiver: PhoneWatchReceiver
    let run: Task<Void, Never>

    static func start(
        _ environment: AppEnvironment, settings: HeartbeatSettingsStore, defaults: UserDefaults = .standard
    ) -> WatchRuntime {
        let link = WatchConnectivityLink(watchLogDirectory: AppServices.watchLogDirectory())
        let backup = ZoneRestore.backup
        let context = ContextPublisher(
            zoneStore: environment.zones, settings: settings, restored: { await backup?.waitUntilSettled() },
            diagnostics: environment.diagnostics, send: { try link.send($0) })
        let receiver = PhoneWatchReceiver(
            sink: environment.pointSink, publisher: context.publisher,
            installs: UserDefaultsWatchInstallStore(defaults: defaults), diagnostics: environment.diagnostics,
            holdTime: { body in try? await BackgroundTimeGrant.run(named: "trackex.presence", body) })
        // A Watch heard before the journal kept its own list counts at the next reset as well.
        if let install = UserDefaultsWatchInstallStore(defaults: defaults).load() { link.eraseJournal.note(install) }
        // The last watch context (its floor) is applied after the launch context and before newer deliveries.
        receiver.deliverStored(ReceivedWatchContextStore(defaults: defaults).load())
        link.attach(receiver)
        let zones = environment.zones, publisher = context.publisher
        // Each snapshot carries the zone generation read before it, so a zone edit published meanwhile wins.
        // A context sent before activation fails; once activated, the launch context goes out again.
        link.setOnActivated {
            Task {
                await backup?.waitUntilSettled()
                guard backup?.settled == true else { return }
                let asOf = await publisher.zonesGeneration
                let stored = try? await zones.zones().map(\.circle)
                _ = try? await receiver.launch(zones: stored, zonesAsOf: asOf)
            }
        }
        link.activate()
        // The launch context (stored zones and acked_seq) goes out before any batch is handled, so no
        // acknowledgement is ever published without the zones; zone edits and the heartbeat follow.
        let run = Task {
            await backup?.waitUntilSettled()
            guard !Task.isCancelled else { return }
            let asOf = await publisher.zonesGeneration
            let stored = try? await zones.zones().map(\.circle)
            await receiver.run(zones: stored, zonesAsOf: asOf)
        }
        context.launch(ack: nil)
        return WatchRuntime(link: link, context: context, receiver: receiver, run: run)
    }
}
