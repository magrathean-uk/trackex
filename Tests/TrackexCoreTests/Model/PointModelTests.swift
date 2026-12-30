import Foundation
import Testing
@testable import TrackexCore

private func point(_ ms: Int64, offset: Int, lat: Double = 50, lon: Double = 10, accuracy: Double = 5) -> Point {
    Point(timestamp: Date(epochMilliseconds: ms), utcOffsetMinutes: offset, latitude: lat, longitude: lon, altitude: nil,
          horizontalAccuracy: accuracy, speed: 1, course: 0, source: .phone)
}
