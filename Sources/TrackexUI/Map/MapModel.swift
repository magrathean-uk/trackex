import Foundation
import Observation
import TrackexCore

/// State of the all-time map.
///
/// It loads every day's tracks once per simplification level (`period: .all`) and keeps them in
/// memory, so the period filter and the speed switch only choose what is drawn from that cache and
/// never wait on the hub. The level follows the zoom; a level not loaded yet is fetched once while
/// the current one stays on screen. Clip circles are the phone's zones together with the history
/// clip circles (zones and deleted areas).
@MainActor
@Observable
public final class MapModel {
    public enum Phase: Equatable, Sendable {
        case loading
        case ready
        /// No history could be read and none is cached.
        case failed(String)
    }

    public var filter = MapPeriodFilter() {
        didSet { if filter != oldValue { contentRevision += 1 } }
    }

    public var colourBySpeed = false {
        didSet { if colourBySpeed != oldValue { contentRevision += 1 } }
    }

    /// The day a tap opened; the map pushes the `DayFeature` entry while it is set.
    public var openedDay: LocalDay?

    public private(set) var phase: Phase = .loading
    /// The level the zoom asks for.
    public private(set) var requestedLevel = MapSimplification.coarsest
    /// The level on screen; it trails `requestedLevel` until that level is loaded.
    public private(set) var displayedLevel: Int?
    /// True while the drawn history came from the disk cache because the hub was unreachable.
    public private(set) var isStale = false
    /// Bumped on every change of what is drawn.
    public private(set) var contentRevision = 0

    private var loaded: [Int: HistoryValue<TrackSet>] = [:]
    private var inFlight: Set<Int> = []
    private var zoneCircles: [ZoneCircle] = []
    private var historyCircles: [ZoneCircle] = []

    private let history: any HistoryReading
    private let zones: (any ZoneStoring)?

    public init(history: any HistoryReading, zones: (any ZoneStoring)?) {
        self.history = history
        self.zones = zones
    }

    // MARK: What is drawn

    /// Every loaded day at the displayed level, oldest first.
    public var allDays: [DayTrack] {
        guard let displayedLevel, let set = loaded[displayedLevel] else { return [] }
        return set.value.days.sorted { $0.date < $1.date }
    }

    /// The days the period filter selects.
    public var visibleDays: [DayTrack] {
        let filter = filter
        return allDays.filter { filter.contains($0.date) }
    }

    /// Zones and deleted areas, each once.
    public var clipCircles: [ZoneCircle] {
        var seen = Set<ZoneCircle>()
        return (zoneCircles + historyCircles).filter { seen.insert($0).inserted }
    }

    public var canStepBack: Bool { filter.stepped(-1, through: allDays.map(\.date)) != nil }
    public var canStepForward: Bool { filter.stepped(1, through: allDays.map(\.date)) != nil }

    // MARK: Inputs

    /// Loads the clip circles and the requested level, unless already loaded.
    public func load() async {
        if historyCircles.isEmpty { await loadHistoryCircles() }
        await fetch(requestedLevel)
    }

    /// Reads everything again (after returning from a day, where it may have been deleted). The
    /// drawn days stay until the new ones arrive; other levels are fetched again when next needed.
    public func reload() async {
        let level = requestedLevel
        loaded = loaded.filter { $0.key == displayedLevel }
        await loadHistoryCircles()
        await fetch(level, force: true)
    }

    /// Follows the phone's zones for as long as the caller's task runs.
    public func followZones() async {
        guard let zones else { return }
        for await current in zones.updates() {
            let circles = current.map(\.circle)
            guard circles != zoneCircles else { continue }
            zoneCircles = circles
            contentRevision += 1
            await loadHistoryCircles()
        }
    }

    /// Chooses the level for the map's zoom and fetches it if it is not loaded yet.
    public func zoomChanged(metresPerPoint: Double) async {
        let level = MapSimplification.level(metresPerPoint: metresPerPoint)
        guard level != requestedLevel else { return }
        requestedLevel = level
        if loaded[level] != nil {
            show(level)
        } else {
            await fetch(level)
        }
    }

    public func selectPeriod(_ period: MapPeriod) {
        filter.period = period
        if filter.anchor == nil { filter.anchor = allDays.last?.date }
    }

    /// Moves to the nearest earlier or later period that has data.
    public func step(_ direction: Int) {
        guard let anchor = filter.stepped(direction, through: allDays.map(\.date)) else { return }
        filter.anchor = anchor
    }

    /// Opens the day of the line under a tap, if there is one.
    @discardableResult
    public func open(at coordinate: Coordinate, toleranceMetres: Double) -> LocalDay? {
        let day = MapHitTest.day(
            at: coordinate, toleranceMetres: toleranceMetres, in: visibleDays, clipCircles: clipCircles)
        if let day { openedDay = day }
        return day
    }

    // MARK: Loading

    private func fetch(_ level: Int, force: Bool = false) async {
        guard force || loaded[level] == nil, !inFlight.contains(level) else { return }
        inFlight.insert(level)
        defer { inFlight.remove(level) }
        do {
            let value = try await history.tracks(period: .all, level: level)
            loaded[level] = value
            if level == requestedLevel || displayedLevel == nil || displayedLevel == level { show(level) }
        } catch {
            if displayedLevel == nil { phase = .failed("History is unavailable. Check the connection to the hub.") }
        }
    }

    private func show(_ level: Int) {
        guard let value = loaded[level] else { return }
        displayedLevel = level
        isStale = value.origin == .cache
        phase = .ready
        if filter.anchor == nil { filter.anchor = value.value.days.map(\.date).max() }
        contentRevision += 1
    }

    private func loadHistoryCircles() async {
        guard let circles = try? await history.clipCircles(), circles != historyCircles else { return }
        historyCircles = circles
        contentRevision += 1
    }
}
