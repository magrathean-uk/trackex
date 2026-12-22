import Testing
@testable import TrackexCore

@Suite struct SetupPageLayoutTests {
    @Test func aTallScreenKeepsTheHeroAndAShortOneShrinksThenDropsIt() {
        #expect(SetupHeroSize.size(availableHeight: 760, keepsHero: false) == .full)
        #expect(SetupHeroSize.size(availableHeight: 560, keepsHero: false) == .reduced)
        #expect(SetupHeroSize.size(availableHeight: 400, keepsHero: false) == .hidden)
        #expect(SetupHeroSize.size(availableHeight: 0, keepsHero: false) == .full, "unmeasured")
    }

    @Test func welcomeKeepsItsLogoOnAnyScreen() {
        #expect(SetupHeroSize.size(availableHeight: 300, keepsHero: true) == .full)
    }

    @Test func pagesTravelFromTheTrailingEdgeInBothReadingDirections() {
        #expect(SetupPageTravel.offset(.incoming, forward: true, rightToLeft: false) == 1)
        #expect(SetupPageTravel.offset(.outgoing, forward: true, rightToLeft: false) == -1)
        #expect(SetupPageTravel.offset(.incoming, forward: false, rightToLeft: false) == -1)
        #expect(SetupPageTravel.offset(.outgoing, forward: false, rightToLeft: false) == 1)
        for role in [SetupPageTravel.Role.incoming, .outgoing] {
            for forward in [true, false] {
                #expect(SetupPageTravel.offset(role, forward: forward, rightToLeft: true)
                    == -SetupPageTravel.offset(role, forward: forward, rightToLeft: false))
            }
        }
    }

    @Test func backIsADragAwayFromTheLeadingEdge() {
        #expect(SetupPageTravel.backTravel(translation: 120, rightToLeft: false) == 120)
        #expect(SetupPageTravel.backTravel(translation: -120, rightToLeft: true) == 120)
        #expect(SetupPageTravel.backTravel(translation: 120, rightToLeft: true) == -120)
    }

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
