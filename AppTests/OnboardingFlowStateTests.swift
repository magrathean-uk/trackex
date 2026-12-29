import CoreLocation
import Foundation
import Testing
@testable import Trackex

/// The first-run flow (docs/design/DESIGN.md, "First run"): eight pages, Back on 2 to 7, "Set Up Later" on 4 and
/// 5, "Already paired" on a Back to Connect, the saved page reconciled with the live facts on resume.
@Suite struct OnboardingFlowStateTests {
    private let fresh = OnboardingFacts(locationAnswered: false, paired: false, zonesSettled: false, healthAvailable: true)
    private var paired: OnboardingFacts {
        OnboardingFacts(locationAnswered: true, paired: true, zonesSettled: false, healthAvailable: true)
    }

    private func flow(at page: OnboardingPageID, facts: OnboardingFacts) -> OnboardingFlowState {
        OnboardingFlowState(
            saved: OnboardingFlowState.Saved(
                page: page, hubDeferred: false, trackingPassed: page.rawValue > OnboardingPageID.tracking.rawValue),
            facts: facts)
    }

    /// A pairing kept in the Keychain over a reinstall, or leaving sample data, must not skip Privacy and Location.
    @Test func resumeNeverSkipsPrivacyAndTrackingWhileLocationIsUnanswered() {
        let reinstalled = OnboardingFacts(locationAnswered: false, paired: true)
        #expect(OnboardingFlowState(saved: nil, facts: reinstalled).page == .privacy)
        #expect(OnboardingFlowState(
            saved: OnboardingFlowState.Saved(page: .hubSetup, hubDeferred: false), facts: fresh).page == .privacy)
        // "Continue Anyway" on Tracking counts as passed: a relaunch goes on where it was.
        var state = OnboardingFlowState(saved: nil, facts: reinstalled)
        state.advance()
        #expect(state.page == .tracking && !state.saved.trackingPassed)
        state.advance()
        #expect(state.page == .hubSetup && state.saved.trackingPassed)
        #expect(OnboardingFlowState(saved: state.saved, facts: fresh).page == .hubSetup)
    }

    @Test func aFirstLaunchStartsOnWelcomeWithOneOfEightSegments() {
        let state = OnboardingFlowState(saved: nil, facts: fresh)
        #expect(state.page == .welcome)
        #expect(state.progress == OnboardingProgress(index: 1, count: 8))
        #expect(state.progress.accessibilityLabel == "Step 1 of 8")
        #expect(OnboardingPageID.allCases.count == 8)
    }

    @Test func forwardWalksEveryPageInOrderOnceThePairingAndZonesAllowIt() {
        var state = OnboardingFlowState(saved: nil, facts: fresh)
        var order = [state.page]
        for _ in 0..<3 {
            state.advance()
            order.append(state.page)
        }
        #expect(order == [.welcome, .privacy, .tracking, .hubSetup])
        state.advance()
        #expect(state.page == .connect)
        // Connect holds until the pairing exists.
        state.advance()
        #expect(state.page == .connect)
        state.update(paired)
        state.advance()
        #expect(state.page == .connectionTest && state.progress.accessibilityLabel == "Step 6 of 8")
        state.advance()
        #expect(state.page == .health)
        // Page 7 holds until the zones are settled.
        state.advance()
        #expect(state.page == .health)
        var settled = paired
        settled.zonesSettled = true
        state.update(settled)
        state.advance()
        #expect(state.page == .loading && state.direction == .forward)
        // Nothing follows Loading: finishing is the shell's.
        state.advance()
        #expect(state.page == .loading)
    }

    @Test func pagesSlideForwardInOrderAndBackTheOtherWay() {
        let everything = OnboardingFacts(locationAnswered: true, paired: true, zonesSettled: true, healthAvailable: true)
        // A first launch, then facts that allow every page (while running only the ceiling applies).
        var state = OnboardingFlowState(saved: nil, facts: fresh)
        state.update(everything)
        var order = [state.page]
        while state.page != .loading {
            state.advance()
            #expect(state.direction == .forward)
            // Forward: the next page comes in from the trailing edge, the last one leaves by the leading edge.
            #expect(OnboardingPageMotion.offset(.incoming, state.direction) == 1)
            #expect(OnboardingPageMotion.offset(.outgoing, state.direction) == -1)
            order.append(state.page)
        }
        #expect(order == OnboardingPageID.allCases)
        var back = flow(at: .health, facts: everything)
        var reversed = [back.page]
        while back.canGoBack {
            back.goBack()
            #expect(back.direction == .back)
            // Back: the previous page comes in from the leading edge, the current one leaves by the trailing edge.
            #expect(OnboardingPageMotion.offset(.incoming, back.direction) == -1)
            #expect(OnboardingPageMotion.offset(.outgoing, back.direction) == 1)
            reversed.append(back.page)
        }
        #expect(reversed == [.health, .connectionTest, .connect, .hubSetup, .tracking, .privacy, .welcome])
    }

    @Test func anEdgeSwipeGoesBackOnlyPastTheThresholdOrWhenFlung() {
        let width: CGFloat = 390
        #expect(!OnboardingPageMotion.swipeCompletes(translation: 100, predicted: 120, width: width))
        #expect(OnboardingPageMotion.swipeCompletes(translation: 150, predicted: 150, width: width))
        #expect(OnboardingPageMotion.swipeCompletes(translation: 60, predicted: 260, width: width), "a fling")
        #expect(!OnboardingPageMotion.swipeCompletes(translation: 0, predicted: 300, width: width))
        #expect(!OnboardingPageMotion.swipeCompletes(translation: 200, predicted: 200, width: 0))
    }

    @Test func theSwipeAndTheSlideMirrorInARightToLeftLanguage() {
        #expect(OnboardingPageMotion.offset(.incoming, .forward, rightToLeft: true) == -1)
        #expect(OnboardingPageMotion.offset(.outgoing, .back, rightToLeft: true) == -1)
        // Back drags leftwards from the right (leading) edge.
        #expect(OnboardingPageMotion.swipeCompletes(translation: -150, predicted: -150, width: 390, rightToLeft: true))
        #expect(!OnboardingPageMotion.swipeCompletes(translation: 150, predicted: 150, width: 390, rightToLeft: true))
    }

    @Test func backIsOfferedOnPagesTwoToSevenOnly() {
        let everything = OnboardingFacts(locationAnswered: true, paired: true, zonesSettled: true, healthAvailable: true)
        let offered = OnboardingPageID.allCases.filter { page in
            var state = OnboardingFlowState(saved: nil, facts: fresh)
            state.update(everything)
            while state.page != page { state.advance() }
            return state.canGoBack
        }
        #expect(offered == [.privacy, .tracking, .hubSetup, .connect, .connectionTest, .health])

        var welcome = OnboardingFlowState(saved: nil, facts: fresh)
        welcome.goBack()
        #expect(welcome.page == .welcome)
        var loading = flow(at: .loading, facts: everything)
        loading.goBack()
        #expect(loading.page == .loading)
        var tracking = flow(at: .tracking, facts: fresh)
        tracking.goBack()
        #expect(tracking.page == .privacy && tracking.direction == .back)
    }

    /// Recording waits for the zones with or without a hub, so putting the hub off still asks about them first.
    @Test func setUpLaterAsksForThePlacesBeforeTheHandOff() {
        var settled = fresh
        settled.zonesSettled = true
        for page in [OnboardingPageID.hubSetup, .connect] {
            var state = flow(at: page, facts: fresh)
            #expect(state.offersSetUpLater)
            state.setUpLater()
            #expect(state.page == .health && state.hubDeferred && state.canGoBack)
            #expect(state.saved == .init(page: .health, hubDeferred: true, trackingPassed: true))
            // Held until the zones are settled, also over a relaunch and a change of facts; then the hand-off.
            state.advance()
            state.update(fresh)
            #expect(state.page == .health)
            #expect(OnboardingFlowState(saved: state.saved, facts: fresh).page == .health)
            state.update(settled)
            state.advance()
            #expect(state.page == .loading && state.hubDeferred && !state.canGoBack)
            #expect(state.saved == .init(page: .loading, hubDeferred: true, trackingPassed: true))
        }
    }

    @Test func setUpLaterGoesStraightToTheHandOffOnceTheZonesAreSettled() {
        var settled = fresh
        settled.zonesSettled = true
        for page in [OnboardingPageID.hubSetup, .connect] {
            var state = flow(at: page, facts: settled)
            state.setUpLater()
            #expect(state.page == .loading && state.hubDeferred && !state.canGoBack)
        }
        // The deferral survives a relaunch while still unpaired.
        let resumed = OnboardingFlowState(saved: OnboardingFlowState.Saved(page: .loading, hubDeferred: true), facts: settled)
        #expect(resumed.page == .loading && resumed.hubDeferred)
        // Saved by a version that never asked for the places: they are asked for now.
        let unasked = OnboardingFlowState(saved: OnboardingFlowState.Saved(page: .loading, hubDeferred: true), facts: fresh)
        #expect(unasked.page == .health && unasked.hubDeferred)
    }

    @Test func backFromTheDeferredPlacesTakesSetUpLaterBack() {
        var state = flow(at: .connect, facts: fresh)
        state.setUpLater()
        state.goBack()
        #expect(state.page == .hubSetup && !state.hubDeferred && state.direction == .back)
        state.advance()
        #expect(state.page == .connect)
    }

    @Test func setUpLaterIsNotOfferedBeforeTheHubPages() {
        var privacy = flow(at: .privacy, facts: fresh)
        #expect(!privacy.offersSetUpLater)
        privacy.setUpLater()
        #expect(privacy.page == .privacy && !privacy.hubDeferred)
    }

    @Test func backToConnectAfterPairingShowsAlreadyPaired() {
        var state = flow(at: .connectionTest, facts: paired)
        #expect(!state.showsAlreadyPaired)
        state.goBack()
        #expect(state.page == .connect && state.showsAlreadyPaired)
        // Continue goes on to the test again rather than pairing a second time.
        state.advance()
        #expect(state.page == .connectionTest)
        // Unpaired, Connect is the pairing page.
        #expect(!flow(at: .connect, facts: fresh).showsAlreadyPaired)
    }

    @Test func resumeRaisesTheSavedPageToTheFloorTheFactsProve() {
        // An install from before the saved page, already paired: straight to the connection test.
        #expect(OnboardingFlowState(saved: nil, facts: paired).page == .connectionTest)
        // Location answered: past Tracking.
        let located = OnboardingFacts(locationAnswered: true, paired: false, zonesSettled: false, healthAvailable: true)
        #expect(OnboardingFlowState(saved: nil, facts: located).page == .hubSetup)
        #expect(flow(at: .tracking, facts: located).page == .hubSetup)
        // A later saved page stays.
        #expect(flow(at: .connect, facts: located).page == .connect)
    }

    @Test func resetStartsAtWelcomeEvenWhenLocationStillHasAnAnswer() {
        let located = OnboardingFacts(locationAnswered: true)
        var state = flow(at: .welcome, facts: located)
        #expect(state.page == .welcome)
        state.advance()
        #expect(state.page == .privacy)
        #expect(OnboardingFlowState(saved: state.saved, facts: located).page == .hubSetup)
    }

    @Test func resumeCapsTheSavedPageAtTheCeilingTheFactsAllow() {
        // The pairing went away: back to Connect.
        #expect(flow(at: .health, facts: fresh).page == .connect)
        #expect(flow(at: .loading, facts: fresh).page == .connect)
        // Zones still to settle: page 7, not Loading.
        #expect(flow(at: .loading, facts: paired).page == .health)
        // A pairing lost while running also returns to Connect.
        var running = flow(at: .connectionTest, facts: paired)
        running.update(fresh)
        #expect(running.page == .connect && running.direction == .back)
        // Back is not undone by the floor while running: Tracking stays reachable after a Location answer.
        var back = flow(at: .hubSetup, facts: paired.with(paired: false))
        back.goBack()
        back.update(paired.with(paired: false))
        #expect(back.page == .tracking)
    }

    @Test func healthIsSkippedWithoutHealthUnlessTheZonesStillNeedSettling() {
        let noHealth = OnboardingFacts(locationAnswered: true, paired: true, zonesSettled: true, healthAvailable: false)
        var state = flow(at: .connectionTest, facts: noHealth)
        state.advance()
        #expect(state.page == .loading)
        #expect(flow(at: .health, facts: noHealth).page == .loading)

        // The zone gate still applies without Health.
        let gated = OnboardingFacts(locationAnswered: true, paired: true, zonesSettled: false, healthAvailable: false)
        var waiting = flow(at: .connectionTest, facts: gated)
        #expect(waiting.showsHealthPage)
        waiting.advance()
        #expect(waiting.page == .health)
    }

    /// No call to `returnToPairing`: the new facts alone move the page.
    @Test func aLostPairingMovesTheConnectionTestBackToConnect() {
        var state = flow(at: .connectionTest, facts: paired)
        state.update(paired.with(paired: false))
        #expect(state.page == .connect && state.direction == .back && !state.showsAlreadyPaired)
    }

    /// B6 review blocker 1: Back to pairing keeps the saved pairing. Connect asks for a new invitation while the
    /// phone is still paired, live facts do not turn it into "Already paired", and a new pairing moves on.
    @Test func backToPairingKeepsThePairingAndAsksForANewOne() {
        var state = flow(at: .connectionTest, facts: paired)
        state.returnToPairing()
        #expect(state.page == .connect)
        #expect(state.facts.paired, "nothing was removed")
        #expect(!state.showsAlreadyPaired, "Connect scans for a new invitation")
        state.update(paired)
        #expect(state.page == .connect && !state.showsAlreadyPaired)
        state.advance()
        #expect(state.page == .connectionTest)
        state.goBack()
        #expect(state.showsAlreadyPaired, "after the new pairing, Back shows it as paired")
    }

    /// B6 review blocker 3: While Using alone is the first of Apple's two steps, so a relaunch shows page 3
    /// again; Always (either accuracy) or a refusal counts as answered.
    @Test func aRelaunchAfterWhileUsingAloneShowsPage3Again() {
        let whileUsing = LocationSetting(authorisation: .authorizedWhenInUse, accuracy: .fullAccuracy)
        let facts = OnboardingFacts(locationAnswered: whileUsing.isAnsweredDefinitely)
        #expect(flow(at: .tracking, facts: facts).page == .tracking)
        #expect(OnboardingFlowState(saved: nil, facts: facts).page == .welcome)
        for setting in [LocationSetting(authorisation: .authorizedAlways, accuracy: .reducedAccuracy),
                        LocationSetting(authorisation: .denied, accuracy: .fullAccuracy)] {
            let answered = OnboardingFacts(locationAnswered: setting.isAnsweredDefinitely)
            #expect(flow(at: .tracking, facts: answered).page == .hubSetup)
        }
        let notAsked = LocationSetting(authorisation: .notDetermined, accuracy: .fullAccuracy)
        #expect(!notAsked.isAnsweredDefinitely)
    }
}

/// B6 review blocker 3: When In Use is asked first and Always only after While Using, as Apple requires.
@Suite @MainActor struct LocationTwoStepTests {
    @MainActor final class FakePrompts: LocationPrompting {
        var authorisation: CLAuthorizationStatus
        var asked: [String] = []
        let whenInUseAnswer: CLAuthorizationStatus
        let alwaysAnswer: CLAuthorizationStatus

        init(start: CLAuthorizationStatus = .notDetermined, whenInUse: CLAuthorizationStatus, always: CLAuthorizationStatus) {
            authorisation = start
            whenInUseAnswer = whenInUse
            alwaysAnswer = always
        }

        func askWhenInUse() async {
            asked.append("whenInUse")
            authorisation = whenInUseAnswer
        }

        func askAlways() async {
            asked.append("always")
            authorisation = alwaysAnswer
        }
    }

    @Test func whenInUseIsAskedFirstThenAlways() async {
        let prompts = FakePrompts(whenInUse: .authorizedWhenInUse, always: .authorizedAlways)
        await LocationTwoStep.run(prompts)
        #expect(prompts.asked == ["whenInUse", "always"])
        #expect(prompts.authorisation == .authorizedAlways)
    }

    @Test func aRefusalStopsAfterTheFirstStep() async {
        let prompts = FakePrompts(whenInUse: .denied, always: .authorizedAlways)
        await LocationTwoStep.run(prompts)
        #expect(prompts.asked == ["whenInUse"])
    }

    @Test func whileUsingAlreadyGivenAsksOnlyForAlways() async {
        let prompts = FakePrompts(start: .authorizedWhenInUse, whenInUse: .denied, always: .authorizedAlways)
        await LocationTwoStep.run(prompts)
        #expect(prompts.asked == ["always"])
    }
}

private extension OnboardingFacts {
    func with(paired: Bool) -> OnboardingFacts {
        var copy = self
        copy.paired = paired
        return copy
    }
}

/// The saved page outlives a relaunch and is cleared when first run ends.
@Suite @MainActor struct OnboardingSavedPageTests {
    @Test func theSavedPageSurvivesARelaunchAndFinishingClearsIt() {
        let defaults = freshDefaults()
        let router = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        #expect(router.savedOnboarding == nil)
        router.saveOnboarding(OnboardingFlowState.Saved(page: .connect, hubDeferred: false))
        let relaunched = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        #expect(relaunched.savedOnboarding == OnboardingFlowState.Saved(page: .connect, hubDeferred: false))
        relaunched.saveOnboarding(OnboardingFlowState.Saved(page: .loading, hubDeferred: true, trackingPassed: true))
        #expect(relaunched.savedOnboarding?.hubDeferred == true)
        relaunched.finishOnboarding()
        #expect(relaunched.savedOnboarding == nil && relaunched.onboardingFinished)
        // Reopened after sample data: Tracking was passed once and is not asked again.
        relaunched.reopenOnboarding(at: .hubSetup)
        #expect(relaunched.savedOnboarding
            == OnboardingFlowState.Saved(page: .hubSetup, hubDeferred: false, trackingPassed: true))
    }
}
