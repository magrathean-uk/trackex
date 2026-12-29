import Foundation
import TrackexCore

// MARK: Stay markers and output stamps

extension TrackingPipeline {
    mutating func openStay(at sample: LocationSample, time: Date) -> Point {
        let stamp = stamped(time)
        let place = Stay(
            latitude: sample.latitude, longitude: sample.longitude, altitude: sample.altitude,
            horizontalAccuracy: sample.horizontalAccuracy, utcOffsetMinutes: sample.utcOffsetMinutes,
            arrivedAt: stamp)
        stay = place
        stayLastSeen = nil
        return noteMarker(Self.marker(.arrived, at: stamp, place: place))
    }

    /// A departure can be backdated before a clock transition. Only apply the
    /// device's zone rules if they explain both observations. For travel between
    /// zones the exact change time is unknown, so keep the offset at the stay.
    func inferredOffset(at time: Date, from fix: Point) -> Int {
        guard let stay else { return fix.utcOffsetMinutes }
        let zone = deviceTimeZone
        guard zone.secondsFromGMT(for: stay.arrivedAt) / 60 == stay.utcOffsetMinutes,
              zone.secondsFromGMT(for: fix.timestamp) / 60 == fix.utcOffsetMinutes else {
            return stay.utcOffsetMinutes
        }
        return zone.secondsFromGMT(for: time) / 60
    }

    mutating func closeStay(at time: Date, offset: Int) -> Point {
        guard let place = stay else { preconditionFailure("closeStay needs an open stay") }
        let stamp = stamped(time)
        var point = Self.marker(.left, at: stamp, place: place)
        point.utcOffsetMinutes = offset
        stay = nil
        stayLastSeen = nil
        return noteMarker(point)
    }

    static func marker(_ event: PointEvent, at time: Date, place: Stay) -> Point {
        Point(
            timestamp: time, utcOffsetMinutes: place.utcOffsetMinutes,
            latitude: place.latitude, longitude: place.longitude, altitude: place.altitude,
            horizontalAccuracy: place.horizontalAccuracy, speed: 0, course: -1, source: .phone, event: event)
    }

    private mutating func noteMarker(_ marker: Point) -> Point {
        var marker = marker
        marker.breakBefore = owesBreak
        owesBreak = false
        lastOutput = marker.timestamp
        lastOutputWasMarker = true
        lastOutputWasInside = false
        return marker
    }

    /// `time`, moved forward to just after the previous output when its millisecond is not later.
    private func stamped(_ time: Date) -> Date {
        guard let last = lastOutput, time.epochMilliseconds <= last.epochMilliseconds else { return time }
        return Self.following(last)
    }

    private static func following(_ last: Date) -> Date {
        let next = last.addingTimeInterval(timestampStep)
        return next.epochMilliseconds > last.epochMilliseconds
            ? next : Date(epochMilliseconds: last.epochMilliseconds + 1)
    }

    /// The timestamp a fix at `time` would be sent with; nil when it would break timestamp order. A fix in a
    /// marker's millisecond, or just behind a marker that was itself moved forward, moves after it, so both are
    /// stored. A repeat of the last fix does not.
    func outputTime(for time: Date) -> Date? {
        let key = time.epochMilliseconds
        guard let last = lastOutput, key <= last.epochMilliseconds else { return time }
        guard lastOutputWasMarker, last.epochMilliseconds - key <= Self.markerShiftMilliseconds,
              lastFixKey.map({ key > $0 }) ?? true
        else { return nil }
        return Self.following(last)
    }

    /// Records `point` as the last output unless that would break timestamp order; the point as sent.
    mutating func emit(_ point: Point) -> Point? {
        guard let time = outputTime(for: point.timestamp) else { return nil }
        lastFixKey = point.timestamp.epochMilliseconds
        var point = point
        point.timestamp = time
        if owesBreak { point.breakBefore = true }
        owesBreak = false
        lastOutput = time
        lastOutputWasMarker = false
        lastOutputWasInside = false
        lastPointSpeed = (time, point.speed)
        return point
    }
}
