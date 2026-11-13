import Foundation
import Synchronization
import TrackexCore
@testable import TrackexTracking

/// A fake notification centre that also plays the operating system: a pending leave-circle trigger fires once
/// when `moveDevice(to:)` takes the device outside its circle.
final class FakeWatchdogCentre: WatchdogNotificationCentre {
    private struct State {
        var pending: [String: WatchdogNotification] = [:]
        var delivered: [WatchdogNotification] = []
        var scheduledIdentifiers: [String] = []
    }

    private let state = Mutex(State())
    var delivered: [WatchdogNotification] { state.withLock { $0.delivered } }
    var scheduledIdentifiers: [String] { state.withLock { $0.scheduledIdentifiers } }
    func pending(_ id: String) -> WatchdogNotification? { state.withLock { $0.pending[id] } }

    func schedule(_ notification: WatchdogNotification) async {
        state.withLock {
            $0.scheduledIdentifiers.append(notification.identifier)
            switch notification.trigger {
            case .immediate:
                $0.pending[notification.identifier] = nil
                $0.delivered.removeAll { $0.identifier == notification.identifier }
                $0.delivered.append(notification)
            case .leavingCircle:
                $0.pending[notification.identifier] = notification
            }
        }
    }

    func remove(identifiers: [String]) async {
        state.withLock { state in
            for id in identifiers {
                state.pending[id] = nil
                state.delivered.removeAll { $0.identifier == id }
            }
        }
    }

    /// Moves the device; fires every pending trigger whose circle it has left, once.
    func moveDevice(to coordinate: Coordinate) {
        state.withLock { state in
            for (id, note) in state.pending {
                guard case .leavingCircle(let circle) = note.trigger,
                      WatchdogGeometry.distance(circle.centre, coordinate) > circle.radiusMetres else { continue }
                state.pending[id] = nil
                state.delivered.append(note)
            }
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
