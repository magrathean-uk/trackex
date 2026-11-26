import Foundation
import Synchronization
import TrackexCore
@testable import TrackexTracking

/// Scripted immediate notifications, plus a build 3 leftover fixture.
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
    }

    private let state = Mutex(State())
    var delivered: [WatchdogNotification] { state.withLock { $0.delivered } }
    var scheduledIdentifiers: [String] { state.withLock { $0.scheduledIdentifiers } }
    var removedIdentifiers: [String] { state.withLock { $0.removedIdentifiers } }
    func pending(_ id: String) -> WatchdogNotification? { state.withLock { $0.pending[id] } }

    func schedule(_ notification: WatchdogNotification) async {
        state.withLock {
            $0.scheduledIdentifiers.append(notification.identifier)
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
            }
        }
    }

    /// The system showed the time-triggered notification `id` (it is in Notification Centre).
    func markFired(_ id: String) { state.withLock { _ = $0.fired.insert(id) } }

    func isDelivered(_ identifier: String) async -> Bool? { state.withLock { $0.fired.contains(identifier) } }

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

@MainActor
final class FakeWatchdogRegionMonitor: WatchdogRegionMonitoring {
    private(set) var circles: [ZoneCircle] = []
    private var onExit: (@MainActor (WatchdogRegionExit) -> Void)?
    func start(onExit: @escaping @MainActor (WatchdogRegionExit) -> Void) { self.onExit = onExit }
    func monitor(_ circle: ZoneCircle) { circles.append(circle) }
    func exit(_ event: WatchdogRegionExit) { onExit?(event) }
}

actor WatchdogDelay {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private(set) var durations: [Duration] = []

    init() { (stream, continuation) = AsyncStream.makeStream(of: Void.self) }

    func wait(_ duration: Duration) async throws {
        durations.append(duration)
        for await _ in stream { break }
        try Task.checkCancellation()
    }

    func expire() { continuation.yield(()) }
}
