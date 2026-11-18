import Testing
@testable import TrackexTracking

/// The handle `beginSessions` returns on iOS: what it holds stays alive until `invalidate`, which ends
/// each item once, in order (DEC-049: the Always service session and the relaunch monitoring, no
/// background activity session).
@MainActor
@Suite struct HeldLocationSessionsTests {
    @MainActor final class Log { var ended: [String] = [] }

    @MainActor final class Session {
        let name: String
        let log: Log
        init(_ name: String, log: Log) {
            self.name = name
            self.log = log
        }

        func invalidate() { log.ended.append(name) }
    }

    @Test func invalidateEndsEachSessionOnceInOrder() {
        let log = Log()
        let service = Session("service", log: log)
        let monitor = Session("monitor", log: log)
        let held = HeldLocationSessions([service.invalidate, monitor.invalidate])
        #expect(held.isHeld)
        #expect(log.ended.isEmpty, "nothing ends before invalidate")

        held.invalidate()
        #expect(log.ended == ["service", "monitor"])
        #expect(!held.isHeld)

        held.invalidate()
        #expect(log.ended == ["service", "monitor"], "a second invalidate ends nothing again")
    }

    @Test func theHandleKeepsItsSessionsAliveUntilInvalidated() {
        let log = Log()
        weak var weakSession: Session?
        let held: HeldLocationSessions
        do {
            let session = Session("service", log: log)
            weakSession = session
            held = HeldLocationSessions([session.invalidate])
        }
        #expect(weakSession != nil, "the recording holds the session until invalidate")
        held.invalidate()
        #expect(log.ended == ["service"])
        #expect(weakSession == nil, "invalidate releases it")
    }
}
