import Foundation
import Synchronization
import TrackexCore
@testable import TrackexTracking

/// Scripted notifications, plus a build 3 leftover fixture. With a clock, an alert scheduled for later is delivered
/// only once its time has come, as iOS shows it; without one it counts as delivered at once.
final class FakeWatchdogCentre: WatchdogNotificationCentre {
    private struct State {
        var pending: [String: WatchdogNotification] = [:]
        var delivered: [WatchdogNotification] = []
        var scheduledIdentifiers: [String] = []
        var removedIdentifiers: [String] = []
        var failures = 0
        var fired: Set<String> = []
        var refusal: String?
        var refusalReads = 0
        /// When each alert scheduled for later is shown.
        var due: [String: Date] = [:]
    }

    private let state = Mutex(State())
    private let clock: VirtualClock?

    init(clock: VirtualClock? = nil) { self.clock = clock }

    @MainActor var delivered: [WatchdogNotification] {
        let now = clock?.now
        return state.withLock { state in
            state.delivered.filter { note in
                guard let now, let due = state.due[note.identifier] else { return true }
                return due <= now
            }
        }
    }

    /// Everything the centre holds, shown or still waiting for its time.
    var standing: Set<String> { state.withLock { Set($0.delivered.map(\.identifier)) } }
    var scheduledIdentifiers: [String] { state.withLock { $0.scheduledIdentifiers } }
    var removedIdentifiers: [String] { state.withLock { $0.removedIdentifiers } }

    /// A request still waiting for its time, or a seeded leftover.
    @MainActor func pending(_ id: String) -> WatchdogNotification? {
        let now = clock?.now
        return state.withLock { state in
            if let now, let due = state.due[id], due > now { return state.delivered.first { $0.identifier == id } }
            return state.pending[id]
        }
    }

    func schedule(_ notification: WatchdogNotification) async {
        var due: Date?
        if case .after(let seconds) = notification.trigger { due = await clock?.now.addingTimeInterval(seconds) }
        let shownAt = due
        state.withLock {
            $0.scheduledIdentifiers.append(notification.identifier)
            $0.due[notification.identifier] = shownAt
            $0.pending[notification.identifier] = nil
            $0.delivered.removeAll { $0.identifier == notification.identifier }
            $0.delivered.append(notification)
        }
    }

    /// Notifications not allowed (`denied`, `not_determined`), or allowed again with nil.
    func refuse(_ status: String?) { state.withLock { $0.refusal = status } }
    var refusalReads: Int { state.withLock { $0.refusalReads } }

    func notificationRefusal() async -> String? {
        state.withLock { state in
            state.refusalReads += 1
            return state.refusal
        }
    }

    /// The next `count` adds fail as the notification centre would refuse them.
    func failNextAdds(_ count: Int) { state.withLock { $0.failures = count } }

    func scheduleReporting(_ notification: WatchdogNotification) async -> WatchdogScheduleResult {
        if let refusal = state.withLock({ $0.refusal }) { return .notAuthorised(refusal) }
        let fail = state.withLock { state -> Bool in
            guard state.failures > 0 else { return false }
            state.failures -= 1
            return true
        }
        if fail { return .failed("UNErrorDomain 1") }
        await schedule(notification)
        return .scheduled(alertSetting: nil)
    }

    func remove(identifiers: [String]) async {
        state.withLock { state in
            for id in identifiers {
                state.removedIdentifiers.append(id)
                state.pending[id] = nil
                state.delivered.removeAll { $0.identifier == id }
                state.fired.remove(id)
                state.due[id] = nil
            }
        }
    }

    /// The system showed the time-triggered notification `id` (it is in Notification Centre).
    func markFired(_ id: String) { state.withLock { _ = $0.fired.insert(id) } }

    /// Marked as fired, or with a clock shown by now.
    func isDelivered(_ identifier: String) async -> Bool? {
        if state.withLock({ $0.fired.contains(identifier) }) { return true }
        guard clock != nil else { return false }
        return await delivered.contains { $0.identifier == identifier }
    }

    func seedLegacy() {
        let note = WatchdogNotification(
            identifier: WatchdogIdentifiers.leaveCircle, reason: .notRunningWhileMoving,
            title: "Tracking has stopped", body: "build 3", trigger: .immediate)
        state.withLock {
            $0.pending[note.identifier] = note
            $0.delivered.append(note)
        }
    }
}

/// Waits until grace timer `number` is installed and the alert scheduled with it is with the notification centre, so
/// time moved on afterwards cannot overtake the add.
@MainActor
func settleTimer(_ number: Int, _ clock: VirtualClock, _ dog: PhoneWatchdog) async {
    await settle("timer \(number)") { clock.installed == number }
    await dog.notificationsSettled()
}

struct FixedRadius: WatchdogSettings {
    var value: Double?
    func leaveRadiusMetres() -> Double? { value }
}

enum WatchdogFixtures {
    static let origin = Coordinate(latitude: 51.0, longitude: 0.0)

    /// A point `metresNorth` north of the origin.
    static func point(metresNorth: Double, at seconds: TimeInterval = 0) -> Point {
        Point(
            timestamp: Date(timeIntervalSince1970: 1_000_000 + seconds), utcOffsetMinutes: 0,
            latitude: origin.latitude + metresNorth / 111_195, longitude: origin.longitude,
            altitude: nil, horizontalAccuracy: 5, speed: 1, course: 0, source: .phone)
    }
}

/// Core Location's rule for a leave region: an exit comes only when the phone crosses from inside to outside the
/// circle set last. A circle set around a place the phone is not in stays silent until the phone has been inside.
@MainActor
final class FakeWatchdogRegionMonitor: WatchdogRegionMonitoring {
    private(set) var circles: [ZoneCircle] = []
    private var phone: Coordinate?
    private var isInside = false
    private var onExit: (@MainActor (WatchdogRegionExit) -> Void)?
    private var onFix: (@MainActor (WatchdogFix) -> Void)?

    /// A fix was asked for and none has been given yet.
    var isFixRequested: Bool { onFix != nil }

    init(phone: Coordinate? = nil) { self.phone = phone }

    func start(onExit: @escaping @MainActor (WatchdogRegionExit) -> Void) { self.onExit = onExit }

    func monitor(_ circle: ZoneCircle) {
        circles.append(circle)
        isInside = holdsPhone(circle)
    }

    func requestFix(_ onFix: @escaping @MainActor (WatchdogFix) -> Void) { self.onFix = onFix }

    /// Answers the request with `fix`.
    func give(_ fix: WatchdogFix) {
        let answer = onFix
        onFix = nil
        answer?(fix)
    }

    /// The phone moves; `fix` is what Core Location knows of its place at that moment.
    func move(to coordinate: Coordinate, fix: WatchdogFix?) {
        phone = coordinate
        guard let circle = circles.last else { return }
        let wasInside = isInside
        isInside = holdsPhone(circle)
        if wasInside, !isInside { onExit?(WatchdogRegionExit(circle: circle, fix: fix)) }
    }

    private func holdsPhone(_ circle: ZoneCircle) -> Bool {
        phone.map { WatchdogGeometry.distance(circle.centre, $0) < circle.radiusMetres } ?? false
    }
}
