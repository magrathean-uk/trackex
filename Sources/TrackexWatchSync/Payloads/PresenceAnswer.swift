import Foundation
import TrackexCore

/// Phone to watch answer to a `PresencePing`, queued with `transferUserInfo` under its own key. WatchConnectivity
/// also travels over Wi-Fi and Apple's relay, so an answer alone does not show that the phone is near: it
/// echoes the ping's id and carries the phone's last known fix, and the watch compares that with its own.
public struct PresenceAnswer: Sendable, Hashable {
    public static let key = "presence_answer"
    static let latitudeKey = "lat"
    static let longitudeKey = "lon"
    static let accuracyKey = "accuracy"
    static let fixAtKey = "fix_at"

    /// Two fixes at most this far apart, plus both accuracies, count as the same place.
    public static let nearMetres: Double = 150

    /// A position with its horizontal accuracy in metres (negative: unknown) and its time.
    public struct Fix: Sendable, Hashable, Codable {
        public var latitude: Double
        public var longitude: Double
        public var horizontalAccuracy: Double
        public var timestamp: Date

        public init(latitude: Double, longitude: Double, horizontalAccuracy: Double, timestamp: Date) {
            self.latitude = latitude
            self.longitude = longitude
            self.horizontalAccuracy = horizontalAccuracy
            self.timestamp = timestamp
        }

        public init(_ point: Point) {
            self.init(
                latitude: point.latitude, longitude: point.longitude, horizontalAccuracy: point.horizontalAccuracy,
                timestamp: point.timestamp)
        }

        /// A fix that can be compared: a real coordinate with a known accuracy.
        public var isUsable: Bool {
            horizontalAccuracy >= 0 && horizontalAccuracy.isFinite
                && (-90...90).contains(latitude) && (-180...180).contains(longitude)
        }

        /// Haversine distance in metres.
        public func distance(to other: Fix) -> Double {
            let lat1 = latitude * .pi / 180
            let lat2 = other.latitude * .pi / 180
            let dLat = lat2 - lat1
            let dLon = (other.longitude - longitude) * .pi / 180
            let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
            return 2 * Contract.earthRadiusMetres * asin(min(1, sqrt(h)))
        }

        /// The newest usable fix of `fixes`, or nil when none is usable.
        public static func newest(_ fixes: Fix?...) -> Fix? {
            fixes.compactMap { $0 }.filter(\.isUsable).max { $0.timestamp < $1.timestamp }
        }
    }

    public enum Verdict: String, Sendable, Hashable {
        case near, far
    }

    /// The ping this answers.
    public var pingID: UUID
    /// The phone's last known fix; nil when it has none.
    public var fix: Fix?

    public init(pingID: UUID, fix: Fix?) {
        self.pingID = pingID
        self.fix = fix
    }

    /// Near when either side has no usable fix, or the two lie within `nearMetres` plus both accuracies.
    public func verdict(watch: Fix?) -> Verdict {
        guard let gap = distance(watch: watch), let fix, let watch else { return .near }
        return gap <= Self.nearMetres + fix.horizontalAccuracy + watch.horizontalAccuracy ? .near : .far
    }

    /// Metres between the phone's fix and the watch's, when both are usable.
    public func distance(watch: Fix?) -> Double? {
        guard let fix, fix.isUsable, let watch, watch.isUsable else { return nil }
        return fix.distance(to: watch)
    }

    /// The `transferUserInfo` dictionary: the ping id, and the fix when there is one.
    public var userInfo: [String: Any] {
        var info: [String: Any] = [Self.key: pingID.uuidString.lowercased()]
        if let fix {
            info[Self.latitudeKey] = fix.latitude
            info[Self.longitudeKey] = fix.longitude
            info[Self.accuracyKey] = fix.horizontalAccuracy
            info[Self.fixAtKey] = fix.timestamp.timeIntervalSince1970
        }
        return info
    }

    /// The answer in a received dictionary, or nil when the dictionary is anything else.
    public init?(userInfo: [String: Any]) {
        guard let text = userInfo[Self.key] as? String, let id = UUID(uuidString: text) else { return nil }
        switch userInfo.count {
        case 1:
            self.init(pingID: id, fix: nil)
        case 5:
            guard let lat = userInfo[Self.latitudeKey] as? Double, let lon = userInfo[Self.longitudeKey] as? Double,
                  let accuracy = userInfo[Self.accuracyKey] as? Double, let seconds = userInfo[Self.fixAtKey] as? Double,
                  lat.isFinite, lon.isFinite, accuracy.isFinite, seconds.isFinite else { return nil }
            let fix = Fix(latitude: lat, longitude: lon, horizontalAccuracy: accuracy, timestamp: Date(timeIntervalSince1970: seconds))
            self.init(pingID: id, fix: fix)
        default:
            return nil
        }
    }
}
