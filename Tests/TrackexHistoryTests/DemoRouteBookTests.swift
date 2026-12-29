import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHistory

/// The sample's routes: baked lines at once, swapped for resolved ones (Apple Maps in the app) only when they are
/// whole, near the town and free of chords, within a bounded wait. No test touches the network.
@Suite struct DemoRouteBookTests {
    private let today = LocalDay("2026-11-25")!

    private func history(_ routes: DemoRouteBook) -> DemoHistory {
        DemoHistory(today: today, routes: routes, clock: { Date(timeIntervalSince1970: 0) })
    }

    /// Every point of every day, flattened.
    private func points(_ history: DemoHistory) async throws -> [Point] {
        var all: [Point] = []
        for date in history.days { all += try await history.day(date).value.points }
        return all
    }

    /// Each route's baked line moved 30 m north: a different line that is still acceptable.
    private struct Shifted: DemoRouteResolving {
        var only: DemoRoute.Travel?

        func route(through waypoints: [Coordinate], travel: DemoRoute.Travel) async throws -> [Coordinate] {
            if let only, travel != only { throw Failure() }
            guard let route = DemoRoute.all.first(where: { $0.waypoints == waypoints }) else { throw Failure() }
            return route.bakedLine.map { Coordinate(latitude: $0.latitude + 30 / 111_195, longitude: $0.longitude) }
        }
    }

    private struct Failure: Error {}

    private struct Failing: DemoRouteResolving {
        func route(through waypoints: [Coordinate], travel: DemoRoute.Travel) async throws -> [Coordinate] {
            throw Failure()
        }
    }

    /// Answers with `line(waypoints)`.
    private struct Returning: DemoRouteResolving {
        let line: @Sendable ([Coordinate]) -> [Coordinate]

        func route(through waypoints: [Coordinate], travel: DemoRoute.Travel) async throws -> [Coordinate] {
            line(waypoints)
        }
    }

    /// Answers after `delay`, ignoring cancellation, like a request already on the wire.
    private struct Slow: DemoRouteResolving {
        let delay: TimeInterval

        func route(through waypoints: [Coordinate], travel: DemoRoute.Travel) async throws -> [Coordinate] {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { continuation.resume() }
            }
            return try await Shifted().route(through: waypoints, travel: travel)
        }
    }

    @Test func everyBakedLineIsAcceptableAndTheLegsAreDistinct() {
        #expect(DemoHistory.legs.count >= 8)
        #expect(Set(DemoHistory.legs.map(\.route.name)).count == DemoHistory.legs.count)
        for leg in DemoHistory.legs {
            #expect(DemoRouteBook.accepts(leg.route.bakedLine), "\(leg.route.name)")
            #expect(leg.route.waypoints.count >= 2, "\(leg.route.name)")
        }
    }

    @Test func resolvedLinesReplaceTheBakedOnes() async throws {
        let routes = DemoRouteBook()
        let baked = try await points(history(routes))
        let reader = history(routes)
        #expect(await routes.resolve(with: Shifted(), stagger: .zero) == DemoHistory.legs.count)
        #expect(routes.resolvedNames == DemoHistory.legs.map(\.route.name))
        // The same reader sees the new lines: every point moved about 30 m north.
        let resolved = try await points(reader)
        #expect(resolved.count == baked.count)
        for (old, new) in zip(baked, resolved) {
            #expect(abs((new.latitude - old.latitude) * 111_195 - 30) < 1)
        }
    }

    @Test func aFailingResolverKeepsTheBakedLines() async throws {
        let routes = DemoRouteBook()
        let before = try await points(history(routes))
        #expect(await routes.resolve(with: Failing(), stagger: .zero) == 0)
        #expect(routes.resolvedNames.isEmpty && routes.generation == 0)
        #expect(try await points(history(routes)) == before)
    }

    @Test func aPartialResultMixesResolvedAndBaked() async throws {
        let routes = DemoRouteBook()
        let walks = DemoHistory.legs.map(\.route).filter { $0.travel == .walking }.map(\.name)
        #expect(await routes.resolve(with: Shifted(only: .walking), stagger: .zero) == walks.count)
        #expect(routes.resolvedNames == walks)
        let lines = routes.lines().byName
        for leg in DemoHistory.legs {
            let shifted = leg.route.travel == .walking
            #expect((lines[leg.route.name]?.first?.latitude == leg.route.bakedLine.first?.latitude) != shifted)
        }
        // A later call asks only for the routes still baked.
        #expect(await routes.resolve(with: Shifted(), stagger: .zero) == DemoHistory.legs.count - walks.count)
    }

    @Test func aChordOrAFarPointIsRefusedAndTheBakedLineKept() async throws {
        let routes = DemoRouteBook()
        // Straight from the first waypoint to the last: every leg spans more than 400 m between them, or loops.
        let chord = Returning { [$0[0], $0[$0.count / 2], $0[$0.count - 1]] }
        #expect(await routes.resolve(with: chord, stagger: .zero) == 0)
        let far = Returning { waypoints in
            waypoints + [Coordinate(latitude: DemoHistory.centre.latitude + 0.25, longitude: DemoHistory.centre.longitude)]
        }
        #expect(await routes.resolve(with: far, stagger: .zero) == 0)
        #expect(routes.resolvedNames.isEmpty)
        #expect(!DemoRouteBook.accepts([DemoHistory.centre]))
        let near = Coordinate(latitude: DemoHistory.centre.latitude + 0.0035, longitude: DemoHistory.centre.longitude)
        let apart = Coordinate(latitude: DemoHistory.centre.latitude + 0.004, longitude: DemoHistory.centre.longitude)
        #expect(DemoRouteBook.accepts([DemoHistory.centre, near]))
        #expect(!DemoRouteBook.accepts([DemoHistory.centre, apart]))
    }

    /// A line with no length would draw nothing: it is refused, the baked history stays and a later call asks again.
    @Test func aLineWithoutLengthKeepsTheBakedHistoryAndAllowsARetry() async throws {
        let routes = DemoRouteBook()
        let before = try await points(history(routes))
        let still = Returning { [$0[0], $0[0]] }
        #expect(await routes.resolve(with: still, stagger: .zero) == 0)
        #expect(routes.resolvedNames.isEmpty && routes.generation == 0)
        #expect(try await points(history(routes)) == before)
        #expect(await routes.resolve(with: Shifted(), stagger: .zero) == DemoHistory.legs.count)
    }

    @Test func oneEdgeWithLengthIsEnoughAmongRepeatedVerticesAndLoops() {
        let start = DemoHistory.centre
        let near = Coordinate(latitude: start.latitude + 0.001, longitude: start.longitude)
        #expect(!DemoRouteBook.accepts([start, start]))
        #expect(!DemoRouteBook.accepts([start, start, start]))
        #expect(DemoRouteBook.accepts([start, start, near, near]))
        #expect(DemoRouteBook.accepts([start, near, start]))
    }

    /// Apple Maps thins straight roads to vertices up to about 900 m apart: filled in, they pass; a longer gap
    /// stays and is refused as a chord.
    @Test func aThinnedPolylineIsFilledInButALongGapIsNot() {
        let start = DemoHistory.centre
        let road = Coordinate(latitude: start.latitude + 0.0078, longitude: start.longitude)
        let jump = Coordinate(latitude: start.latitude + 0.0220, longitude: start.longitude)
        #expect(!DemoRouteBook.accepts([start, road]))
        let filled = DemoRoute.filledIn([start, road])
        #expect(DemoRouteBook.accepts(filled))
        #expect(filled.first == start && filled.last == road && filled.count == 6)
        #expect(!DemoRouteBook.accepts(DemoRoute.filledIn([start, road, jump])))
        #expect(DemoRoute.filledIn([]).isEmpty && DemoRoute.filledIn([start]) == [start])
    }

    /// Answers only once the test opens the gate, ignoring cancellation, like a request already on the wire.
    /// The test's own events replace the clock: `asked` and `answered` say where each request is.
    private final class Gated: DemoRouteResolving, Sendable {
        private let state = Mutex(GatedState())
        var asked: Int { state.withLock { $0.asked } }
        var answered: Int { state.withLock { $0.answered } }

        func open() {
            let waiting = state.withLock { state in
                state.open = true
                defer { state.waiting = [] }
                return state.waiting
            }
            waiting.forEach { $0.resume() }
        }

        func route(through waypoints: [Coordinate], travel: DemoRoute.Travel) async throws -> [Coordinate] {
            state.withLock { $0.asked += 1 }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let passes = state.withLock { state in
                    if !state.open { state.waiting.append(continuation) }
                    return state.open
                }
                if passes { continuation.resume() }
            }
            let line = try await Shifted().route(through: waypoints, travel: travel)
            state.withLock { $0.answered += 1 }
            return line
        }
    }

    /// The fallback stays responsive: `resolve` gives control back while every request is still unanswered, so
    /// the baked lines are what the first screen draws. Ordered by events, with no elapsed-time threshold; the
    /// budget only has to be shorter than the gate stays shut, and the gate stays shut until `resolve` returns.
    @Test func theCallReturnsWhileTheResolverIsStillStalled() async throws {
        let routes = DemoRouteBook()
        let gate = Gated()
        #expect(await routes.resolve(with: gate, budget: .milliseconds(50), stagger: .zero) == 0)
        #expect(gate.answered == 0, "returned before any answer: the wait is bounded by the budget, not the resolver")
        #expect(routes.resolvedNames.isEmpty && routes.generation == 0, "the baked lines are still what is drawn")
        gate.open()
    }

    /// An answer that comes after the budget has expired never changes a route, however late it is.
    @Test func anExpiredAnswerNeverChangesTheRoute() async throws {
        let routes = DemoRouteBook()
        let gate = Gated()
        #expect(await routes.resolve(with: gate, budget: .milliseconds(50), stagger: .zero) == 0)
        #expect(gate.answered == 0)
        gate.open()
        // Every request the run made is answered after the run has closed.
        let asked = gate.asked
        try await requireEvent("the expired requests were answered", asked > 0 ? { gate.answered == asked } : { false })
        // The answer is handed over a few instructions after the resolver returns; give those a turn.
        for _ in 0..<50 { await Task.yield() }
        #expect(routes.resolvedNames.isEmpty && routes.generation == 0, "an expired result does not change the route")
        // A later call is not blocked by the expired run and its fresh answers land.
        let open = Gated()
        open.open()
        #expect(await routes.resolve(with: open, budget: .seconds(60), stagger: .zero) == DemoHistory.legs.count)
    }

    /// The responsiveness measurement, kept apart from the ordering checks above: the call returns within about
    /// its budget when the answer comes much later. Wall time, so it belongs on an idle machine.
    @Test func theBudgetIsKeptOnTheClock() async throws {
        let routes = DemoRouteBook()
        let started = ContinuousClock.now
        #expect(await routes.resolve(with: Slow(delay: 1), budget: .milliseconds(200), stagger: .zero) == 0)
        #expect(ContinuousClock.now - started < .milliseconds(900))
        // Answers inside the budget land.
        #expect(await routes.resolve(with: Slow(delay: 0.05), budget: .seconds(5), stagger: .zero)
            == DemoHistory.legs.count)
    }
}

/// What `DemoRouteBookTests.Gated` shares between the requests and the test.
private struct GatedState {
    var open = false
    var waiting: [CheckedContinuation<Void, Never>] = []
    var asked = 0
    var answered = 0
}

/// Waits for an event, not a time: the bound only turns a lost event into a failure that says what was missing.
private nonisolated(nonsending) func requireEvent(_ what: String, seconds: Double = 60, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition(), "never happened: \(what)")
}

extension DemoRoute {
    static var all: [DemoRoute] { DemoHistory.legs.map(\.route) }
}
