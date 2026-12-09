import Foundation
import os
import Synchronization

/// Map smoothness measurement (M10): `os_signpost` intervals around the work that decides how smooth the
/// all-time map feels, readable in Instruments (subsystem `uk.magrathean.trackex`, category `Map`), and
/// counters a bench reads back. Counting is off unless a bench turns it on (`startRecording`), so an app
/// run pays one atomic load per interval beyond the signpost itself.
public enum MapPerf {
    /// What an interval measures.
    public enum Interval: String, CaseIterable, Sendable {
        /// `RouteTileOverlayRenderer.draw`: one MapKit tile of hub route tiles.
        case tileDraw
        /// `GlowOverlayRenderer.draw`: one MapKit tile of locally stroked lines.
        case localDraw
        /// One tile load handed to the tile source (debounced flush or warm prefetch).
        case tileLoad
        /// Work on the main actor that prepares what is drawn (content swap, read acceptance, tap).
        case mainPrep
    }

    /// Totals of one interval since `startRecording`.
    public struct Totals: Sendable, Equatable {
        public var count = 0
        public var nanoseconds: UInt64 = 0
        public var seconds: Double { Double(nanoseconds) / 1e9 }
    }

    /// What the renderers invalidated since `startRecording`: whole-overlay and per-rect repaints.
    public struct Invalidations: Sendable, Equatable {
        public var full = 0
        public var rects = 0
    }

    static let signposter = OSSignposter(subsystem: "uk.magrathean.trackex", category: "Map")
    private static let recording = Atomic<Bool>(false)
    private static let totals = Mutex<[Interval: Totals]>([:])
    private static let invalidations = Mutex(Invalidations())
    private static let strokes = Atomic<Int>(0)

    /// Clears the counters and starts counting.
    public static func startRecording() {
        totals.withLock { $0 = [:] }
        invalidations.withLock { $0 = Invalidations() }
        strokes.store(0, ordering: .sequentiallyConsistent)
        recording.store(true, ordering: .sequentiallyConsistent)
    }

    /// Stops counting and returns what was counted.
    @discardableResult
    public static func stopRecording() -> (intervals: [Interval: Totals], invalidations: Invalidations) {
        recording.store(false, ordering: .sequentiallyConsistent)
        return snapshot()
    }

    /// The counters now, without stopping.
    public static func snapshot() -> (intervals: [Interval: Totals], invalidations: Invalidations) {
        (totals.withLock { $0 }, invalidations.withLock { $0 })
    }

    /// Runs `body` inside a signpost interval and counts its time while recording.
    @inline(__always)
    public static func measure<T>(_ interval: Interval, _ body: () throws -> T) rethrows -> T {
        let state = signposter.beginInterval(name(interval))
        let counting = recording.load(ordering: .relaxed)
        let start = counting ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            signposter.endInterval(name(interval), state)
            if counting { add(interval, DispatchTime.now().uptimeNanoseconds &- start) }
        }
        return try body()
    }

    /// As `measure`, for async work (a tile load).
    public static func measure<T: Sendable>(_ interval: Interval, _ body: () async throws -> T) async rethrows -> T {
        let state = signposter.beginInterval(name(interval))
        let counting = recording.load(ordering: .relaxed)
        let start = counting ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            signposter.endInterval(name(interval), state)
            if counting { add(interval, DispatchTime.now().uptimeNanoseconds &- start) }
        }
        return try await body()
    }

    /// Stroke calls (`strokePath`) the route renderers made since `startRecording` (M5).
    public static var strokeCount: Int { strokes.load(ordering: .relaxed) }

    @inline(__always)
    static func noteStroke() {
        guard recording.load(ordering: .relaxed) else { return }
        strokes.add(1, ordering: .relaxed)
    }

    static func noteInvalidation(full: Bool) {
        guard recording.load(ordering: .relaxed) else { return }
        invalidations.withLock { full ? ($0.full += 1) : ($0.rects += 1) }
    }

    private static func add(_ interval: Interval, _ nanoseconds: UInt64) {
        totals.withLock { totals in
            var entry = totals[interval] ?? Totals()
            entry.count += 1
            entry.nanoseconds &+= nanoseconds
            totals[interval] = entry
        }
    }

    private static func name(_ interval: Interval) -> StaticString {
        switch interval {
        case .tileDraw: "tileDraw"
        case .localDraw: "localDraw"
        case .tileLoad: "tileLoad"
        case .mainPrep: "mainPrep"
        }
    }
}
