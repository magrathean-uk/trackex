import Testing
@testable import TrackexTracking

@Suite struct LiveRestartPolicyTests {
    @Test func theRestartPausesDoubleToTheCapAndThenTheStreamMayEnd() {
        var policy = LiveRestartPolicy()
        var pauses: [Double] = []
        while let pause = policy.nextPause() { pauses.append(pause) }
        #expect(pauses == [5, 10, 20, 40, 60])
        #expect(policy.nextPause() == nil)
    }

    @Test func anUpdateStartsTheCountAndThePauseAgain() {
        var policy = LiveRestartPolicy()
        _ = policy.nextPause()
        _ = policy.nextPause()
        policy.updateArrived()
        #expect(policy.restarts == 0)
        #expect(policy.nextPause() == 5)
    }
}
