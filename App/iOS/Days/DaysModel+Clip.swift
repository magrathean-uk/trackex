import Foundation
import TrackexCore
import TrackexUI

extension DaysModel {
    /// The zone circles and the deleted areas the thumbnails are clipped with.
    struct Clip: Equatable, Sendable {
        var circles: [ZoneCircle]
        var areas: [PurgedArea]
    }

    struct Built: Sendable {
        var tracks: [LocalDay: DayTrack]
        var readAt: [LocalDay: Date]
        var clip: Clip

        /// The tracks whose tile has to be clipped again: every one after a change of the clip, else those whose route
        /// or read time changed since `previous` was built and those not among `drawn`. The point just uploaded changes
        /// one day; the others keep the tile they have.
        func toDraw(since previous: Built?, drawn: Set<LocalDay>) -> [LocalDay: DayTrack] {
            guard let previous, previous.clip == clip else { return tracks }
            return tracks.filter { date, track in
                !drawn.contains(date) || previous.tracks[date] != track || previous.readAt[date] != readAt[date]
            }
        }
    }

    /// The days with fragments to draw; the rows read `thumbnailContent`.
    var thumbnails: [LocalDay: [ThumbnailFragment]] {
        thumbnailContent.compactMapValues { $0.fragments.isEmpty ? nil : $0.fragments }
    }
}
