import Testing
@testable import TrackexCore

@Suite struct SetupPageLayoutTests {
    @Test func theSameDragCompletesOnlyTheWayBackGoes() {
        let width = 400.0
        #expect(SetupPageTravel.completes(travel: 150, predictedTravel: 150, width: width))
        #expect(!SetupPageTravel.completes(travel: 100, predictedTravel: 150, width: width))
        #expect(SetupPageTravel.completes(travel: 30, predictedTravel: 260, width: width), "a fling")
        // A drag the wrong way, a cancelled drag (reset to nothing) and an unmeasured width never go Back.
        #expect(!SetupPageTravel.completes(travel: -300, predictedTravel: 500, width: width))
        #expect(!SetupPageTravel.completes(travel: 0, predictedTravel: 500, width: width))
        #expect(!SetupPageTravel.completes(travel: 300, predictedTravel: 300, width: 0))
    }

    @Test func thePageFollowsTheFingerOnlyTowardsBack() {
        #expect(SetupPageTravel.pageOffset(translation: 80, rightToLeft: false) == 80)
        #expect(SetupPageTravel.pageOffset(translation: -80, rightToLeft: false) == 0)
        #expect(SetupPageTravel.pageOffset(translation: -80, rightToLeft: true) == -80)
        #expect(SetupPageTravel.pageOffset(translation: 80, rightToLeft: true) == 0)
    }
}
