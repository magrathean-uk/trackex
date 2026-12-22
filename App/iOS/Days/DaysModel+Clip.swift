import Foundation
import TrackexCore
import TrackexUI

extension DaysModel {
    /// The zone circles and the deleted areas the thumbnails are clipped with.
    struct Clip: Equatable, Sendable {
        var circles: [ZoneCircle]
        var areas: [PurgedArea]
    }

    struct Built: Equatable {
        var tracks: [LocalDay: DayTrack]
        var readAt: [LocalDay: Date]
        var clip: Clip
    }
}
